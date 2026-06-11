# Contributing

Thanks for your interest in `docker-dnswatch`! Bug reports, fixes, and small
focused improvements are welcome.

## Ground rules

The tool is deliberately small and has a few hard constraints. PRs that break
them won't be merged:

- **POSIX `sh` only** (`/bin/sh`, busybox-compatible) — no bash, no bashisms.
  ShellCheck enforces this.
- **Alpine base, minimal image** — in-image tools are limited to `curl`,
  `bind-tools` (`dig`), and `jq`. Don't add dependencies without a strong reason.
- **Stay generic** — nothing in the core logic should be specific to gluetun,
  WireGuard, or VPNs; those are just examples.
- See the [scope & non-goals](README.md#scope--non-goals) before proposing a
  feature (no IPv6, no env-var injection, no multi-host, no push/event path).

## Linting

Keep ShellCheck warning-free. No system install is needed:

```sh
uvx --from shellcheck-py shellcheck -s sh docker-dnswatch.sh
```

(or `shellcheck -s sh docker-dnswatch.sh` if you have ShellCheck installed.)
The Dockerfile is linted with [hadolint](https://github.com/hadolint/hadolint).

## Building & testing

```sh
docker build -t ghcr.io/gmasse/docker-dnswatch:latest .
```

Exercise the three modes with the bundled compose files — restart
(`docker-compose.yml`), file-only (`docker-compose.file-only.yml`), and
reload-only (`docker-compose.reload-only.yml`). Point `WATCH_HOST` at a hostname
you control so you can flip its A record and watch the render/restart happen.

CI (GitHub Actions) runs ShellCheck, hadolint, a Docker build, and
`docker compose config` validation on every push and PR — please make sure it's
green.

## Commit messages

This project uses [Conventional Commits](https://www.conventionalcommits.org/).
Format each commit subject as `type(scope): summary`, where `type` is one of
`feat`, `fix`, `docs`, `refactor`, `test`, `build`, `ci`, or `chore`; `scope` is
optional. Keep the summary in the imperative mood. Examples:

```
feat: add reload-only mode
fix(health): retry restart when STATE_FILE write fails
docs: document the HEALTH_TIMEOUT default
ci: bump actions/checkout to v6
```

## Branching

Development happens on the `dev` branch; `main` holds released code. Open PRs
against **`dev`** (Dependabot does too). When a batch on `dev` is ready to ship,
it's merged into `main` via a `dev` → `main` PR, and a `v*` tag cut from `main`
triggers the image publish. CI runs on pushes to both branches and on every PR.

## Pull requests

- Target the **`dev`** branch, not `main`.
- Keep changes focused; one logical change per PR.
- Use Conventional Commits for the subject (see above).
- Update `README.md` if you change behaviour, configuration, or modes.
- Describe how you tested the change.
