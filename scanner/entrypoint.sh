#!/bin/bash
# Stackbrief scanner: runs scan.sh once a day at $SCHEDULE (HH:MM, container TZ). This is the container's main process.
# Settings: SCHEDULE, RUN_ON_START, TZ (.env). It reads and writes nothing itself; scan.sh does the work.
#   docker compose run --rm scanner scan [--no-notify]   -> one scan right now
set -u
if [ "${1:-}" = "scan" ]; then shift; exec /app/scan.sh "$@"; fi
# A wrong SCHEDULE stops the container with a clear message instead of never scanning. The pattern checks the form only.
SCHEDULE=${SCHEDULE:-07:15}
[[ "$SCHEDULE" =~ ^[0-2][0-9]:[0-5][0-9]$ ]] || { echo "SCHEDULE must be HH:MM, got '$SCHEDULE'"; exit 1; }
[ "${RUN_ON_START:-false}" = "true" ] && { /app/scan.sh || echo "scan failed (exit $?)"; }
# The daily loop. The next run is worked out again each time, so a clock change (summer time) cannot shift it. A failed
# scan is only logged; the loop goes on and tries again the next day.
while :; do
  now=$(date +%s); next=$(date -d "today $SCHEDULE" +%s)
  [ "$next" -le "$now" ] && next=$(date -d "tomorrow $SCHEDULE" +%s)
  echo "$(date '+%F %T') next scan at $(date -d "@$next" '+%F %T %Z')"
  sleep $((next - now))
  /app/scan.sh || echo "$(date '+%F %T') scan failed (exit $?)"
done
