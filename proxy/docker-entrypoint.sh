#!/bin/sh
# docker-entrypoint.sh
# Reads the cluster DNS nameserver from /etc/resolv.conf and injects it
# into nginx.conf as the resolver, then starts OpenResty.
set -e

RESOLVER=$(grep '^nameserver' /etc/resolv.conf | head -1 | awk '{print $2}')

if [ -z "$RESOLVER" ]; then
  echo "WARNING: Could not determine DNS resolver from /etc/resolv.conf, defaulting to 10.96.0.10"
  RESOLVER="10.96.0.10"
fi

echo "Using DNS resolver: ${RESOLVER}"

sed -i "s|__RESOLVER__|${RESOLVER}|g" /usr/local/openresty/nginx/conf/nginx.conf

exec /usr/local/openresty/bin/openresty -g 'daemon off;'
