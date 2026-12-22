# Patch layer: the official image, unchanged, plus current Alpine package updates.
# Build args: BASE = official image ref; RUN_AS = the user the official image runs as (root if it sets none).
ARG BASE
FROM ${BASE}
ARG BASE
ARG RUN_AS=root
USER root
RUN apk upgrade --no-cache
USER ${RUN_AS}
# The label tells the scanner which official image to check for newer versions and rebuilds.
LABEL stackbrief.upstream="${BASE}" stackbrief.patch="apk upgrade"
