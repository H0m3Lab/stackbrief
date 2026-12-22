# Stackbrief scanner image: Alpine plus the few tools scan.sh needs (bash, curl, jq, the Docker CLI).
# There is no USER line, so it runs as root. It needs /var/run/docker.sock, which belongs to root and is as powerful as
# root on the host whatever user opens it (docs/security.md). It writes only to /data and /tmp.
FROM alpine:3.24
# GNU tools replace the busybox ones: scan.sh relies on GNU date, sort -V and grep. util-linux-misc brings flock.
RUN apk upgrade --no-cache && apk add --no-cache bash coreutils findutils grep sed gawk curl jq docker-cli util-linux-misc tzdata
COPY scan.sh entrypoint.sh /app/
RUN chmod 755 /app/*.sh
# Healthy = the scanner can reach Docker, which every scan needs. The daily loop is the main process: if it ends, the
# container stops and Docker restarts it.
HEALTHCHECK --interval=5m --timeout=15s --start-period=10s CMD docker version --format '{{.Server.Version}}' >/dev/null || exit 1
ENTRYPOINT ["/app/entrypoint.sh"]
