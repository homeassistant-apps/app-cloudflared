#!/command/with-contenv bashio
# shellcheck shell=bash
# ==============================================================================
# Home Assistant App: Cloudflared
#
# Decides whether to run Caddy based on the use_builtin_proxy setting or not.
# ==============================================================================

# shellcheck source=cloudflared/rootfs/usr/lib/cloudflared-config.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../../../usr/lib/cloudflared-config.sh"

# Remotely managed tunnels exit prepare early, so there is no Caddyfile for them
if bashio::config.true 'use_builtin_proxy' && [[ -z "$(getTunnelTokenSource)" ]]; then
    touch /etc/s6-overlay/user-bundles.d/user/contents.d/caddy
fi
