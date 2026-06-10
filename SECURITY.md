# Security Policy

## Reporting a vulnerability

Please report security issues **privately** — do not open a public issue.

Use GitHub's private vulnerability reporting:
**Security → Report a vulnerability** on
<https://github.com/gmasse/docker-dnswatch/security/advisories/new>.

I'll acknowledge the report and work with you on a fix and coordinated
disclosure. There is no formal SLA — this is a small, best-effort project.

## Supported versions

Fixes land on `main` and in the latest published image
(`ghcr.io/gmasse/docker-dnswatch:latest`). There is no long-term support branch.

## Security model & trade-offs

`docker-dnswatch` is intentionally simple. Be aware of the following before
deploying it:

- **Mounting the Docker socket grants root-equivalent host access.** Restart and
  reload-only modes talk to `/var/run/docker.sock` directly (no
  `docker-socket-proxy` or fine-grained API authorization — an accepted
  trade-off). Anything that can reach the socket can control every container and,
  effectively, the host. **File-only mode needs no socket** and is the safer
  default when you don't need restarts.
- **The container runs as root** (Alpine default) so it can read/write the
  bind-mounted config files and reach the socket. Limit what you mount in.
- **Keep secrets out of the rendered/template files in source control.** A
  WireGuard `wg.conf` holds a `PrivateKey`; the example mounts it from a
  gitignored `./config`. The tool never logs secrets — it logs only the resolved
  IP and the actions it takes.
- **Resolved input is validated.** Only a syntactically valid IPv4 A record is
  ever substituted into the output; a failed or empty lookup skips the cycle
  without writing or restarting.

If you find a way to escalate beyond these documented trade-offs (e.g. command
injection via a hostname, container name, or template), that is a vulnerability —
please report it.
