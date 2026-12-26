#!/command/with-contenv bashio
# shellcheck shell=bash
# ==============================================================================
# Home Assistant App: Cloudflared
# Runs the Cloudflare Tunnel for Home Assistant
# ==============================================================================
# shellcheck source=cloudflared/rootfs/usr/lib/cloudflared-config.sh
source "$(dirname "${BASH_SOURCE[0]}")/usr/lib/cloudflared-config.sh"

declare certificate="/data/cert.pem"
declare -a options run_parameters

# cloudflared prefers these over the configuration chosen below
unset TUNNEL_TOKEN TUNNEL_TOKEN_FILE

# Set common cloudflared tunnel options
options+=(--no-autoupdate)
options+=(--metrics="0.0.0.0:36500")

# Check for post_quantum option
if withSafeConfig bashio::config.true 'post_quantum'; then
    bashio::log.trace "bashio::config.true 'post_quantum'"
    options+=(--post-quantum)
fi

# Check for additional run parameters
readRunParameters
for run_parameter in "${run_parameters[@]}"; do
    bashio::log.trace "Adding configured run parameter."
    options+=("${run_parameter}")
done

# Check if we run local or remote managed tunnel and set related options
case "$(getTunnelTokenSource)" in
    option)
        bashio::log.trace "Using tunnel_token option."
        TUNNEL_TOKEN=$(withSafeConfig bashio::config 'tunnel_token')
        export TUNNEL_TOKEN
        options+=(run)
        ;;
    file)
        # cloudflared reads the token itself, so it stays out of the environment
        bashio::log.trace "Using tunnel token file."
        options+=(run --token-file="${CLOUDFLARED_TUNNEL_TOKEN_FILE}")
        ;;
    *)
        # The config written by the prepare service names the tunnel by its ID
        bashio::log.debug "using ${CLOUDFLARED_CONFIG_FILE} config file"
        options+=(--origincert="${certificate}")
        options+=(--config="${CLOUDFLARED_CONFIG_FILE}")
        options+=(run)
        ;;
esac

bashio::log.info "Connecting Cloudflare Tunnel..."
bashio::log.debug "Starting cloudflared tunnel."
exec cloudflared tunnel "${options[@]}"
