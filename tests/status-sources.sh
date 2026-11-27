#!/bin/bash
# shellcheck disable=SC2034  # STATUS_SOURCES is read by status_block, loaded via eval
# Contract tests for the optional status sources (status_block in scanner/scan.sh).
#   docker run --rm -v "$PWD:/m:ro" alpine:3.24 sh -c "apk add -q bash coreutils jq && bash /m/tests/status-sources.sh"
set -u
D=$(cd "$(dirname "$0")/.." && pwd)
eval "$(sed -n '/^status_block() {/,/^}/p' "$D/scanner/scan.sh")"
pass=0; fail=0
ok() { if eval "$2"; then pass=$((pass+1)); else echo "FAIL: $1"; echo "$out"; fail=$((fail+1)); fi; }
now=$(date -u +%Y-%m-%dT%H:%M:%S.123456789Z); old=$(date -u -d @$(( $(date +%s) - 7200 )) +%Y-%m-%dT%H:%M:%SZ)
jq -n --arg g "$now" '{kind:"unraidguard-status/1",source:"UnraidGuard",generated_at:$g,state:"warning",headline:"1 item(s) need attention",lines:["a: Healthy","b: [31mbad <x>"]}' > /tmp/fresh.json
printf '{"kind":"unraidguard-status/1","source":"UnraidGuard","generated_at":"%s","state":"ok","headline":"x","lines":[]}' "$old" > /tmp/old.json
echo '{"kind":"unraidguard-status/2","generated_at":"2026-01-01T00:00:00Z"}' > /tmp/newer.json
echo 'not json' > /tmp/bad.json
STATUS_SOURCES=""; out=$(status_block); ok "empty sources print nothing" '[ -z "$out" ]'
STATUS_SOURCES="/tmp/fresh.json"; out=$(status_block)
ok "fresh: headline line" 'echo "$out" | grep -q "^- UnraidGuard: WARNING - 1 item(s) need attention$"'
ok "fresh: lines indented" '[ "$(echo "$out" | grep -c "^    ")" = 2 ]'
ok "fresh: control chars stripped" '! echo "$out" | grep -q "$(printf "\033")"'
STATUS_SOURCES="/tmp/old.json"; out=$(status_block); ok "stale: one line" '[ "$(echo "$out" | wc -l)" = 1 ] && echo "$out" | grep -q "is stale"'
STATUS_SOURCES="/tmp/newer.json"; out=$(status_block); ok "unknown version: one line" '[ "$(echo "$out" | wc -l)" = 1 ] && echo "$out" | grep -q "unknown format"'
STATUS_SOURCES="/tmp/bad.json,/tmp/missing.json"; out=$(status_block); ok "unreadable: one line each" '[ "$(echo "$out" | wc -l)" = 2 ]'
echo "passed $pass, failed $fail"; [ $fail = 0 ]
