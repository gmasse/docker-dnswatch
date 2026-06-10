#!/bin/sh
# docker-dnswatch — keep a config file in sync with a dynamic-DNS hostname and,
# optionally, restart the container(s) that depend on it. See README.md for usage
# and design notes. POSIX sh / busybox only — no bashisms. The loop is deliberately
# resilient (no `set -e`): a transient DNS or Docker-API failure must skip the
# cycle, not kill the daemon.

set -u

# ---- Configuration (env vars; defaults mirror the Dockerfile ENV) ------------
: "${OUTPUT:=/config/output}"
# Guarded assignment (not `:=`) so the literal `}}` can't close the expansion early.
[ -n "${PLACEHOLDER:-}" ] || PLACEHOLDER='{{IP}}'
: "${INTERVAL:=300}"
: "${RESTART_DEPENDENTS:=false}"
: "${HEALTH_TIMEOUT:=60}"
: "${STATE_FILE:=/state/last_ip}"
: "${DOCKER_SOCK:=/var/run/docker.sock}"
# Required: WATCH_HOST, TEMPLATE (in-container path to the template file — no
# default). Optional: CONTAINER (its presence selects restart mode), DNS_SERVER.

API="http://localhost"

# ---- Verbosity (FR12) — VERBOSITY picks the floor; lower levels are dropped ---
# quiet: warn+error only; normal (default): info+; verbose: everything (debug).
case "${VERBOSITY:=normal}" in
  quiet)   log_threshold=3 ;;
  normal)  log_threshold=2 ;;
  verbose) log_threshold=1 ;;
  *)       log_threshold=2; bad_verbosity=$VERBOSITY ;;  # warned in main()
esac

log() { # level message — printed only when the level meets the VERBOSITY floor
  case "$1" in
    debug) lvl=1 ;; info) lvl=2 ;; warn) lvl=3 ;; error) lvl=4 ;; *) lvl=2 ;;
  esac
  [ "$lvl" -ge "$log_threshold" ] || return 0
  printf '%s [%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "$2"
}
die() { log error "$1"; exit 1; }

# ---- Graceful shutdown (FR11) ------------------------------------------------
term=0
trap 'term=1' TERM INT

nap() { # interruptible sleep — returns early when a signal is trapped
  sleep "$1" &
  wait "$!" 2>/dev/null || true
}

# ---- DNS (FR1, FR9) ----------------------------------------------------------
resolve() { # prints the first IPv4, or nothing
  set -- +short +time=5 +tries=2
  [ -n "${DNS_SERVER:-}" ] && set -- "@$DNS_SERVER" "$@"
  dig "$@" A "$WATCH_HOST" 2>/dev/null \
    | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n1
}

# ---- Rendering (FR2) — literal, regex-free placeholder replacement -----------
render() { # template dest ip
  PH="$PLACEHOLDER" IPV="$3" awk '
    BEGIN { ph = ENVIRON["PH"]; ip = ENVIRON["IPV"] }
    {
      s = $0; out = ""
      while ((p = index(s, ph)) > 0) {
        out = out substr(s, 1, p - 1) ip
        s = substr(s, p + length(ph))
      }
      print out s
    }
  ' "$1" > "$2"
}

persist_state() { # ip — advisory in file modes; the change source in reload-only (FR10)
  d=$(dirname "$STATE_FILE")
  [ -d "$d" ] || return 0
  t=$(mktemp "$d/.state.XXXXXX" 2>/dev/null) || return 0
  if printf '%s\n' "$1" > "$t" && mv -f "$t" "$STATE_FILE"; then
    return 0
  fi
  rm -f "$t"; log warn "could not persist state to $STATE_FILE"
}

read_state() { # prints the last-applied IP (no trailing newline), or nothing
  [ -f "$STATE_FILE" ] && cat "$STATE_FILE" 2>/dev/null
}

# ---- Docker Engine API over the unix socket (restart & reload-only modes) ----
api_get() { curl -fsS --unix-socket "$DOCKER_SOCK" "$API$1"; }
docker_restart() {
  curl -fsS -X POST --unix-socket "$DOCKER_SOCK" "$API/containers/$1/restart" >/dev/null
}

# ---- Health gate (FR6) -------------------------------------------------------
wait_healthy() { # container — 0 if healthy (or running, if no healthcheck)
  i=0; max=$(( HEALTH_TIMEOUT / 2 )); [ "$max" -lt 1 ] && max=1
  while [ "$i" -lt "$max" ]; do
    [ "$term" -eq 1 ] && return 1
    st=$(api_get "/containers/$1/json" 2>/dev/null \
      | jq -r '.State.Health.Status // (if .State.Running then "running" else "down" end)' 2>/dev/null)
    case "$st" in healthy|running) return 0 ;; esac
    i=$(( i + 1 )); sleep 2
  done
  return 1
}

