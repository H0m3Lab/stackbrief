#!/bin/bash
# shellcheck disable=SC2034  # out, rc are read inside the eval'd check strings
# When Docker cannot be listed, the scan must say it FAILED, keep the saved state (NEW markers) and send no
# heartbeat (Claude audit 2026-12-09: it said "everything up to date", wiped the state and pinged the heartbeat).
# Runs the real scan.sh with a fake docker and a fake curl; writes /data and /config, so run it in a container:
#   docker run --rm -v "$PWD:/m:ro" alpine:3.24 sh -c "apk add -q bash jq curl && bash /m/tests/docker-unreachable.sh"
set -u
D=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok() { if eval "$2"; then pass=$((pass+1)); else echo "FAIL: $1"; fail=$((fail+1)); fi; }
mkdir -p "$T/bin" /data/state /config
cat > "$T/bin/docker" <<'X'
#!/bin/bash
[ "$FAKE_DOCKER" = down ] && { echo "Cannot connect to the Docker daemon at unix:///var/run/docker.sock" >&2; exit 1; }
case "$FAKE_DOCKER $1" in
  # gone: lists two containers, then never answers again. partly: one of the two can't be read although it still runs
  "gone ps") n=$(cat "$FAKE_DIR/n" 2>/dev/null || echo 0); echo $((n+1)) > "$FAKE_DIR/n"; [ "$n" = 0 ] && printf 'c1\nc2\n' && exit 0; exit 1 ;;
  "gone "*) exit 1 ;;
  "partly ps") printf 'c1\nc2\n' ;;
  "partly inspect") [ "${@: -1}" = c1 ] && echo "example/app:1.0|sha256:abc|/app" || exit 1 ;;
esac
exit 0   # "empty": running, no containers
X
cat > "$T/bin/curl" <<'X'
#!/bin/bash
cat >> "$FAKE_DIR/curl.log"; printf '%s\n' "$@" >> "$FAKE_DIR/curl.log"; exit 0
X
chmod +x "$T/bin/docker" "$T/bin/curl"
for mode in down empty gone partly; do
  rm -f "$T/n"
  printf 'ver|app:1.0\n' > /data/state/prev-keys.txt; : > "$T/curl.log"
  out=$(env PATH="$T/bin:$PATH" FAKE_DIR="$T" FAKE_DOCKER=$mode NOTIFY=stdout \
        HEARTBEAT_URL='https://ping.example.com/push/BEAT' bash "$D/scanner/scan.sh" 2>&1); rc=$?
  ok "$mode: subject says the scan FAILED"   'grep -q "scan FAILED" <<<"$out"'
  ok "$mode: never 'everything up to date'"  '! grep -q "everything up to date" <<<"$out"'
  ok "$mode: exit code 1"                    '[ "$rc" = 1 ]'
  ok "$mode: no heartbeat"                   '! grep -q "ping.example.com" "$T/curl.log"'
  ok "$mode: saved state kept"               'grep -qx "ver|app:1.0" /data/state/prev-keys.txt'
done
echo "docker-unreachable: $pass passed, $fail failed"
[ "$fail" = 0 ]
