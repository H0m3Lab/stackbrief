#!/bin/bash
# The upstream label (stackbrief.upstream / homelab.upstream) is written by an image's author. It must never reach a
# shell or a sed program: 2026-12-08 a label like 'x:1;cmd;#e;#:y' ran a command as root through `sed s#..#e`.
#   docker run --rm -v "$PWD:/m:ro" alpine:3.24 sh -c "apk add -q bash && bash /m/tests/upstream-label.sh"
set -u
D=$(cd "$(dirname "$0")/.." && pwd)
eval "$(sed -n '/^valid_image_ref() {/,/^}/p' "$D/scanner/scan.sh")"
pass=0; fail=0
good() { if valid_image_ref "$1"; then pass=$((pass+1)); else echo "FAIL (refused a real reference): $1"; fail=$((fail+1)); fi; }
bad()  { if valid_image_ref "$1"; then echo "FAIL (accepted): $1"; fail=$((fail+1)); else pass=$((pass+1)); fi; }
good 'nginx:1.27'; good 'jc21/nginx-proxy-manager:2.17.1'; good 'ghcr.io/immich-app/immich-server:v2.3.1'
good 'lscr.io/linuxserver/sonarr:4.0.15'; good 'registry.example.com:5000/team/app:latest'; good 'postgres'
bad 'evil/img:1;echo PWNED >/tmp/proof;#e;#:latest'; bad 'a#e'; bad 'a$(id)'; bad 'a`id`'; bad 'a b'; bad 'a|b'
bad 'a:1
b'; bad ''; bad 'UPPER/case:1'; bad 'a:tag;x'
# no sed program in scan.sh is built from a variable (use awk -v for data)
if grep -nE 'sed [^|]*"s(#|/|\|)[^"]*\$' "$D/scanner/scan.sh"; then echo "FAIL: sed program built from a variable"; fail=$((fail+1)); else pass=$((pass+1)); fi
echo "passed $pass, failed $fail"; [ $fail = 0 ]
