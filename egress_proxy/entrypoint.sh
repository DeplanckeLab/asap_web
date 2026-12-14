#!/bin/sh
# Builds Smokescreen flags from comma-separated env lists shared with the Rails app:
#   OUTBOUND_DENY_RANGES  extra CIDRs to refuse on top of Smokescreen's built-in private ranges
#                         (e.g. the institution's public ranges that host intranet services)
#   OUTBOUND_ALLOW_HOSTS  hostnames exempt from IP filtering (trusted hosts inside a denied range;
#                         their DNS must be trusted, since this bypasses all IP checks for them)
# Settings without a flag (per-request deadlines, idle timeout) are in smokescreen.yaml; flags override it.
set -eu
set -- --config-file /etc/smokescreen/smokescreen.yaml --listen-port 4750 --timeout "${OUTBOUND_PROXY_CONNECT_TIMEOUT:-15s}" "$@"
IFS=','
for range in ${OUTBOUND_DENY_RANGES:-}; do
  range=$(echo "$range" | tr -d ' ')
  [ -n "$range" ] && set -- "$@" --deny-range "$range"
done
for host in ${OUTBOUND_ALLOW_HOSTS:-}; do
  host=$(echo "$host" | tr -d ' ')
  [ -n "$host" ] && set -- "$@" --unsafe-ip-filter-bypassed-domain "$host"
done
unset IFS
exec /usr/local/bin/smokescreen "$@"