# ---- Dependent discovery (FR7) ----------------------------------------------
# GET /containers/json lists running containers only, so this is running-only by
# design. Match on the target's full ID, short ID, or name.
discover_dependents() { # prints dependent container names
  info=$(api_get "/containers/$CONTAINER/json" 2>/dev/null) || return 0
  gid=$(printf '%s' "$info" | jq -r '.Id')
  name=$(printf '%s' "$info" | jq -r '.Name' | sed 's#^/##')
  api_get "/containers/json" 2>/dev/null | jq -r \
    --arg gid "$gid" --arg nm "$name" '
      .[]
      | .HostConfig.NetworkMode as $m
      | select($m | startswith("container:"))
      | ($m | ltrimstr("container:")) as $ref
      | select(($gid | startswith($ref)) or $ref == $nm)
      | .Names[0] | ltrimstr("/")
    '
}

restart_flow() { # 0 if the target restart was issued, 1 if it failed
  log info "$mode: restarting target $CONTAINER"
  if ! docker_restart "$CONTAINER"; then
    log warn "failed to restart $CONTAINER; will retry next cycle"
    return 1
  fi
  if ! wait_healthy "$CONTAINER"; then
    log warn "target $CONTAINER not healthy within ${HEALTH_TIMEOUT}s; skipping dependents (FR8)"
    return 0
  fi
  log info "target $CONTAINER is healthy"
  [ "$deps" -eq 1 ] || return 0
  discover_dependents | while IFS= read -r dep; do
    [ -n "$dep" ] || continue
    log info "restarting dependent $dep"
    docker_restart "$dep" || log warn "failed to restart dependent $dep"
  done
  return 0
}

# Reload-only mode: no file to render, so STATE_FILE is the change source.
reload_cycle() { # ip
  if [ ! -f "$STATE_FILE" ]; then
    log info "first run: recording $1 without restart (idempotent on redeploy)"
    persist_state "$1"; return
  fi
  last=$(read_state)
  if [ "$1" = "$last" ]; then
    log debug "no change ($WATCH_HOST -> $1; already applied)"; return
  fi
  log info "IP changed ($WATCH_HOST: ${last:-none} -> $1)"
  if restart_flow; then
    persist_state "$1"
  else
    log warn "target restart failed; state not advanced, will retry next cycle"
  fi
}

cycle() {
  ip=$(resolve)
  if [ -z "$ip" ]; then
    log warn "no IPv4 resolved for $WATCH_HOST; skipping cycle (FR9)"
    return
  fi

  if [ "$mode" = reload-only ]; then reload_cycle "$ip"; return; fi

  d=$(dirname "$OUTPUT")
  [ -d "$d" ] || { log warn "output directory missing: $d; skipping cycle"; return; }
  tmp=$(mktemp "$d/.dyndns.XXXXXX" 2>/dev/null) \
    || { log warn "cannot create temp file in $d; skipping cycle"; return; }

  if ! render "$TEMPLATE" "$tmp" "$ip"; then
    log warn "render failed; skipping cycle"; rm -f "$tmp"; return
  fi

  existed=0; [ -f "$OUTPUT" ] && existed=1
  if [ "$existed" -eq 1 ] && cmp -s "$tmp" "$OUTPUT"; then
    rm -f "$tmp"
    log debug "no change ($WATCH_HOST -> $ip; $OUTPUT already current)"
    return
  fi

  if ! mv -f "$tmp" "$OUTPUT"; then
    log warn "atomic update of $OUTPUT failed; skipping cycle"; rm -f "$tmp"; return
  fi
  log info "updated $OUTPUT ($WATCH_HOST -> $ip)"
  persist_state "$ip"

  [ "$mode" = restart ] || return
  if [ "$existed" -eq 0 ]; then
    log info "first run: created $OUTPUT; skipping restart (consumer should start via healthcheck dependency)"
  else
    restart_flow
  fi
}

main() {
  [ -z "${bad_verbosity:-}" ] || log warn "unknown VERBOSITY '$bad_verbosity'; using 'normal'"
  [ -n "${WATCH_HOST:-}" ] || die "WATCH_HOST is required"
  if [ -z "${TEMPLATE:-}" ] && [ -z "${CONTAINER:-}" ]; then
    die "set TEMPLATE (file modes) and/or CONTAINER (restart modes); nothing to do with neither"
  fi
  [ -z "${TEMPLATE:-}" ] || [ -f "$TEMPLATE" ] || die "template not found: $TEMPLATE"

  case "$RESTART_DEPENDENTS" in
    true|TRUE|True|1|yes|on) deps=1 ;;
    *) deps=0 ;;
  esac

  if [ -n "${CONTAINER:-}" ]; then
    if [ -n "${TEMPLATE:-}" ]; then mode=restart; else mode=reload-only; fi
    [ -S "$DOCKER_SOCK" ] \
      || die "restart/reload modes need the Docker socket at $DOCKER_SOCK (mount it, or unset CONTAINER for file-only mode)"
  else
    mode=file-only
  fi

  if [ "$mode" = reload-only ]; then
    log info "docker-dnswatch up: host=$WATCH_HOST mode=$mode interval=${INTERVAL}s container=$CONTAINER state=$STATE_FILE"
  else
    log info "docker-dnswatch up: host=$WATCH_HOST mode=$mode interval=${INTERVAL}s template=$TEMPLATE output=$OUTPUT"
  fi

  while [ "$term" -eq 0 ]; do
    cycle
    [ "$term" -eq 0 ] || break
    nap "$INTERVAL"
  done
  log info "signal received; exiting"
}

main "$@"
