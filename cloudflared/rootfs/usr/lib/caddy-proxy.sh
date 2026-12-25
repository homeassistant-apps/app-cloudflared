# shellcheck shell=bash
# ==============================================================================
# What the built-in Caddy proxy adds to the prepare service
# SC2154: external_hostname, ha_url and additional_hosts are set by prepare.
# shellcheck disable=SC2154
# ==============================================================================

# Services that Caddy can't proxy: any scheme but http, https and h2c, unix
# sockets and fixed status codes. Matched case-insensitively.
NOT_HTTP='^(?!(https?|h2c)://)[a-z][a-z0-9+.-]*://|^(unix|unix[+]tls|http_status):'
# Hostnames that Cloudflare gets a 403 for, set by setupBuiltinProxy
blocked_hostnames=()

# ------------------------------------------------------------------------------
# Writes and validates the Caddyfile
# ------------------------------------------------------------------------------
configureCaddy() {
    bashio::log.info "Configuring built-in Caddy proxy..."

    local auto_https=false port
    # The app info holds the options, so keep it out of debug logs
    port=$(withSafeConfig bashio::app.port "443/tcp")
    if [[ "${port}" == "443" ]]; then
        bashio::log.info "Port 443/tcp is exposed on host port 443, enabling automatic HTTPS for the local proxy"
        auto_https=true
    else
        bashio::log.info "Port 443/tcp is not exposed on host port 443, not enabling automatic HTTPS for the local proxy"
    fi

    bashio::log.info "Generating Caddyfile..."
    jq -n \
        --argjson auto_https "${auto_https}" \
        --arg ha_external_hostname "${external_hostname}" \
        --arg ha_service_url "${ha_url}" \
        --arg not_http "${NOT_HTTP}" \
        '{$auto_https, $ha_external_hostname, $ha_service_url,
          additional_hosts: ($ARGS.positional | map(select(.service | test($not_http; "i") | not)))}' \
        --jsonargs "${additional_hosts[@]}" |
        tempio -template /etc/caddy/Caddyfile.gtpl -out /etc/caddy/Caddyfile

    bashio::log.info "Validating Caddyfile..."
    caddy fmt --overwrite --config /etc/caddy/Caddyfile || bashio::exit.nok "Caddyfile formatting failed, please check the logs above."
    caddy validate --config /etc/caddy/Caddyfile || bashio::exit.nok "Caddyfile validation failed, please check the logs above."

    bashio::log.info "Adding host entry for communication between Cloudflared and Caddy..."
    echo "127.0.0.1 caddy.localhost" >>/etc/hosts
}

# ------------------------------------------------------------------------------
# Reads use_builtin_proxy and configures Caddy. An internalOnly host that Caddy
# doesn't serve, because the proxy is off or the service isn't HTTP, moves from
# additional_hosts to blocked_hostnames: no DNS entry, and Cloudflare gets a 403.
# ------------------------------------------------------------------------------
setupBuiltinProxy() {
    use_builtin_proxy=false
    if withSafeConfig bashio::config.true 'use_builtin_proxy'; then
        use_builtin_proxy=true
    fi

    local host hostname
    local -a routed_hosts=()
    blocked_hostnames=()
    for host in "${additional_hosts[@]}"; do
        if ! jq -e '.internalOnly == true' <<<"${host}" >/dev/null; then
            routed_hosts+=("${host}")
            continue
        fi
        hostname=$(jq -r '.hostname' <<<"${host}")
        # cloudflared matches hostnames literally, and "name." would skip its rule
        # TODO: drop the "name." entry once https://github.com/cloudflare/cloudflared/pull/1853
        # is merged, released and in this app's cloudflared
        blocked_hostnames+=("${hostname}.")
        if [[ "${use_builtin_proxy}" == "true" ]] &&
            jq -e --arg not_http "${NOT_HTTP}" '.service | test($not_http; "i") | not' <<<"${host}" >/dev/null; then
            routed_hosts+=("${host}")
        else
            blocked_hostnames+=("${hostname}")
        fi
    done
    additional_hosts=("${routed_hosts[@]}")

    if [[ "${use_builtin_proxy}" == "true" ]]; then
        configureCaddy
    fi
}

# ------------------------------------------------------------------------------
# Prints the tunnel config with every HTTP hostname routed through Caddy, if
# enabled, and the blocked hostnames refused
#
# Arguments:
#   $1 Tunnel config as JSON
# ------------------------------------------------------------------------------
applyProxyToIngress() {
    jq \
        --argjson proxy "${use_builtin_proxy:-false}" \
        --arg ca "/data/caddy/pki/authorities/local/root.crt" \
        --arg not_http "${NOT_HTTP}" \
        '.ingress |= map(
            del(.internalOnly)
            | if $proxy and .hostname and (.service | test($not_http; "i") | not) then
                .service = "https://caddy.localhost"
                # Caddy has a certificate cloudflared can verify, which allows HTTP/2
                | .originRequest |= (del(.noTLSVerify) + {caPool: $ca, http2Origin: true})
              else . end
        )
        # Before the catch-all, as their DNS records may still point at the tunnel,
        # and after the real rules: a cloudflared that ignores the trailing dot
        # would otherwise give the requests for "name" to the "name." rule
        | .ingress |= .[:-1] + ($ARGS.positional | map({hostname: ., service: "http_status:403"})) + .[-1:]' \
        --args "${blocked_hostnames[@]}" <<<"$1"
}
