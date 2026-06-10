# docker-dnswatch

[![CI](https://github.com/gmasse/docker-dnswatch/actions/workflows/ci.yml/badge.svg)](https://github.com/gmasse/docker-dnswatch/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![GHCR](https://img.shields.io/badge/ghcr.io-docker--dnswatch-2496ED?logo=docker&logoColor=white)](https://github.com/gmasse/docker-dnswatch/pkgs/container/docker-dnswatch)

A lightweight Alpine/POSIX-sh Docker service that keeps a config file in sync
with a **dynamic-DNS hostname** and, optionally, restarts the container that
depends on it.

It polls `WATCH_HOST` on an interval, resolves its IPv4 **A** record, and — only
when the result changes — re-renders a template into `OUTPUT` (atomically). In
**restart mode** it then restarts the target container and, once that is healthy,
any containers sharing its network namespace. In **file-only mode** it just keeps
the file current and never touches Docker. In **reload-only mode** it writes no
file at all and simply restarts the container when the IP changes.

## Modes

| Mode            | When (`CONTAINER` × `TEMPLATE`) | Behaviour |
|-----------------|---------------------------------|-----------|
| **Restart**     | both set                        | Write file → restart target → wait healthy → restart namespace dependents. Needs the Docker socket. |
| **File-only**   | `TEMPLATE` set, `CONTAINER` unset | Write file and stop. **No** Docker API calls; no socket required. |
| **Reload-only** | `CONTAINER` set, `TEMPLATE` unset | Restart target on change → wait healthy → restart namespace dependents. **No file written**; needs the Docker socket. |

Mode is selected by the **combination** of `CONTAINER` and `TEMPLATE` — there is
no separate flag:

| `CONTAINER` | `TEMPLATE` | Mode          |
|-------------|-----------|---------------|
| set         | set       | Restart       |
| unset       | set       | File-only     |
| set         | unset     | Reload-only   |
| unset       | unset     | error (nothing to do) |

In the file modes, change detection is a byte-compare of the rendered candidate
against `OUTPUT`. In reload-only there is no file to compare, so the persisted
last-applied IP in `STATE_FILE` is the source of truth — keep it on a mounted
volume.

## Quick start

### Restart mode — gluetun (the common case)

gluetun can't use a DNS hostname for its WireGuard endpoint: `WIREGUARD_ENDPOINT_IP`
must be a literal IP ([passteque/gluetun#788](https://github.com/passteque/gluetun/issues/788)).
When your VPN peer sits behind dynamic DNS, docker-dnswatch resolves the hostname,
renders the current IP into gluetun's `wg0.conf`, restarts gluetun, waits for it to
become healthy, then restarts every container routed through it
(`network_mode: "service:gluetun"`).

```sh
mkdir -p config wireguard
cp wg0.conf.template.example config/wg0.conf.template   # fill in your keys; keep Endpoint = {{IP}}:51820
docker compose up -d
```

This is `docker-compose.yml`; the parts that matter:

```yaml
services:
  docker-dnswatch:
    image: ghcr.io/gmasse/docker-dnswatch:latest
    environment:
      WATCH_HOST: vpn.example.com          # your VPN endpoint's dynamic-DNS hostname
      CONTAINER: gluetun                   # set ⇒ restart mode
      TEMPLATE: /config/wg0.conf.template  # input: a wg0.conf with Endpoint = {{IP}}:51820
      OUTPUT: /wireguard/wg0.conf          # rendered file gluetun consumes
      RESTART_DEPENDENTS: "true"           # also restart gluetun's netns dependents (off by default)
    volumes:
      - ./config:/config:ro
      - ./wireguard:/wireguard           # rendered wg0.conf — mount the DIRECTORY
      - dnswatch-state:/state            # docker-managed state (last_ip)
      - /var/run/docker.sock:/var/run/docker.sock   # ⚠ root-equivalent host access

  gluetun:
    image: qmcgaw/gluetun
    container_name: gluetun              # matches CONTAINER above
    cap_add: ["NET_ADMIN"]
    devices: ["/dev/net/tun:/dev/net/tun"]
    environment:
      VPN_SERVICE_PROVIDER: custom
      VPN_TYPE: wireguard                # keys + Endpoint come from the rendered wg0.conf
    volumes:
      - ./wireguard:/gluetun/wireguard:ro   # gluetun reads /gluetun/wireguard/wg0.conf
    depends_on:
      docker-dnswatch:
        condition: service_healthy       # start only after wg0.conf is rendered

  # routed-app shares gluetun's network namespace, so it's a "dependent":
  # docker-dnswatch discovers it and restarts it once gluetun is healthy again.
  routed-app:
    image: your-vpn-routed-app           # ← replace with your real app behind the VPN
    network_mode: "service:gluetun"      # shares gluetun's namespace ⇒ a dependent
    depends_on:
      gluetun:
        condition: service_healthy

volumes:
  dnswatch-state:
```

gluetun extracts the WireGuard fields (keys, `Address`, `Endpoint`) from
`/gluetun/wireguard/wg0.conf` and re-reads them on restart. Containers that route
through gluetun (`network_mode: "service:gluetun"`, like `routed-app` here) lose
networking while gluetun restarts, so docker-dnswatch discovers them and restarts
them once gluetun is healthy again — the example enables this with
`RESTART_DEPENDENTS: true` (off by default). Mounting the socket is
**root-equivalent host access** — see the
**Security** section below.

> **Mount the directory, not the file.** Bind-mount the *folder* (`./wireguard` →
> `/gluetun/wireguard`), never the rendered file directly
> (`./wireguard/wg0.conf:/gluetun/wireguard/wg0.conf`). docker-dnswatch updates the
> file by atomic rename, which swaps its inode — a single-file bind mount stays
> pinned to the old inode, so gluetun keeps reading the stale config and never sees
> the new IP. A directory mount always resolves the current file.

### File-only mode

```sh
mkdir -p config
cp wg0.conf.template.example config/template          # edit for your needs
docker compose -f docker-compose.file-only.yml up -d
```

`docker-dnswatch` writes `config/output` and refreshes it whenever the IP changes.
Whatever consumes the file is responsible for reloading it.

### Reload-only mode

```sh
docker compose -f docker-compose.reload-only.yml up -d
```

Set `CONTAINER` but **no** `TEMPLATE`/`OUTPUT`. On change, `docker-dnswatch` writes no
file — it just restarts `CONTAINER` (then waits for it to be healthy and restarts
namespace dependents, like restart mode). Use this when the consumer resolves
`WATCH_HOST` itself at startup and only needs a kick when the IP moves. Needs the
Docker socket; no config volume.

## Providing the template

The template is a **file** containing `{{IP}}`. Bind-mount it into the container
and point `TEMPLATE` at it — there is **no default**, so it must be set (the
gluetun example sets `TEMPLATE: /config/wg0.conf.template` and mounts `./config`):

```sh
cp wg0.conf.template.example config/wg0.conf.template   # then edit it
```

Every `{{IP}}` is replaced with the resolved address and the result is written to
`OUTPUT`. `wg0.conf.template.example` is a ready-to-edit WireGuard `wg.conf`; any text file
with the placeholder works.

## Configuration

All configuration is via environment variables.

| Variable             | Required | Default            | Description |
|----------------------|----------|--------------------|-------------|
| `WATCH_HOST`         | yes      | —                  | Dynamic-DNS hostname to resolve, e.g. `dyndns.domain.com`. |
| `CONTAINER`          | no\*     | (empty)            | Name or ID of the container to restart on change. Set it for restart/reload-only mode; leave empty for file-only mode. |
| `TEMPLATE`           | no\*     | —                  | In-container path to the template file with the placeholder. Required for the file modes; **omit it to select reload-only mode.** No default. |
| `OUTPUT`             | no       | `/config/output`   | Generated file (file modes only). |
| `PLACEHOLDER`        | no       | `{{IP}}`           | Token replaced with the resolved IP (file modes only). |
| `INTERVAL`           | no       | `300`              | Seconds between DNS polls. |
| `DNS_SERVER`         | no       | (empty)            | Resolver to query directly (e.g. `1.1.1.1`) to bypass local caching. |
| `RESTART_DEPENDENTS` | no       | `false`            | Also restart containers sharing the target's namespace (restart & reload-only modes). |
| `HEALTH_TIMEOUT`     | no       | `60`               | Max seconds to wait for the target to become healthy after restart. |
| `STATE_FILE`         | no       | `/state/last_ip`   | Persisted last-applied IP. Advisory in the file modes; the **change source** in reload-only. Put it on a mounted volume. |
| `VERBOSITY`          | no       | `normal`           | Log verbosity: `quiet` (warnings/errors only), `normal` (info+; hides the per-cycle "no change" heartbeat), or `verbose` (everything). |

\* Set at least one of `CONTAINER` / `TEMPLATE` — their combination selects the
mode (see [Modes](#modes)). With neither set there is nothing to do and the
service exits.

## First-run ordering (healthcheck gating)

On a fresh setup the first resolution **writes the file but does not restart**
anything — there is nothing running yet to restart. Instead, the image exposes a
`HEALTHCHECK` that passes only once `OUTPUT` has been rendered, so a consumer can
gate its own startup on it:

```yaml
depends_on:
  docker-dnswatch:
    condition: service_healthy
```

The consumer then starts only after a valid file exists. This handles boot
ordering; ongoing IP changes are still handled by restart mode. Note it is a
*hard* dependency: if DNS never resolves on first boot, the consumer will not
start (fail-closed).

**Reload-only first run** works the same in spirit: with no `STATE_FILE` yet, the
first resolution is **recorded but does not restart** the target (it just started
and already resolved the current IP, so a restart would be spurious). The
container's own healthcheck passes once `STATE_FILE` exists. The trade-off: if the
IP changed while docker-dnswatch was down, the target is restarted on the *next*
change, not at startup — so keep `STATE_FILE` on a persisted volume.

## Behavioural choices

- **Dependents: running-only.** Only currently-running namespace-sharers are
  restarted; deliberately stopped containers are left alone.
- **Logging:** plain timestamped lines to stdout (`<ts> [level] message`).
  `VERBOSITY` sets the floor — `normal` (default) shows real actions but hides
  the per-cycle "no change" heartbeat; `verbose` adds that heartbeat (a `debug`
  line); `quiet` drops to warnings/errors only.
- **First run:** write-only (file modes) / record-only (reload-only) — no restart;
  paired with healthcheck gating.
- **Reload-only retries.** If a restart fails after an IP change, `STATE_FILE` is
  **not** advanced, so the next cycle retries until it succeeds.

## Notes & gotchas

- **Bind-mount the directory, not the single file**, when a consumer reads
  `OUTPUT`. docker-dnswatch writes atomically (`mv` into place), which swaps the
  file's inode; a single-file bind mount keeps pointing at the old inode, while a
  directory mount always resolves the current one.
- **Idempotent:** the rendered candidate is byte-compared against the existing
  `OUTPUT`; recreating the service with an already-correct file triggers no write
  and no restart.
- **IPv4 only**, one hostname per instance, polling only — run multiple instances
  for multiple hostnames.

## Scope & non-goals

`docker-dnswatch` is deliberately small and generic. Out of scope by design:

- **Environment-variable injection.** The resolved IP is written to a file and the
  consumer is *restarted*, never *recreated* — `docker restart` re-reads
  bind-mounted files, not env vars or `env_file`. The tool is strictly file-based;
  there is no env endpoint.
- **IPv6 / AAAA records.** IPv4 A records only; the first valid address is used.
- **Multiple hostnames per instance.** One hostname each — run several instances.
- **Event/push updates.** Polling on `INTERVAL` only.
- **Fine-grained Docker API authorization** (e.g. `docker-socket-proxy`). Restart
  and reload-only modes mount the socket directly — an accepted trade-off (see
  **Security** below).

## ⚠ Security

**Restart and reload-only modes mount the Docker socket** (`/var/run/docker.sock`).
That grants the container **root-equivalent access to the host** — anything able
to talk to the socket can control every container and, effectively, the host. This
is an accepted trade-off for the modes that restart a container (no socket-proxy
is used). **File-only mode needs no socket** and is the safer default when you
don't need restarts.

Keep secrets out of source control: the template (a WireGuard `wg0.conf` holds a
`PrivateKey`) under `./config` and the rendered `wg0.conf` under `./wireguard` are
both gitignored.

## Install

Pre-built multi-arch images (amd64/arm64) are published to the GitHub Container
Registry on each release:

```sh
docker pull ghcr.io/gmasse/docker-dnswatch:latest
```

The compose examples reference this image, so `docker compose up -d` pulls it. To
build from source instead (e.g. to test local changes), tag your build with the
same name so the examples pick it up:

```sh
docker build -t ghcr.io/gmasse/docker-dnswatch:latest .
```

The image is Alpine-based and contains only the script plus `curl`, `bind-tools`
(`dig`), and `jq`.

## License

[MIT](LICENSE) © Germain Masse
