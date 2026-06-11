# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

`docker-dnswatch` is a lightweight Docker service that resolves a dynamic-DNS
hostname and, when the IPv4 changes, either rewrites a bind-mounted config file
from a template, restarts a dependent container, or both. See **README.md** for
usage and design notes; this file captures the constraints to preserve when
changing behaviour. Deliverables: `docker-dnswatch.sh`, `Dockerfile`, three compose
examples (`docker-compose.yml` restart, `docker-compose.file-only.yml`,
`docker-compose.reload-only.yml`), an example `template`, and `README.md`.

Three modes, selected by the **combination** of `CONTAINER` and `TEMPLATE`:
restart (both set — file + restart), file-only (`TEMPLATE` only — write, no
Docker), and reload-only (`CONTAINER` only — restart on change, **no file**;
change detected via `STATE_FILE`).

## Commit messages

Use [Conventional Commits](https://www.conventionalcommits.org/):
`type(scope): summary` with `type` one of `feat`, `fix`, `docs`, `refactor`,
`test`, `build`, `ci`, `chore` (scope optional, imperative summary). See
**CONTRIBUTING.md** for examples.

## Branching

Work on the `dev` branch; `main` holds released code. New work and Dependabot
PRs target `dev`; shipping is a `dev` → `main` PR, after which a `v*` tag cut
from `main` triggers the image publish. Don't commit directly to `main` (the one
exception is `.github/dependabot.yml`, which Dependabot reads only from the
default branch). CI runs on pushes to both branches and on every PR.

## Hard constraints

- **POSIX `sh` only** (`/bin/sh`, busybox-compatible). No bash, no bashisms.
- Base image `alpine` (pin a version). In-image tools limited to `curl`,
  `bind-tools` (`dig`), `jq` — keep the image minimal (AC10).
- Docker API access is `curl --unix-socket /var/run/docker.sock` only.
- Use the first resolved **A** record (IPv4). No IPv6/AAAA. One hostname per
  instance. Polling only — no event/push path.
- Strictly file-based: `docker restart` re-reads files, not env, so OUTPUT must
  be a file and the resolved value is never injected into the consumer's
  environment. `TEMPLATE` is the in-container path to the template file and has
  **no default**: set it explicitly for the file modes (like OUTPUT in the compose
  examples), or **omit it to select reload-only mode** (no file written).
- Lint shell with `uvx --from shellcheck-py shellcheck -s sh docker-dnswatch.sh` (no
  system install needed); keep it warning-free. ShellCheck enforces the no-bashisms rule.

## Pitfalls Claude must get right

- **Idempotency**: render to a temp file and byte-compare against `OUTPUT`; only
  update when it differs. Recreating the service must not trigger spurious
  writes/restarts.
- **Atomic writes**: write temp file then `mv` into place — never leave a
  half-written `OUTPUT` (the consumer may read at any moment).
- **Mode detection is the `CONTAINER` × `TEMPLATE` combination** (no separate
  flag): `CONTAINER` empty + `TEMPLATE` set → file-only, which must make **zero**
  Docker API calls and needs no socket; `CONTAINER` set + `TEMPLATE` set →
  restart; `CONTAINER` set + `TEMPLATE` unset → reload-only (restart on change,
  no file, `STATE_FILE` is the change source). Reload-only's first run records the
  IP without restarting, and a failed restart does not advance `STATE_FILE` (retry
  next cycle).
- **Dependent restart ordering**: restart the target, wait until healthy (or
  running if no healthcheck) within `HEALTH_TIMEOUT`, *then* restart namespace
  dependents. They cannot start while the namespace owner is down. Applies in both
  restart and reload-only modes.
- DNS failure / no IPv4: log and skip the cycle without writing or restarting.
- Handle `SIGTERM`/`SIGINT` so `docker stop` exits within a couple of seconds.

Known-good `jq` fragments for dependent discovery and the health gate live in
`docker-dnswatch.sh` (`discover_dependents` and `wait_healthy`) — adapt those
rather than reinventing.

## Resolved design decisions

Choices that aren't obvious from the code (documented under README.md's
"Behavioural choices"): dependents are **running-only** (not `?all=true`); logging
is **plain timestamped lines** to stdout (not JSON), gated by `VERBOSITY`; and the
first successful resolution **writes/records but does not restart** — boot ordering
is handled by the image `HEALTHCHECK` plus a consumer
`depends_on: condition: service_healthy`. Preserve these unless deliberately
changing them.
