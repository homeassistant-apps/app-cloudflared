#!/bin/bash

ca=/data/caddy/pki/authorities/local/root.crt
# Caddy creates its certificate authority on the first start
[[ -f "${ca}" ]] || exit 1

exec curl --fail --silent --output /dev/null --max-time 1 \
    --cacert "${ca}" \
    https://caddy.localhost/healthz
