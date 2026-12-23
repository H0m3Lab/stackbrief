#!/bin/bash
# shellcheck disable=SC2034  # out, rc are read inside the eval'd check strings
# A failed Trivy scan must never be reported as "up to date" (Claude audit 2026-12-09: the image landed in the
# "Up to date" list and the subject could say "everything up to date"), and its known CVEs must stay known.
# Runs the real scan.sh with a fake docker (one container; regctl answers nothing; Trivy fails). Writes /data:
#   docker run --rm -v "$PWD:/m:ro" alpine:3.24 sh -c "apk add -q bash jq curl coreutils && bash /m/tests/trivy-failure.sh"
set -u
D=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok() { if eval "$2"; then pass=$((pass+1)); else echo "FAIL: $1"; fail=$((fail+1)); fi; }
mkdir -p "$T/bin" /data/state /config
cat > "$T/bin/docker" <<'X'
#!/bin/bash
case "$1 $2" in
  "ps -q") echo c1 ;;
  "inspect -f") echo "example/app:1.0|sha256:abc123|/app" ;;
  "image inspect") echo "" ;;
  run*) case "$*" in *trivy*) echo "FATAL unable to initialize: database download failed" >&2; exit 1 ;; esac ;;
esac
exit 0
X
chmod +x "$T/bin/docker"
printf 'cve|example/app|CVE-2026-0001\n' > /data/state/prev-keys.txt
out=$(env PATH="$T/bin:$PATH" NOTIFY=stdout bash "$D/scanner/scan.sh" 2>&1); rc=$?
ok "subject says a security scan FAILED"      'grep -q "security scan(s) FAILED" <<<"$out"'
ok "never 'everything up to date'"            '! grep -q "everything up to date" <<<"$out"'
ok "image not in the Up to date list"         '! sed -n "/== Up to date/,/^== /p" <<<"$out" | grep -q "example/app"'
ok "the failure is in the notes"              'grep -q "example/app:1.0: security scan failed" <<<"$out"'
ok "known CVE kept for the next run"          'grep -qx "cve|example/app|CVE-2026-0001" /data/state/prev-keys.txt'
# 0.2.8: severities other than CRITICAL and HIGH are counted too; a container that ended during the scan is no failure
cat > "$T/bin/docker" <<'X'
#!/bin/bash
case "$1 $2" in
  "ps -q") if [ -e "$FAKE_DIR/second" ]; then echo c1; else touch "$FAKE_DIR/second"; printf 'c1\nended\n'; fi ;;
  "inspect -f") [ "${@: -1}" = c1 ] && echo "example/app:1.0|sha256:abc123|/app" || exit 1 ;;
  "image inspect") echo "" ;;
  run*) case "$*" in *trivy*) echo '{"Results":[{"Class":"os-pkgs","Vulnerabilities":[{"Severity":"MEDIUM","VulnerabilityID":"CVE-1","PkgName":"a","InstalledVersion":"1","FixedVersion":"2"},{"Severity":"MEDIUM","VulnerabilityID":"CVE-2","PkgName":"b","InstalledVersion":"1","FixedVersion":"2"},{"Severity":"HIGH","VulnerabilityID":"CVE-3","PkgName":"c","InstalledVersion":"1","FixedVersion":"2"}]}]}' ;; esac ;;
esac
exit 0
X
mkdir -p /data/reports; echo old > "/data/reports/$(date +%F)-review.txt"
out=$(env PATH="$T/bin:$PATH" FAKE_DIR="$T" NOTIFY=stdout SEVERITY=MEDIUM,HIGH,CRITICAL bash "$D/scanner/scan.sh" 2>&1); rc=$?
ok "medium findings are counted"              'grep -q "0 critical, 1 high, 2 medium" <<<"$out"'
ok "an ended container does not fail the scan" '[ "$rc" = 0 ] && ! grep -q "scan FAILED" <<<"$out"'
ok "no old AI review next to a new report"    '! ls /data/reports/*-review.txt >/dev/null 2>&1'
# 0.2.9: a Trivy that hangs is stopped, its container removed, and the image counts as "scan failed"
cat > "$T/bin/docker" <<'X'
#!/bin/bash
case "$1 $2" in
  "ps -q") echo c1 ;;
  "inspect -f") echo "example/app:1.0|sha256:abc123|/app" ;;
  "image inspect") echo "" ;;
  "rm -f") echo "$3" >> "$FAKE_DIR/removed" ;;
  run*) case "$*" in *trivy*) exec sleep 60 ;; esac ;;
esac
exit 0
X
start=$SECONDS
out=$(env PATH="$T/bin:$PATH" FAKE_DIR="$T" TRIVY_TIMEOUT=2 NOTIFY=stdout bash "$D/scanner/scan.sh" 2>&1); rc=$?
ok "a hanging scan ends"                      '[ $((SECONDS - start)) -lt 40 ]'
ok "it counts as failed, with the reason"     'grep -q "security scan failed (stopped after 2 seconds" <<<"$out"'
ok "its container is removed"                 'grep -q "^stackbrief-tool-" "$T/removed"'
echo "trivy-failure: $pass passed, $fail failed"
[ "$fail" = 0 ]
