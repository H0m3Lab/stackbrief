# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project uses
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.2.9] - 2026-12-23

### Fixed
- A registry check or security scan that hangs is stopped (after 2 and 30 minutes; `REGCTL_TIMEOUT` and `TRIVY_TIMEOUT` in seconds)
  and its container removed. Before, it kept the lock and every later scan left at once.

## [0.2.8] - 2026-12-22

### Fixed
- When Docker stopped answering in the middle of a scan, the report could say "everything up to date" and forget the known
  findings. The scan counts as failed now and the saved state is kept.
- With `SEVERITY` set to more than HIGH and CRITICAL, the others were listed but not counted ("0 critical, 0 high").
- `scan --no-notify` replaced the report that was sent that day; it writes `<date>-preview` files now.
- A second scan on one day without an AI review left the review of the first one next to the new report.
- A `SCHEDULE` between 02:00 and 03:00 scanned without a pause on the day the clocks go forward.

## [0.2.7] - 2026-12-22

### Fixed
- An image whose registry did not answer was listed under "Up to date". It is now left out of that list, counted in the
  subject ("N image(s) could not be checked for updates"), and what was known about it stays known.
- A newer version of an image that was already in the last report was not marked NEW.
- After a clean report, the next findings were not marked NEW.
- The NEW markers were used up by a report that was never delivered, or by a scan printed with `--no-notify`.
- ntfy and webhook: an HTTP error answer counted as delivered, and the heartbeat confirmed it.
- Images pinned by digest (`name:tag@sha256:...`) and registries with a port were read wrongly. A digest without a tag is
  listed as "version check not possible".
- `SCHEDULE=24:00` and later passed the check and then scanned without a pause; it is refused now.

### Changed
- Container: read-only file system, no Linux capabilities, a health check (can it reach Docker?), and `docker stop` is
  immediate. If your `data` folder belongs to another user than root, run `chown -R root data` once.

### Docs
- Plain-English code comments, section by section (no code changes).

## [0.2.6] - 2026-12-09

### Fixed
- An image whose Trivy scan failed was listed under "Up to date", and the subject could say "everything up to
  date". It is now counted in the subject ("N security scan(s) FAILED"), kept out of the Up to date list, and its
  known CVEs stay known for the next run (Claude weekly audit 2026-12-09).

## [0.2.5] - 2026-12-09

### Security
- The Trivy and regctl helper images are pinned by digest, not only by tag (Trivy gets the Docker socket, so a
  re-pushed tag would run as root on the host). `docs/security.md` said they were pinned in `.env`; corrected, and
  `.env.example` documents `REGCTL_IMAGE` / `TRIVY_IMAGE`. (Claude weekly audit 2026-12-09.)

## [0.2.4] - 2026-12-09

### Fixed
- When Docker could not be reached (or listed no containers), the report said "everything up to date", the saved
  state was wiped (so the next report lost its NEW markers) and the heartbeat confirmed a good run. The scan now
  says it FAILED, keeps the saved state, exits 1 and sends no heartbeat (Claude weekly audit 2026-12-09).

## [0.2.3] - 2026-12-09

### Security
- `NTFY_URL` (the topic URL is the credential of a public ntfy topic) now goes to curl on stdin like the other
  secrets, never as an argument; a URL with a control character is refused.

### Fixed
- smtp, ntfy and webhook deliveries have a time limit, so a hung server cannot hold up the run.

## [0.2.2] - 2026-12-09

### Security
- **Webhook and heartbeat URLs on the command line (medium):** `WEBHOOK_URL` and `HEARTBEAT_URL` usually carry a
  secret token, but they were passed to curl as arguments, so any user on the host could read them in `ps` /
  `/proc/<pid>/cmdline` while the transfer ran. They now go to curl as a config on stdin (`-K -`), like the gateway key
  and the ntfy token; a URL containing a control character is refused (it could add its own curl options), and that
  delivery counts as failed. New test `tests/delivery-secrets.sh` (in CI) runs the real delivery code against a fake
  curl: before the fix both secrets were in curl's arguments. Found by a Codex read-only audit, proven before fixing.

