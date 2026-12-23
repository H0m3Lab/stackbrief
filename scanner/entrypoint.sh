#!/bin/bash
# Stackbrief scanner: runs scan.sh once a day at $SCHEDULE (HH:MM, container TZ). This is the container's main process.
# Settings: SCHEDULE, RUN_ON_START, TZ (.env). It reads and writes nothing itself; scan.sh does the work.
#   docker compose run --rm scanner scan [--no-notify]   -> one scan right now
set -u
if [ "${1:-}" = "scan" ]; then shift; exec /app/scan.sh "$@"; fi
# A wrong SCHEDULE stops the container with a clear message instead of never scanning. 24:00 and later is refused.
SCHEDULE=${SCHEDULE:-07:15}
[[ "$SCHEDULE" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || { echo "SCHEDULE must be HH:MM, got '$SCHEDULE'"; exit 1; }
# When to run on that day, in seconds. The night the clocks go forward has no 02:30: date refuses it, so the first hour after
# that does. Without this the loop below never slept. Proven: tests/schedule.sh
run_at() {
  local h m; h=${SCHEDULE%%:*}; m=${SCHEDULE#*:}
  date -d "$1 $SCHEDULE" +%s 2>/dev/null || date -d "$1 $(printf '%02d' $(( (10#$h + 1) % 24 ))):$m" +%s
}
# `docker stop` ends it at once, also during a scan: both run in the background, so bash can act on the signal. Nothing
# is lost: the scan saves its state in one step, at the end.
trap 'exit 0' TERM INT
scan() { /app/scan.sh & wait $! || echo "$(date '+%F %T') scan failed (exit $?)"; }
[ "${RUN_ON_START:-false}" = "true" ] && scan
# The daily loop. The next run is worked out again each time, so a clock change (summer time) cannot shift it. A failed
# scan is only logged; the loop goes on and tries again the next day.
while :; do
  now=$(date +%s); next=$(run_at today)
  [ "$next" -le "$now" ] && next=$(run_at tomorrow)
  [ -n "$next" ] || { echo "cannot work out the next run, trying again in an hour"; sleep 3600 & wait $!; continue; }
  echo "$(date '+%F %T') next scan at $(date -d "@$next" '+%F %T %Z')"
  sleep $((next - now)) & wait $!
  scan
done
