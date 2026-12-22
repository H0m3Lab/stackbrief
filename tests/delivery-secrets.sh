#!/bin/bash
# shellcheck disable=SC2034  # out, rc are read inside the eval'd check strings
# WEBHOOK_URL and HEARTBEAT_URL often carry a secret token (a Discord/Slack webhook path, a ping key). Like the other
# secrets they must reach curl as a config on stdin (-K -), never as an argument: arguments are visible to every user of
# the host in ps and /proc/<pid>/cmdline. This runs scan.sh's real delivery code against a fake curl that records its
# arguments and its stdin.
#   docker run --rm -v "$PWD:/m:ro" alpine:3.24 sh -c "apk add -q bash jq && bash /m/tests/delivery-secrets.sh"
set -u
D=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok() { if eval "$2"; then pass=$((pass+1)); else echo "FAIL: $1"; fail=$((fail+1)); fi; }

# --- the code under test: the helpers + everything from "# ---- deliver" to the end of scan.sh
{ echo 'set -u'; echo 'SCAN_FAILED=0'
  sed -n '/^cfgq() /p' "$D/scanner/scan.sh"
  sed -n '/^cfg_url() {/,/^}/p' "$D/scanner/scan.sh"
  sed -n '/^# ---- deliver/,$p' "$D/scanner/scan.sh"; } > "$T/deliver.sh"

# --- fake curl: one line per argument in argv.log, whatever came on stdin in stdin.log
mkdir -p "$T/bin" "$T/work"
cat > "$T/bin/curl" <<'EOF'
#!/bin/bash
printf '%s\n' "$@" >> "$FAKE_DIR/argv.log"
cat >> "$FAKE_DIR/stdin.log"; echo >> "$FAKE_DIR/stdin.log"
exit 0
EOF
chmod +x "$T/bin/curl"
echo "report text" > "$T/work/msg"; : > "$T/work/keys"
run() {   # run the delivery code with the given extra environment; sets rc and out
  : > "$T/argv.log"; : > "$T/stdin.log"
  out=$(env PATH="$T/bin:$PATH" FAKE_DIR="$T" WORK="$T/work" STATE="$T/state" SUBJ="Stackbrief test" TODAY=2026-01-01 "$@" \
        bash "$T/deliver.sh" 2>&1); rc=$?
}

HOOK='https://hooks.example.com/api/webhooks/123/WEBHOOK-SECRET-TOKEN'
BEAT='https://ping.example.com/api/push/HEARTBEAT-SECRET?status=up&msg=OK'

run NOTIFY=webhook WEBHOOK_URL="$HOOK" HEARTBEAT_URL="$BEAT"
ok "webhook + heartbeat: delivery succeeds"          '[ "$rc" = 0 ]'
ok "webhook secret is not a curl argument"           '! grep -q WEBHOOK-SECRET "$T/argv.log"'
ok "heartbeat secret is not a curl argument"         '! grep -q HEARTBEAT-SECRET "$T/argv.log"'
ok "webhook URL goes to curl as config on stdin"     'grep -qxF "url = \"$HOOK\"" "$T/stdin.log"'
ok "heartbeat URL goes to curl as config on stdin"   'grep -qxF "url = \"$BEAT\"" "$T/stdin.log"'
ok "webhook body still sent (from a file)"           'grep -q "^--data-binary$" "$T/argv.log" && grep -q "^@$T/work/" "$T/argv.log"'

# quote and backslash are escaped for curl's config syntax
run NOTIFY=webhook WEBHOOK_URL='https://hooks.example.com/a"b\c'
ok "quote and backslash escaped"                     'grep -qxF "url = \"https://hooks.example.com/a\\\"b\\\\c\"" "$T/stdin.log"'

# a control character (newline) could add its own curl options to the config: refused, curl never runs
run NOTIFY=webhook WEBHOOK_URL=$'https://hooks.example.com/x\noutput = "/etc/passwd"'
ok "newline in WEBHOOK_URL: refused, exit 1"         '[ "$rc" = 1 ] && [ ! -s "$T/argv.log" ]'
run NOTIFY=stdout HEARTBEAT_URL=$'https://ping.example.com/x\rinsecure'
ok "control char in HEARTBEAT_URL: refused, exit 1"  '[ "$rc" = 1 ] && [ ! -s "$T/argv.log" ]'

# ntfy (Antigravity audit 2026-12-09): the topic URL is the credential of a public topic
NTFY='https://ntfy.example.com/NTFY-SECRET-TOPIC'
run NOTIFY=ntfy NTFY_URL="$NTFY" NTFY_TOKEN=tk_TOKENVALUE   # guard:allow gitleaks:allow (fake test value)
ok "ntfy: delivery succeeds"                         '[ "$rc" = 0 ]'
ok "ntfy topic is not a curl argument"               '! grep -q NTFY-SECRET-TOPIC "$T/argv.log"'
ok "ntfy URL goes to curl as config on stdin"        'grep -qxF "url = \"$NTFY\"" "$T/stdin.log"'
ok "ntfy token still on stdin, not an argument"      'grep -q "Bearer tk_TOKENVALUE" "$T/stdin.log" && ! grep -q TOKENVALUE "$T/argv.log"'
run NOTIFY=ntfy NTFY_URL=$'https://ntfy.example.com/x\ninsecure'
ok "control char in NTFY_URL: refused, exit 1"       '[ "$rc" = 1 ] && [ ! -s "$T/argv.log" ]'

# no heartbeat when it is not set
run NOTIFY=stdout
ok "no HEARTBEAT_URL: curl not called"               '[ "$rc" = 0 ] && [ ! -s "$T/argv.log" ]'

echo "passed $pass, failed $fail"; [ $fail = 0 ]
