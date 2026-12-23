#!/bin/bash
# shellcheck disable=SC2034  # out, rc are read inside the eval'd check strings
# What counts as NEW, what counts as delivered, and how image references are read. Runs the real scan.sh with a fake
# docker and curl. Writes /data and /config:
#   docker run --rm -v "$PWD:/m:ro" alpine:3.24 sh -c "apk add -q bash jq coreutils && bash /m/tests/report-state.sh"
set -u
D=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok() { if eval "$2"; then pass=$((pass+1)); else echo "FAIL: $1"; fail=$((fail+1)); fi; }
mkdir -p "$T/bin" /data/state /config
# REF = the image that runs, TAGS = what the registry lists ("down" = no answer), DIGEST = what the registry has
cat > "$T/bin/docker" <<'X'
#!/bin/bash
case "$1 $2" in
  "ps -q") echo c1 ;;
  "inspect -f") echo "$REF|sha256:abc123|/app" ;;
  "image inspect") case "$*" in *Labels*) echo "" ;; *len*) echo 1 ;; *) echo "x@sha256:running" ;; esac ;;
  run*) echo "$*" >> "$CALLS"
    case "$*" in
      *trivy*) echo '{"Results":[]}' ;;
      *"tag ls"*) [ "$TAGS" = down ] && exit 1; tr ' ' '\n' <<<"$TAGS" ;;
      *"image digest"*) [ "$TAGS" = down ] && exit 1; echo "sha256:${DIGEST:-running}" ;;
    esac ;;
esac
exit 0
X
printf '#!/bin/bash\nexit 0\n' > "$T/bin/sleep"
printf '#!/bin/bash\ncat >/dev/null\n[[ " $* " == *" -fsS "* ]] && exit "${CURL_RC:-0}"\nexit 0\n' > "$T/bin/curl"
chmod +x "$T/bin/"*
S=/data/state/prev-keys.txt
scan() { : > "$T/calls"; out=$(env PATH="$T/bin:$PATH" CALLS="$T/calls" NOTIFY="${NOTIFY:-stdout}" WEBHOOK_URL=http://192.0.2.1/x bash "$D/scanner/scan.sh" "$@" 2>&1); rc=$?; }
export REF=example/app:1.0 TAGS="1.0 1.1" DIGEST=running CURL_RC=0

rm -f $S; scan
ok "first run: nothing is NEW"                    '! grep -q "NEW example" <<<"$out" && grep -q "example/app 1.0 -> 1.1" <<<"$out"'
scan
ok "the same finding again: not NEW"              '! grep -q "NEW example" <<<"$out"'
export TAGS="1.0 1.1 1.2"
scan --no-notify
ok "--no-notify shows it as NEW"                  'grep -q "NEW example/app 1.0 -> 1.2" <<<"$out"'
ok "--no-notify does not use up the marker"       'grep -qx "ver|example/app|1.1" $S'
NOTIFY=webhook CURL_RC=22 scan
ok "failed delivery: exit 1"                      '[ $rc = 1 ] && grep -q "webhook delivery failed" <<<"$out"'
ok "failed delivery: marker kept"                 'grep -qx "ver|example/app|1.1" $S'
scan
ok "a still newer version is NEW"                 'grep -q "NEW example/app 1.0 -> 1.2" <<<"$out" && grep -qx "ver|example/app|1.2" $S'
TAGS=down scan
ok "registry down: not in the Up to date list"    '! sed -n "/== Up to date/,/^== /p" <<<"$out" | grep -q "example/app"'
ok "registry down: subject says so"               'grep -q "1 image(s) could not be checked" <<<"$out" && ! grep -q "everything up to date" <<<"$out"'
ok "registry down: the known version stays known" 'grep -qx "ver|example/app|1.2" $S'
TAGS="1.0" scan
ok "clean report"                                 'grep -q "everything up to date" <<<"$out" && [ -f $S ] && [ ! -s $S ]'
DIGEST=other TAGS="1.0" scan
ok "after a clean report a finding is NEW"        'grep -q "NEW example/app:1.0  has a newer build" <<<"$out"'
export TAGS="1.0 1.1"
REF="example/app:1.0@sha256:0123" scan
ok "pinned by digest: tag is read"                'grep -q "example/app 1.0 -> 1.1" <<<"$out" && grep -q "digest example/app:1.0$" "$T/calls"'
REF="example/app@sha256:0123" scan
ok "digest without a tag: no guess"               'grep -q "version check not possible" <<<"$out" && ! grep -q "tag ls\|image digest" "$T/calls"'
ok "digest without a tag: not in the Up to date list" '! sed -n "/== Up to date/,/^== /p" <<<"$out" | grep -q "example/app"'
REF="192.0.2.5:5000/team/app" scan
ok "a registry port is not a tag"                 'grep -q "digest 192.0.2.5:5000/team/app$" "$T/calls"'
for t in 24:00 29:59 7:15 07:60; do
  out=$(SCHEDULE=$t timeout 5 bash "$D/scanner/entrypoint.sh" 2>&1); rc=$?
  ok "SCHEDULE $t is refused"                     '[ $rc = 1 ] && grep -q "must be HH:MM" <<<"$out"'
done
# 0.2.8: a scan printed by hand never replaces the files of the report that was sent today
T8=$(date +%F); for x in "" -security -review; do echo "sent$x" > "/data/reports/$T8$x.txt"; done
env PATH="$T/bin:$PATH" FAKE_DIR="$T" NOTIFY=stdout bash "$D/scanner/scan.sh" --no-notify >/dev/null 2>&1
ok "--no-notify: today's sent files stay" '[ "$(cat /data/reports/$T8.txt /data/reports/$T8-security.txt /data/reports/$T8-review.txt | tr "\n" " ")" = "sent sent-security sent-review " ]'
ok "--no-notify: has its own files"       '[ -s "/data/reports/$T8-preview.txt" ]'
echo "report-state: $pass passed, $fail failed"
[ "$fail" = 0 ]
