#!/bin/bash
# shellcheck disable=SC2034  # out, rc are read inside the eval'd check strings
# A failed Trivy scan must never be reported as "up to date" (Claude audit 2026-12-09: the image landed in the
# "Up to date" list and the subject could say "everything up to date"), and its known CVEs must stay known.
# Runs the real scan.sh with a fake docker (one container; regctl answers nothing; Trivy fails). Writes /data:
#   docker run --rm -v "$PWD:/m:ro" alpine:3.24 sh -c "apk add -q bash jq curl && bash /m/tests/trivy-failure.sh"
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
echo "trivy-failure: $pass passed, $fail failed"
[ "$fail" = 0 ]
