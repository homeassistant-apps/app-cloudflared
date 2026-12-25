#!/bin/bash
# ==============================================================================
# Home Assistant App: Cloudflared
#
# Checks that Caddy answers, with a certificate that cloudflared can verify
# ==============================================================================

ca=/data/caddy/pki/authorities/local/root.crt
# Caddy creates its certificate authority on the first start; without the file,
# curl logs an error on every check
[[ -f "${ca}" ]] || exit 1

exec curl --fail --silent --output /dev/null --max-time 1 \
    --cacert "${ca}" \
    https://caddy.localhost/healthz
