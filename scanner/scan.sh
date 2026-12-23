#!/bin/bash
# Stackbrief scan: one report about every running container on this Docker host.
#   1. NEWER VERSION : a higher version tag exists (same tag style; same major = act, higher major = note)
#   2. NEWER BUILD   : the tag you run was rebuilt upstream (usually OS/security patches)
#   3. SECURITY      : HIGH/CRITICAL vulnerabilities that already have a fixed version (Trivy)
# Then the report goes to the AI gateway (job "update-review"), which sorts it into
# AI / Admin / Waiting. The notification leads with that review and has the full report below.
# Never updates, restarts or changes your containers.
#
# Called by:  entrypoint.sh (once a day), or by hand with `docker compose run --rm scanner scan`
# Reads:      the Docker socket (container list, image details), /config/ignore-versions.txt, STATUS_SOURCES files,
#             settings from the environment (.env.example lists them)
# Writes:     /data/reports/<date>*.txt, /data/state/ (lock, prev-keys.txt), a temp folder that is removed at exit
# Talks to:   image registries (through a regctl container), the AI gateway, and the notifiers in NOTIFY
# Untrusted:  image names and labels, registry tags, Trivy results, status files, the AI's answer. All of it is
#             handled as text and never run.
#   scan.sh [--no-notify]     (--no-notify prints the message instead of sending it)
set -u
# --- Settings, work folder and lock ---
D=/data
CFG=/config
HOST_LABEL=${STACKBRIEF_HOST:-this Docker host}
# pinned by digest: Trivy gets the Docker socket (= root on the host), so a re-pushed tag must not change what runs
REGCTL_IMG=${REGCTL_IMAGE:-regclient/regctl:v0.11.7@sha256:45b57933c2b67bb1e280b4baaa220ef1ab212c81268ab19589fa1e83719c7c82}
TRIVY_IMG=${TRIVY_IMAGE:-aquasec/trivy:0.76.2@sha256:8f6bb947dbc528902e11f2f5be52f7b519f6a39d5d148f41166f2040499768fb}
TRIVY_CACHE=${TRIVY_CACHE_VOLUME:-stackbrief-trivy-cache}
SEVERITY=${SEVERITY:-HIGH,CRITICAL}
KEEP_DAYS=${REPORT_KEEP_DAYS:-60}
GATEWAY_URL=${GATEWAY_URL:-http://claude:8765}
TODAY=$(date +%F)
mkdir -p "$D/reports" "$D/state"
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
# Only one scan at a time: two would mix up the saved state. The second one leaves quietly (exit 0).
exec 9>"$D/state/lock"; flock -n 9 || { echo "a scan is already running"; exit 0; }
# prev-keys.txt = one line per finding of the last delivered report. What is not in it is marked NEW. When the file is
# missing this is the first run and nothing is marked NEW (everything would be). An empty file means the last report was
# clean, so everything found now is new. Proven: tests/report-state.sh.
IGNORE=$CFG/ignore-versions.txt; [ -f "$IGNORE" ] || IGNORE=/dev/null
STATE=$D/state/prev-keys.txt; PREV=$STATE; FIRST_RUN=0; [ -f "$PREV" ] || { PREV=/dev/null; FIRST_RUN=1; }

# One of our tool containers, with a time limit: a registry or a scan that hangs would keep the lock, and every later scan
# would leave with "already running". Ending the docker command does not always end its container, so that is removed too.
# $1 = seconds, the rest = arguments for docker run. Proven: tests/trivy-failure.sh "a hanging scan ends".
tool() {
  local limit=$1 name="stackbrief-tool-$$-$RANDOM" rc start=$SECONDS; shift
  timeout -k 15 "$limit" docker run --rm --name "$name" "$@"; rc=$?
  # by the clock, not by the exit code: a container that ran out of memory ends with 137 too
  TOOL_STOPPED=""
  if [ "$rc" != 0 ] && [ $((SECONDS - start)) -ge "$limit" ]; then
    docker rm -f "$name" >/dev/null 2>&1; TOOL_STOPPED="stopped after $limit seconds; "
  fi
  return $rc
}
REGCTL_LIMIT=${REGCTL_TIMEOUT:-120}; TRIVY_LIMIT=${TRIVY_TIMEOUT:-1800}

# Ask a registry about an image without pulling it. Errors are hidden here; callers check for an empty answer.
regctl() { tool "$REGCTL_LIMIT" "$REGCTL_IMG" "$@" 2>/dev/null; }

# ---- inventory: configured image ref | image id | container name (stackbrief's own containers included)
# If Docker cannot be listed, nothing was checked: say so, keep the saved state, and send no heartbeat. Without this,
# an empty list would read as "everything up to date". Proven: tests/docker-unreachable.sh (modes "down" and "empty").
SCAN_FAILED=0
if ! docker ps -q > "$WORK/ids" 2> "$WORK/docker.err"; then
  SCAN_FAILED="docker ps failed: $(tr -d '\000-\011\013-\037' < "$WORK/docker.err" | head -c 300)"
elif [ ! -s "$WORK/ids" ]; then
  SCAN_FAILED="Docker reported no running containers (the scanner itself should be one)"
fi
# Which images they run. A container that ended since is no problem; one that still runs but can't be inspected means
# Docker went away in between, and a short list would again read as "everything up to date". Modes "gone" and "partly".
if [ "$SCAN_FAILED" = 0 ]; then
  : > "$WORK/inv.raw"
  while read -r c; do
    docker inspect -f '{{.Config.Image}}|{{.Image}}|{{.Name}}' "$c" >> "$WORK/inv.raw" 2>/dev/null && continue
    if ! docker ps -q > "$WORK/ids.now" 2>/dev/null || grep -qxF "$c" "$WORK/ids.now"; then
      SCAN_FAILED="Docker stopped answering while the containers were read"; break
    fi
  done < "$WORK/ids"
  [ "$SCAN_FAILED" != 0 ] || [ -s "$WORK/inv.raw" ] || SCAN_FAILED="none of the containers could be read"
fi
if [ "$SCAN_FAILED" != 0 ]; then
  SUBJ="[Stackbrief] $HOST_LABEL $TODAY: scan FAILED - Docker not reachable"
  { echo "Stackbrief could not list the containers on $HOST_LABEL, so NOTHING was checked."
    echo "$SCAN_FAILED"
    echo "The saved state was kept: the next good scan compares against the last good one."; } > "$WORK/msg"
else   # the whole scan; ends before "# ---- deliver"
# Docker names start with a slash ("/app"): drop it. The sort groups containers of the same image.
sed 's#|/#|#' "$WORK/inv.raw" | sort > "$WORK/inv"
cut -d'|' -f1 "$WORK/inv" | sort -u > "$WORK/refs"
# One work file per report section. "keys" collects this scan's findings and becomes the next prev-keys.txt.
for f in newver newbuild sec secfull ok notes keys scanfail unchecked; do : > "$WORK/$f"; done

# An image reference as written in compose files: registry[:port]/path[:tag], no digest, nothing a shell or sed reads.
# Used only for the upstream label, which any image author can write.
# Proven: tests/upstream-label.sh (command text, spaces, newlines and pipes are refused; real references pass).
valid_image_ref() {
  [[ "$1" =~ ^[a-z0-9]([a-z0-9._/-]*[a-z0-9])?(:[0-9]+)?(/[a-z0-9._-]+)*(:[A-Za-z0-9_][A-Za-z0-9_.-]{0,127})?$ ]]
}
# "  NEW " in front of a finding that was not in the last report, two spaces otherwise. $1 = its key.
mark() { if [ "$FIRST_RUN" = 1 ] || grep -qxF "$1" "$PREV"; then printf '  '; else printf '  NEW '; fi; }
norm_suffix() { sed -E 's/(-r[0-9]+)?-ls[0-9]+$/-ls#/' <<<"$1"; }   # linuxserver.io build counters

# The registry did not answer for this image: it is not "up to date", and what was known about it stays known.
# $1 = image, $2 = start of its keys. Proven: tests/report-state.sh "registry down".
unchecked() { echo "$1" >> "$WORK/unchecked"; awk -v p="$2" 'index($0,p)==1' "$PREV" >> "$WORK/keys"; }

# --- One round per image reference: versions, rebuilds, security ---
while read -r ref; do
  names=$(grep -F "$ref|" "$WORK/inv" | grep "^$ref|" | cut -d'|' -f3 | sort -u | paste -sd, -)
  # One reference can run as several image ids (an old container next to a recreated one); each id gets its own scan.
  ids=$(grep -F "$ref|" "$WORK/inv" | grep "^$ref|" | cut -d'|' -f2 | sort -u)
  first_id=$(head -1 <<<"$ids")
  # patch layer: label stackbrief.upstream (or homelab.upstream) = the official image it was built on
  up=$(docker image inspect -f '{{with index .Config.Labels "stackbrief.upstream"}}{{.}}{{else}}{{with index .Config.Labels "homelab.upstream"}}{{.}}{{end}}{{end}}' "$first_id" 2>/dev/null)
  # the label is written by the image's author: accept only a plain image reference (it reaches regctl/docker/awk)
  if [ -n "$up" ] && ! valid_image_ref "$up"; then
    echo "  $ref ($names): ignored an invalid upstream label (not an image reference)" >> "$WORK/notes"
    up=""
  fi
  # name:tag@sha256:... = pinned by digest: the checks use name:tag. A ":" before a "/" is a registry port, not a tag.
  vref=${up:-$ref}; pinned=0; [[ "$vref" == *@* ]] && { pinned=1; vref=${vref%%@*}; }
  repo=${vref%:*}; tag=${vref##*:}; [[ "$repo" = "$vref" || "$tag" == */* ]] && { repo=$vref; tag=""; }
  # Pinned without a tag: nobody can say which version it is, so "latest" would be a guess.
  no_tag=0; [ "$pinned" = 1 ] && [ -z "$tag" ] && no_tag=1; tag=${tag:-latest}
  pnote=""; [ -n "$up" ] && pnote=" [patch layer: change BASE + image tag together, then rebuild]"
  [ -n "$up" ] && echo "  $ref ($names): patch layer on $up; version/rebuild checks use the official image" >> "$WORK/notes"
  # No registry digest and no upstream label = built on this host: there is nothing to compare it with.
  local_build=0
  [ -z "$up" ] && [ "$(docker image inspect -f '{{len .RepoDigests}}' "$first_id" 2>/dev/null)" = "0" ] && local_build=1
  flagged=0

  if [ "$local_build" = 1 ]; then
    echo "  $ref ($names): built locally; version check skipped, security scan below" >> "$WORK/notes"
  elif [ "$no_tag" = 1 ]; then
    echo "  $ref ($names): pinned by digest without a tag; version check not possible, security scan below" >> "$WORK/notes"
    flagged=1   # not "up to date": nobody knows
  else
    # -- 1. newer version tag
    if ! grep -qxF "$repo" "$IGNORE" && [[ "$tag" =~ ^(v?)([0-9]+(\.[0-9]+)*)(.*)$ ]]; then
      # Compare only tags of the same style: same "v" prefix, same number of parts, same ending (1.27-alpine never
      # suggests 1.28 or 1.28.1-alpine). The major version decides between "update" and "planned migration".
      pre=${BASH_REMATCH[1]}; nums=${BASH_REMATCH[2]}; suf=$(norm_suffix "${BASH_REMATCH[4]}")
      ncomp=$(awk -F. '{print NF}' <<<"$nums")
      # One retry after 20 s: registries refuse bursts of requests (rate limits).
      regctl tag ls "$repo" > "$WORK/tags" || { sleep 20; regctl tag ls "$repo" > "$WORK/tags"; } \
        || { echo "  $ref: could not list tags (registry refused twice; checked again next run)" >> "$WORK/notes"
             unchecked "$ref" "ver|$repo|"; flagged=1; }
      cur_major=$(cut -d. -f1 <<<"$nums")
      while read -r t; do
        [[ "$t" =~ ^(v?)([0-9]+(\.[0-9]+)*)(.*)$ ]] || continue
        [ "${BASH_REMATCH[1]}" = "$pre" ] || continue
        [ "$(norm_suffix "${BASH_REMATCH[4]}")" = "$suf" ] || continue
        [ "$(awk -F. '{print NF}' <<<"${BASH_REMATCH[2]}")" = "$ncomp" ] || continue
        echo "$(cut -d. -f1 <<<"${BASH_REMATCH[2]}") $t"
      done < "$WORK/tags" > "$WORK/cands"
      # best = newest within the running major version, top = newest of all. The current tag is added to both lists, so an
      # empty list never suggests a downgrade.
      best=$({ awk -v m="$cur_major" '$1==m{print $2}' "$WORK/cands"; echo "$tag"; } | sort -V | tail -1)
      top=$({ awk '{print $2}' "$WORK/cands"; echo "$tag"; } | sort -V | tail -1)
      major_note=""; [ "$top" != "$best" ] && major_note=" (new major $top also out - planned migration, not urgent)"
      if [ "$best" != "$tag" ]; then
        echo "$(mark "ver|$repo|$best")$repo $tag -> $best$major_note  ($names)$pnote" >> "$WORK/newver"
        echo "ver|$repo|$best" >> "$WORK/keys"; flagged=1
      elif [ -n "$major_note" ]; then
        echo "  $ref:$major_note" >> "$WORK/notes"
      fi
    fi
    # -- 2. newer build of the same tag (registry digest vs what runs / what the patch layer was built on)
    remote=$(regctl image digest "$vref")
    if [ -n "$remote" ]; then
      # Plain image: compare the ids that run. Patch layer: compare the local copy of the official image it was built on,
      # because the patched image itself has no digest in that registry. No local copy = shown as needing a rebuild.
      cmpids=$ids; action="pull + recreate"
      if [ -n "$up" ]; then
        cmpids=$(docker image inspect -f '{{.Id}}' "$up" 2>/dev/null || echo missing-base)
        action="rebuild patch layer (docker pull $up, then docker compose build --pull <service> and up -d --no-deps)"
      fi
      for id in $cmpids; do
        if ! docker image inspect "$id" -f '{{range .RepoDigests}}{{println .}}{{end}}' 2>/dev/null | grep -q "@$remote$"; then
          echo "$(mark "build|$ref|$remote")$ref  has a newer build upstream (same version, usually OS/security patches) -> $action  ($names)" >> "$WORK/newbuild"
          echo "build|$ref|$remote" >> "$WORK/keys"; flagged=1; break
        fi
      done
    else
      echo "  $ref: could not read registry digest" >> "$WORK/notes"
      unchecked "$ref" "build|$ref|"; flagged=1
    fi
  fi

  # -- 3. security scan of exactly what runs (each distinct image id)
  for id in $ids; do
    idnames=$(grep -F "$ref|$id|" "$WORK/inv" | cut -d'|' -f3 | sort -u | paste -sd, -)
    # Trivy reads the image through the Docker socket (root on the host, so its image is pinned by digest above).
    # --ignore-unfixed: only list what an update can solve. The named volume keeps its database between days.
    tool "$TRIVY_LIMIT" -v /var/run/docker.sock:/var/run/docker.sock -v "$TRIVY_CACHE":/root/.cache \
      "$TRIVY_IMG" image --quiet --scanners vuln --severity "$SEVERITY" --ignore-unfixed \
      --format json "$id" > "$WORK/t.json" 2>"$WORK/t.err"
    if ! jq -e . "$WORK/t.json" >/dev/null 2>&1; then
      # a failed scan is not "up to date": listed as failed, and its known CVEs stay known (no false NEW next time)
      # Proven: tests/trivy-failure.sh
      echo "  $ref: security scan failed ($TOOL_STOPPED$(head -c 150 "$WORK/t.err" | tr '\n' ' '))" >> "$WORK/notes"
      echo "$ref" >> "$WORK/scanfail"; grep -F "cve|$repo|" "$PREV" >> "$WORK/keys"; flagged=1; continue
    fi
    # One line per CVE and package, critical first: severity|id|package|installed|fixed in.
    jq -r '[.Results[]?.Vulnerabilities[]?] | unique_by(.VulnerabilityID+.PkgName)
           | sort_by(if .Severity=="CRITICAL" then 0 else 1 end) | .[]
           | "\(.Severity)|\(.VulnerabilityID)|\(.PkgName)|\(.InstalledVersion)|\(.FixedVersion)"' "$WORK/t.json" > "$WORK/v"
    if [ -s "$WORK/v" ]; then
      crit=$(grep -c '^CRITICAL' "$WORK/v"); high=$(grep -c '^HIGH' "$WORK/v")
      # other severities only exist when SEVERITY asks for them
      others=$(cut -d'|' -f1 "$WORK/v" | grep -vxE 'CRITICAL|HIGH' | sort | uniq -c | awk '{printf ", %d %s", $1, tolower($2)}')
      # CVE keys use the repository without the tag, so a version bump doesn't re-mark old findings as NEW
      cut -d'|' -f2 "$WORK/v" | sort -u | awk -v p="cve|$repo|" '{print p $0}' > "$WORK/vk"   # data, never a sed program
      newc=$(grep -cvxFf "$PREV" "$WORK/vk"); [ "$FIRST_RUN" = 1 ] && newc=0
      # Several ids for one reference: add a short id, so the lines can be told apart.
      build=""; [ "$(wc -w <<<"$ids")" -gt 1 ] && build=" [build ${id#sha256:}"; build="${build:0:20}${build:+]}"
      newtxt=""; [ "$newc" -gt 0 ] && newtxt=", $newc new"
      { echo "$ref$build ($idnames): $crit critical, $high high$others$newtxt"
        grep '^CRITICAL' "$WORK/v" | cut -d'|' -f2,3 | sort -u -t'|' -k1,1 | head -3 | while IFS='|' read -r cve pkg; do
          echo "      critical: $cve in $pkg"
        done
        [ "$crit" -gt 3 ] && echo "      ... $((crit-3)) more critical"
        # package names let the AI tell OS packages (patch layer can fix) from app libraries (it can't)
        jq -r '[.Results[]? | select(.Vulnerabilities) | "\(.Class)" as $c | .Vulnerabilities[] | "\($c):\(.PkgName)"] | unique
               | group_by(split(":")[0]) | map("\(.[0]|split(":")[0]) \(map(split(":")[1])|.[0:8]|join(","))\(if length>8 then ",..." else "" end)") | join("; ")' \
          "$WORK/t.json" | sed 's/^/      packages: /'
      } >> "$WORK/sec"
      awk -v p="$ref ($idnames)|" '{print p $0}' "$WORK/v" >> "$WORK/secfull"
      cat "$WORK/vk" >> "$WORK/keys"; flagged=1
    fi
  done
  [ "$flagged" = 0 ] && echo "  $ref" >> "$WORK/ok"
done < "$WORK/refs"

# ---- assemble the report
# The counts and the subject line. A failed security scan is always named in it (tests/trivy-failure.sh).
nv=$(wc -l < "$WORK/newver"); nb=$(wc -l < "$WORK/newbuild"); ns=$(grep -c '^[^ ]' "$WORK/sec")
nnew=$(sort -u "$WORK/keys" | grep -cvxFf "$PREV"); [ "$FIRST_RUN" = 1 ] && nnew=0
SUBJ="[Stackbrief] $HOST_LABEL $TODAY: $nv new version(s), $nb rebuild(s), $ns image(s) with fixable security issues"
[ "$nnew" -gt 0 ] && SUBJ="$SUBJ - $nnew new since last run"
nf=$(sort -u "$WORK/scanfail" | grep -c .)
[ "$nf" -gt 0 ] && SUBJ="$SUBJ - $nf security scan(s) FAILED"
nu=$(sort -u "$WORK/unchecked" | grep -c .)
[ "$nu" -gt 0 ] && SUBJ="$SUBJ - $nu image(s) could not be checked for updates"
[ "$((nv+nb+ns+nf+nu))" = 0 ] && SUBJ="[Stackbrief] $HOST_LABEL $TODAY: everything up to date"
{
  echo "Stackbrief update report for $HOST_LABEL. Nothing was changed."
  echo "NEW = not in the previous report."
  echo
  echo "== 1. NEWER VERSIONS AVAILABLE ($nv)"; [ "$nv" = 0 ] && echo "  none" || cat "$WORK/newver"
  echo
  echo "== 2. NEWER BUILD OF THE SAME VERSION ($nb)"; [ "$nb" = 0 ] && echo "  none" || cat "$WORK/newbuild"
  echo
  echo "== 3. SECURITY: $SEVERITY WITH A FIX AVAILABLE ($ns images)"
  echo "   (a fix usually arrives through item 1 or 2; if neither lists the app, its maintainers haven't shipped one yet)"
  [ "$ns" = 0 ] && echo "  none" || sed 's/^\([^ ]\)/  \1/' "$WORK/sec"
  echo
  echo "== Up to date, no fixable findings"; [ -s "$WORK/ok" ] && cat "$WORK/ok" || echo "  none"
  if [ -s "$WORK/notes" ]; then echo; echo "== Notes"; cat "$WORK/notes"; fi
  echo
  echo "-- Stackbrief scan, $(date '+%F %T %Z'). Full findings: reports/$TODAY-security.txt"
} > "$WORK/body"
# The day's files: the report, and every single finding for looking things up. A second scan the same day replaces them.
# One printed by hand (--no-notify) gets files of its own, so what was sent today stays. Proven: tests/report-state.sh.
DAY=$TODAY; [ "${1:-}" = "--no-notify" ] && DAY=$TODAY-preview
cp "$WORK/body" "$D/reports/$DAY.txt"
{ echo "image|severity|id|package|installed|fixed in"; cat "$WORK/secfull"; } > "$D/reports/$DAY-security.txt"

# ---- optional status sources: summary files other apps write (schema "<app>-status/1", e.g. UnraidGuard).
# Off when STATUS_SOURCES is empty. Shown above the brief, outside the AI-reviewed report. A missing, unknown or
# old file gives exactly one line. Values come from another app: control characters are stripped, at most 15 lines of
# 200 characters are shown. Proven: tests/status-sources.sh (the caps on lines and length: untested).
status_block() {
  local f max now age src
  max=$(( ${STATUS_MAX_AGE_MIN:-30} * 60 )); now=$(date +%s)
  for f in $(tr ',' ' ' <<<"${STATUS_SOURCES:-}"); do
    src=$(basename "$f")
    if ! jq -e 'type=="object" and (.kind|type=="string") and (.kind|test("^[a-z0-9-]+-status/1$"))' "$f" >/dev/null 2>&1; then
      echo "- $src: status source unavailable or in an unknown format"; continue
    fi
    src=$(jq -r '.source // "status"' "$f" | tr -cd '[:alnum:] ._-' | head -c 40)
    age=$(jq -r --argjson now "$now" '($now - (.generated_at | sub("\\.[0-9]+"; "") | fromdateiso8601)) | floor' "$f" 2>/dev/null || echo 999999)
    if [ "${age:-999999}" -gt "$max" ]; then
      echo "- $src: status is stale (last update $(jq -r '.generated_at // "unknown"' "$f" | tr -cd '[:alnum:]:.TZ-'))"; continue
    fi
    jq -r '"- \(.source // "status"): \((.state // "unknown") | ascii_upcase) - \(.headline // "")", ((.lines // [])[:15][] | "    \(.)")' "$f" \
      | sed 's/[[:cntrl:]]//g' | cut -c1-200
  done
}
STATUS=$(status_block)

# Secrets go to curl as a config on stdin (-K -), never as arguments: arguments are visible to every user
# of the host in ps and /proc/<pid>/cmdline while the transfer runs.
# Proven by tests/delivery-secrets.sh for the webhook, heartbeat and ntfy values; (untested) for GATEWAY_KEY and SMTP_PASS.
# cfgq escapes backslash and double quote for curl's config syntax (same test, "quote and backslash escaped").
cfgq() { printf '%s' "$1" | sed 's/[\\"]/\\&/g'; }
# A URL that may carry a token (webhook, heartbeat) as a curl config line: url = "...". Control characters are
# refused: a newline would let the value add its own curl options to the config. $1 = URL, $2 = setting name for the
# message. Returns 1 when refused. Proven: tests/delivery-secrets.sh ("newline in WEBHOOK_URL", "control char in ...").
cfg_url() {
  if [[ "$1" == *[[:cntrl:]]* ]]; then echo "$2 contains a control character; not used" >&2; return 1; fi
  printf 'url = "%s"\n' "$(cfgq "$1")"
}

# ---- AI review (gateway job update-review). Any failure -> plain report with a one-line reason.
# Only the report text is sent. The answer is used from its "==== AI ====" line on, so chatter before it is dropped;
# an answer without that line counts as a failure.
review_note=""
if [ -n "${GATEWAY_KEY:-}" ]; then
  jq -n --rawfile input "$WORK/body" '{job:"update-review", input:$input}' > "$WORK/req.json"
  if printf 'header = "Authorization: Bearer %s"\n' "$(cfgq "$GATEWAY_KEY")" \
     | curl -sS -m "${GATEWAY_TIMEOUT:-900}" -K - -H 'Content-Type: application/json' \
       --data-binary @"$WORK/req.json" "$GATEWAY_URL/ask" > "$WORK/rev.json" 2>"$WORK/reverr" \
     && jq -e '.ok == true' "$WORK/rev.json" >/dev/null 2>&1; then
    jq -r '.text' "$WORK/rev.json" | sed -n '/^==== AI ====/,$p' > "$WORK/review"
    [ -s "$WORK/review" ] || review_note="AI review came back in an unexpected format (see the gateway's history)."
  else
    review_note="AI review unavailable: $( (jq -r '.error // empty' "$WORK/rev.json" 2>/dev/null; cat "$WORK/reverr") | tr '\n' ' ' | head -c 200)"
  fi
else
  review_note="AI review skipped: GATEWAY_KEY is not set."
fi
# an earlier scan of today may have left its AI review: it does not belong to this report
rm -f "$D/reports/$DAY-review.txt"
# The message: the AI's brief first when there is one, always with the full report below it.
if [ -s "$WORK/review" ]; then
  cp "$WORK/review" "$D/reports/$DAY-review.txt"
  { echo "Stackbrief for $HOST_LABEL - AI-reviewed. Nothing was changed."
    echo "To start: paste everything from '==== AI ====' down to (not including) '==== Admin ====' into your AI coding agent."
    [ -n "$STATUS" ] && { echo; echo "==== Status ===="; echo "$STATUS"; }
    echo; cat "$WORK/review"
    echo; echo; echo "==================== Full report ===================="; echo
    cat "$WORK/body"; } > "$WORK/msg"
else
  { echo "($review_note)"; [ -n "$STATUS" ] && { echo; echo "==== Status ===="; echo "$STATUS"; }; echo; cat "$WORK/body"; } > "$WORK/msg"
fi
# Delete old reports. This scan's findings are saved further down, once the report has been delivered.
find "$D/reports" -name '*.txt' -mtime +"$KEEP_DAYS" -delete
fi   # end of the scan (SCAN_FAILED = 0)

# ---- deliver (NOTIFY = comma list of smtp, ntfy, webhook, stdout)
[ "${1:-}" = "--no-notify" ] && { cat "$WORK/msg"; [ "$SCAN_FAILED" = 0 ]; exit; }
rc=0; [ "$SCAN_FAILED" = 0 ] || rc=1   # a failed scan is delivered, but never confirmed by the heartbeat
for n in $(tr ',' ' ' <<<"${NOTIFY:-stdout}"); do
  case $n in
    # SMTP_URL is smtps:// or smtp://; --ssl-reqd refuses to log in or send without TLS (untested).
    smtp)
      { printf 'From: Stackbrief <%s>\r\nTo: %s\r\nSubject: %s\r\nDate: %s\r\nMessage-ID: <%s.%s@stackbrief>\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n' \
          "$MAIL_FROM" "$MAIL_TO" "$SUBJ" "$(date -R)" "$(date +%s)" "$RANDOM"
        sed 's/$/\r/' "$WORK/msg"; } > "$WORK/mail"
      printf 'user = "%s:%s"\n' "$(cfgq "$SMTP_USER")" "$(cfgq "$SMTP_PASS")" \
        | curl -sS -m 300 --ssl-reqd -K - --url "$SMTP_URL" --mail-from "$MAIL_FROM" \
        --mail-rcpt "$MAIL_TO" --upload-file "$WORK/mail" || { echo "smtp delivery failed"; rc=1; } ;;
    ntfy)
      # the topic URL is the credential of a public ntfy topic: on stdin as config like the token, never an argument
      { cfg=$(cfg_url "${NTFY_URL:-}" NTFY_URL) \
        && { printf '%s\n' "$cfg"; [ -n "${NTFY_TOKEN:-}" ] && printf 'header = "Authorization: Bearer %s"\n' "$(cfgq "$NTFY_TOKEN")"; true; } \
        | curl -fsS -m 120 -o /dev/null -K - -H "Title: $SUBJ" \
        -H "Filename: stackbrief-$TODAY.txt" -T "$WORK/msg"; } || { echo "ntfy delivery failed"; rc=1; } ;;
    webhook)
      # the URL (often holding a token) goes on stdin as config, so the JSON body comes from a file
      jq -n --arg subject "$SUBJ" --rawfile text "$WORK/msg" '{subject:$subject, text:$text}' > "$WORK/hook.json"
      { cfg=$(cfg_url "${WEBHOOK_URL:-}" WEBHOOK_URL) && printf '%s\n' "$cfg" \
        | curl -fsS -m 120 -o /dev/null -K - -H 'Content-Type: application/json' --data-binary @"$WORK/hook.json"; } \
        || { echo "webhook delivery failed"; rc=1; } ;;
    stdout) echo "$SUBJ"; cat "$WORK/msg" ;;
    *) echo "unknown NOTIFY target '$n'"; rc=1 ;;
  esac
done
# Everything arrived: from now on these findings are known. A report nobody got, or one printed by hand (--no-notify), does
# not use up the NEW markers. Written beside it and renamed, so a stop never leaves half a list.
# Proven: tests/report-state.sh "failed delivery", "--no-notify".
if [ "$rc" = 0 ]; then
  { sort -u "$WORK/keys" > "$STATE.tmp" && mv "$STATE.tmp" "$STATE"; } || { echo "could not save the state in $STATE"; rc=1; }
fi
# ---- heartbeat (only when rc is still 0: the scan ran and no notifier reported a failure); its URL goes to curl on
# stdin like the other secrets. curl -f above: an HTTP error answer (a wrong topic, a refused token) is a failed delivery.
if [ "$rc" = 0 ] && [ -n "${HEARTBEAT_URL:-}" ]; then
  if cfg=$(cfg_url "$HEARTBEAT_URL" HEARTBEAT_URL); then printf '%s\n' "$cfg" | curl -fsS -m 10 -o /dev/null -K -
  else rc=1; fi
fi
exit $rc
