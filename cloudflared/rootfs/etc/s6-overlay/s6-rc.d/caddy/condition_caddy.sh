#!/command/with-contenv bashio
# shellcheck shell=bash
# ==============================================================================
# Home Assistant App: Cloudflared
#
# Decides whether to run Caddy based on the use_builtin_proxy setting or not.
# ==============================================================================

# Remotely managed tunnels exit prepare early, so there is no Caddyfile for them
if bashio::config.true 'use_builtin_proxy'; then
    if bashio::config.is_empty 'tunnel_token'; then
        touch /etc/s6-overlay/user-bundles.d/user/contents.d/caddy
    else
        bashio::log.warning "use_builtin_proxy is ignored because tunnel_token is set."
    fi
fi