## [0.2.1] - 2026-12-08

### Security
- **Command injection through an image label (high):** the patch-layer label `stackbrief.upstream` /
  `homelab.upstream` is written by the image's author, and its value ended up inside a `sed` program. GNU sed's
  `e` flag runs text as a shell command, so a hostile image could run commands as root in the scanner, which has the
  Docker socket (= the host). The label is now accepted only if it is a plain image reference (otherwise ignored, with a
  note in the report), and no `sed` program is built from data any more (`awk -v`). New test
  `tests/upstream-label.sh` (in CI). Found by Codebrief's weekly AI audit, proven before fixing.

## [0.2.0] - 2026-12-08

### Security
- The SMTP password, `GATEWAY_KEY` and `NTFY_TOKEN` were passed to curl as arguments, so any user on the host could
  read them in `ps` / `/proc/<pid>/cmdline` while a transfer ran. They now go to curl as a config on stdin (`-K -`).

### Added
- Optional **status sources** (`STATUS_SOURCES`, off by default): summary files other apps write (schema
  `<app>-status/1`, e.g. UnraidGuard's hardware/replication summary) become a short `==== Status ====` block above the
  brief, outside the AI-reviewed report. A missing, unknown-format or old file (`STATUS_MAX_AGE_MIN`, default 30) gives
  exactly one line. Neither app depends on the other. Contract tests: `tests/status-sources.sh`.

### Changed
- **The Claude gateway is now its own project, [H0m3Lab/claude-gateway](https://github.com/H0m3Lab/claude-gateway)**: one shared Claude
  container that your other self-hosted apps can use too, with one memory. Stackbrief runs only the scanner
  and reaches the gateway via `GATEWAY_URL` (default `http://claude:8765`) on `GATEWAY_NETWORK`
  (default `claude`). Its review job ships as `jobs/update-review.md`, copied into the gateway's `jobs/`.
- **Upgrading from 0.1.0:** `docker compose down`; install claude-gateway with your AI login, `GATEWAY_KEY`
  and `decisions.md` (from `config/decisions.md`); copy `jobs/update-review.md` into its `jobs/`; remove the
  AI login lines from Stackbrief's `.env`; `docker compose up -d --build`. To keep the AI's memory, copy
  the old `gateway-data` volume's contents into the gateway's `claude-data` volume.

### Added
- `## Brief instructions` in `decisions.md` replaces the first line of the AI section, so the
  wording can be changed without editing the tracked job file.
- `compose.override.yaml` is git-ignored and documented for local paths and networks.

## [0.1.0] - 2026-11-19

First public release.

### Added
- Scanner: newer versions within the image's tag style, rebuilt images, and fixable HIGH/CRITICAL
  CVEs (Trivy), with NEW markers since the last run and per-CVE package lines.
- Gateway: Claude Code in headless mode behind an internal HTTP API, with read/write-only tools in its
  own workspace and its own memory.
- `update-review` job that sorts the report into AI, Admin, and Waiting sections using your
  `decisions.md`; plain report as fallback when the AI is unreachable.
- Notifiers: SMTP, ntfy, webhook, stdout; optional heartbeat URL.
- Patch layers for Debian and Alpine images, followed through the `stackbrief.upstream` label.
- Security model and patch-layer docs, fictional example report, MIT license.
- Project docs (CLAUDE.md, this changelog) and CI (ShellCheck, compose check, Docker builds, secret scan).

### Fixed
- Line endings forced to LF so the scripts work when the repository is cloned on Windows.

[Unreleased]: https://github.com/H0m3Lab/stackbrief/compare/v0.2.9...HEAD
[0.2.2]: https://github.com/H0m3Lab/stackbrief/compare/v0.2.1...v0.2.2
[0.2.1]: https://github.com/H0m3Lab/stackbrief/compare/v0.2.0...v0.2.1
[0.2.0]: https://github.com/H0m3Lab/stackbrief/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/H0m3Lab/stackbrief/releases/tag/v0.1.0
