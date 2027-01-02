#!/command/with-contenv bashio
# shellcheck shell=bash
# ==============================================================================
# Home Assistant App: Cloudflared
#
# Configures the Cloudflare Tunnel and creates the needed DNS entry under the
# given hostname(s)
# ==============================================================================

# shellcheck source=cloudflared/rootfs/usr/lib/cloudflared-config.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../../../usr/lib/cloudflared-config.sh"
# shellcheck source=cloudflared/rootfs/usr/lib/caddy-proxy.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../../../usr/lib/caddy-proxy.sh"

# jq function shared by the readers of Home Assistant's .storage/http file. It
# returns the HTTP settings map, or null if there is none: version 1 keeps the
# map in .data, versions 2 and 3 in .data.stable.
HA_HTTP_SETTINGS_JQ='def http_settings:
    if (.data | type) != "object" then null
    elif .version == 1 then .data
    else .data.stable
    end;'

# ------------------------------------------------------------------------------
# Helper: Runs a command up to 4 times, waiting 2, 4 and 8 seconds between the
# attempts
#
# Arguments:
#   $1 What the command does, for the log, e.g. "create tunnel"
#   $@ Command to run
# ------------------------------------------------------------------------------
runWithRetry() {
    local description="$1" max_attempts=4 retry_delay=2 attempt
    shift

    for ((attempt = 1; attempt <= max_attempts; attempt++)); do
        if "$@"; then
            return 0
        fi
        if ((attempt == max_attempts)); then
            bashio::log.warning "Failed to ${description} (Attempt ${attempt}/${max_attempts}). No attempts remain."
            break
        fi
        bashio::log.warning "Failed to ${description} (Attempt ${attempt}/${max_attempts}). Retrying in ${retry_delay}s..."
        sleep "${retry_delay}"
        retry_delay=$((retry_delay * 2))
    done

    return 1
}

# ------------------------------------------------------------------------------
# Sets ha_url, the local origin for the external_hostname route
#
# Home Assistant HTTP storage is preferred: once its settings map exists, it
# decides TLS even if configuration.yaml still has certificates. YAML is parsed
# only for values storage cannot provide; port 8123 without TLS covers the rest.
# ------------------------------------------------------------------------------
setHomeAssistantUrl() {
    bashio::log.trace "${FUNCNAME[0]}"

    if bashio::var.is_empty "${external_hostname}"; then
        bashio::log.debug "No external_hostname configured, skipping check of Home Assistant port and SSL"
        ha_url="http://homeassistant:8123"
        return 0
    fi

    bashio::log.debug "Checking Home Assistant port and if SSL is used..."
    local ha_config_file="${HOMEASSISTANT_CONFIG_FILE:-/homeassistant/configuration.yaml}"
    local ha_storage_http="${HOMEASSISTANT_STORAGE_HTTP:-/homeassistant/.storage/http}"
    local ha_port=""
    local ha_ssl=""

    if [[ -f "${ha_storage_http}" ]]; then
        local storage_values
        local -a storage_fields=()
        # Prints the version, then the port and TLS state if a settings map exists
        if storage_values=$(jq -r "${HA_HTTP_SETTINGS_JQ}"'
            (.version | tojson),
            (http_settings | if type == "object" then
                (.server_port | if type == "number" then tostring else "" end),
                ([.ssl_certificate, .ssl_key] | all(. != null and . != ""))
            else
                "", ""
            end)
        ' "${ha_storage_http}" 2>/dev/null); then
            readarray -t storage_fields <<<"${storage_values}"
            case "${storage_fields[0]}" in
                1 | 2 | 3) ;;
                *)
                    bashio::log.warning "Unknown Home Assistant storage version '${storage_fields[0]}' in ${ha_storage_http}, falling back to version 2 behavior"
                    ;;
            esac

            ha_port="${storage_fields[1]:-}"
            ha_ssl="${storage_fields[2]:-}"
            if [[ -n "${ha_port}" ]]; then
                bashio::log.debug "Read Home Assistant port from ${ha_storage_http}: ${ha_port}"
            fi
            if [[ -n "${ha_ssl}" ]]; then
                bashio::log.debug "Read Home Assistant SSL from ${ha_storage_http}: ${ha_ssl}"
            fi
        else
            bashio::log.warning "Unable to parse Home Assistant HTTP storage at ${ha_storage_http}, falling back to ${ha_config_file}"
        fi
    fi

    if [[ -z "${ha_port}" || -z "${ha_ssl}" ]]; then
        local yaml_values
        local -a yaml_fields=()
        if yaml_values=$(yq '(.http.server_port // ""), (.http.ssl_certificate != null and .http.ssl_key != null)' "${ha_config_file}" 2>/dev/null); then
            readarray -t yaml_fields <<<"${yaml_values}"
            if [[ -z "${ha_port}" && -n "${yaml_fields[0]:-}" ]]; then
                ha_port="${yaml_fields[0]}"
                bashio::log.debug "Read Home Assistant port from ${ha_config_file}: ${ha_port}"
            fi
            if [[ -z "${ha_ssl}" && -n "${yaml_fields[1]:-}" ]]; then
                ha_ssl="${yaml_fields[1]}"
                bashio::log.debug "Read Home Assistant SSL from ${ha_config_file}: ${ha_ssl}"
            fi
        else
            bashio::log.warning "Unable to parse Home Assistant configuration file at ${ha_config_file}, using defaults for settings not found in storage"
        fi
    fi

    ha_port="${ha_port:-8123}"
    ha_ssl="${ha_ssl:-false}"
    bashio::log.debug "ha_port: ${ha_port}"
    bashio::log.debug "ha_ssl: ${ha_ssl}"

    local ha_protocol="http"
    if bashio::var.true "${ha_ssl}"; then
        ha_protocol="https"
    fi
    bashio::log.debug "ha_protocol: ${ha_protocol}"

    ha_url="${ha_protocol}://homeassistant:${ha_port}"
    bashio::log.debug "ha_url: ${ha_url}"
}

# jq functions for IP networks such as "172.30.33.0/24", "fd0c::/16" or a single
# address. network returns the address as a string of 32 or 128 bits with the
# prefix length, or null if the value is not a valid network. covers succeeds
# if the input network contains the given one.
# shellcheck disable=SC2016 # $names are jq variables
NETWORK_JQ='def network:
    def bits($width): . as $n | [range($width - 1; -1; -1) | ($n / pow(2; .) | floor) % 2 | tostring] | join("");
    def ipv4:
        split(".")
        | if length == 4 and all(.[]; test("^[0-9]{1,3}$") and tonumber <= 255)
          then map(tonumber | bits(8)) | join("")
          else null
          end;
    def ipv6:
        def groups: if . == "" then [] else split(":") end;
        split("::") as $parts
        | ($parts[0] | groups) as $head
        | ($parts[1] // "" | groups) as $tail
        | (if ($parts | length) == 2 then 8 - ($head | length) - ($tail | length) else 0 end) as $zeros
        | if ($parts | length) > 2
            or (($parts | length) == 2 and $zeros < 1)
            or (($parts | length) == 1 and ($head | length) != 8)
            or any(($head + $tail)[]; test("^[0-9a-fA-F]{1,4}$") | not)
          then null
          else $head + [range($zeros) | "0"] + $tail
            | map(ascii_downcase | explode | reduce .[] as $c (0; . * 16 + if $c > 57 then $c - 87 else $c - 48 end) | bits(16))
            | join("")
          end;
    if type != "string" or (split("/") | length) > 2 then null
    else
        split("/") as [$address, $prefix]
        | ($address | if contains(":") then ipv6 else ipv4 end) as $bits
        | if $bits == null then null
          elif $prefix == null then {bits: $bits, prefix: ($bits | length)}
          elif ($prefix | test("^[0-9]{1,3}$")) and ($prefix | tonumber) <= ($bits | length)
          then {bits: $bits, prefix: ($prefix | tonumber)}
          else null
          end
    end;
def covers($network):
    .prefix <= $network.prefix
    and (.bits | length) == ($network.bits | length)
    and .bits[:.prefix] == $network.bits[:.prefix];'

# ------------------------------------------------------------------------------
# Warn when Home Assistant is not configured to accept requests from the app.
# The settings map in .storage/http is authoritative once Home Assistant has
# migrated the http: section of configuration.yaml there. Settings that cannot
# be read are not checked.
# ------------------------------------------------------------------------------
checkHomeAssistantProxyConfig() {
    bashio::log.trace "${FUNCNAME[0]}"

    local ha_config_file="${HOMEASSISTANT_CONFIG_FILE:-/homeassistant/configuration.yaml}"
    local ha_storage_http="${HOMEASSISTANT_STORAGE_HTTP:-/homeassistant/.storage/http}"
    local docs_url="https://github.com/homeassistant-apps/app-cloudflared/blob/main/cloudflared/DOCS.md#http-server"
    local http_settings="" proxy_status

    if [[ -f "${ha_storage_http}" ]]; then
        http_settings=$(jq -c "${HA_HTTP_SETTINGS_JQ} http_settings | objects" "${ha_storage_http}" 2>/dev/null) ||
            http_settings=""
    fi
    if [[ -z "${http_settings}" && -f "${ha_config_file}" ]]; then
        http_settings=$(yq -o=json '.http' "${ha_config_file}" 2>/dev/null) || return 0
    fi
    [[ -n "${http_settings}" ]] || return 0

    # Prints whether X-Forwarded-For is trusted, then the app networks that no
    # trusted proxy network contains. Home Assistant accepts a single network
    # instead of a list.
    proxy_status=$(jq -r "${NETWORK_JQ}"'
        (.trusted_proxies | if type == "string" then [.] else arrays // [] end | map(network | values)) as $trusted
        | [
            .use_x_forwarded_for == true,
            (["172.30.33.0/24", "fd0c:ac1e:2100::/48"]
                | map(select(network as $required | any($trusted[]; covers($required)) | not))
                | join(" "))
        ] | @tsv
    ' <<<"${http_settings}" 2>/dev/null) || return 0

    local trusts_forwarded_for missing_proxies
    IFS=$'\t' read -r trusts_forwarded_for missing_proxies <<<"${proxy_status}"

    if [[ "${trusts_forwarded_for}" != "true" ]]; then
        bashio::log.warning "Home Assistant is not configured to trust reverse proxies. Enable Trust X-Forwarded-For under HTTP server settings; see ${docs_url}"
    fi
    if [[ -n "${missing_proxies}" ]]; then
        bashio::log.warning "Home Assistant may reject Cloudflared requests. Add ${missing_proxies} under HTTP server > Trusted proxies; see ${docs_url}"
    fi
}

# ------------------------------------------------------------------------------
# Validates configuration and sets global variables used in the script
# ------------------------------------------------------------------------------
validateConfigAndSetVars() {
    bashio::log.trace "${FUNCNAME[0]}"
    bashio::log.info "Validating app configuration..."

    local validHostnameRegex="^(([a-z0-9äöüß]|[a-z0-9äöüß][a-z0-9äöüß\-]*[a-z0-9äöüß])\.)*([a-z0-9]|[a-z0-9][a-z0-9\-]*[a-z0-9])$"

    # Check for minimum configuration options
    if
        withSafeConfig bashio::config.is_empty 'external_hostname' &&
            withSafeConfig bashio::config.is_empty 'additional_hosts' &&
            withSafeConfig bashio::config.is_empty 'catch_all_service' &&
            withSafeConfig bashio::config.is_empty 'nginx_proxy_manager'
    then
        bashio::exit.nok "Cannot run without a tunnel token (tunnel_token option or ${CLOUDFLARED_TUNNEL_TOKEN_FILE} file), external_hostname, additional_hosts, catch_all_service or nginx_proxy_manager. Please set at least one of these."
    fi

    # Set and validate 'external_hostname'
    if withSafeConfig bashio::config.has_value 'external_hostname'; then
        external_hostname="$(withSafeConfig bashio::config 'external_hostname')"
        if ! [[ ${external_hostname} =~ ${validHostnameRegex} ]]; then
            bashio::exit.nok "'${external_hostname}' is not a valid hostname. Please make sure not to include the protocol (e.g. 'https://') nor the port (e.g. ':8123') and only use lowercase characters in the 'external_hostname'."
        fi
    else
        external_hostname=""
    fi
    bashio::log.debug "external_hostname: ${external_hostname}"

    # Set and validate 'additional_hosts'
    if withSafeConfig bashio::config.has_value 'additional_hosts'; then
        local app_config
        local additional_hosts_json
        if ! app_config="$(withSafeConfig bashio::app.config)" ||
            ! additional_hosts_json=$(jq -c '.additional_hosts[]' <<<"${app_config}"); then
            bashio::exit.nok "Unable to read configured additional_hosts."
        fi
        additional_hosts=()
        if [[ -n "${additional_hosts_json}" ]]; then
            readarray -t additional_hosts <<<"${additional_hosts_json}"
        fi

        local additional_host
        local hostname
        local service
        local -A seen_hostnames=()
        [[ -z "${external_hostname}" ]] || seen_hostnames["${external_hostname}"]=1
        for additional_host in "${additional_hosts[@]}"; do
            bashio::log.debug "Checking configured additional host..."
            hostname=$(jq -r '.hostname' <<<"${additional_host}")
            service=$(jq -r '.service' <<<"${additional_host}")
            if [[ -z "${hostname}" && -z "${service}" ]]; then
                bashio::exit.nok "'hostname' and 'service' in 'additional_hosts' are empty, please enter a valid String"
            fi
            if [[ -z "${hostname}" ]]; then
                bashio::exit.nok "'hostname' in 'additional_hosts' is empty, please enter a valid String"
            fi
            # Check if hostname of 'additional_host' includes a valid hostname
            if ! [[ ${hostname} =~ ${validHostnameRegex} ]]; then
                bashio::exit.nok "'${hostname}' in 'additional_hosts' is not a valid hostname. Please make sure not to include the protocol (e.g. 'https://') nor the port (e.g. ':8123') and only use lowercase characters in the 'hostname'."
            fi
            # Cloudflared would silently use only the first route for a hostname
            if [[ -n "${seen_hostnames[${hostname}]:-}" ]]; then
                bashio::exit.nok "'${hostname}' is configured more than once. Each hostname in 'external_hostname' and 'additional_hosts' must be unique."
            fi
            seen_hostnames["${hostname}"]=1
            if [[ -z "${service}" ]]; then
                bashio::exit.nok "'service' in 'additional_hosts' for hostname ${hostname} is empty, please enter a valid String"
            fi
        done
    else
        additional_hosts=()
    fi

    # Check if 'catch_all_service' is included in config with an empty String
    if withSafeConfig bashio::config.exists 'catch_all_service' && withSafeConfig bashio::config.is_empty 'catch_all_service'; then
        bashio::exit.nok "'catch_all_service' is defined as an empty String. Please remove 'catch_all_service' from the configuration or enter a valid String"
    fi

    # Check if 'catch_all_service' and 'nginx_proxy_manager' are both included in config.
    if withSafeConfig bashio::config.has_value 'catch_all_service' && withSafeConfig bashio::config.true 'nginx_proxy_manager'; then
        bashio::exit.nok "The config includes 'nginx_proxy_manager' and 'catch_all_service'. Please delete one of them since they are mutually exclusive"
    fi

    # Set other global variables
    tunnel_uuid=""
    data_path="/data"
    setHomeAssistantUrl

    if withSafeConfig bashio::config.has_value 'tunnel_name'; then
        tunnel_name="$(withSafeConfig bashio::config 'tunnel_name')"
    else
        tunnel_name="homeassistant"
    fi
    bashio::log.debug "tunnel_name: ${tunnel_name}"
}

# ------------------------------------------------------------------------------
# Warns about Cloudflare endpoints that cannot be reached. This only helps
# debugging; it does not stop the app.
# ------------------------------------------------------------------------------
checkConnectivity() {
    local endpoint host port protocol all_reachable=true
    local -a nc_options

    for endpoint in \
        "region1.v2.argotunnel.com 7844 TCP" \
        "region1.v2.argotunnel.com 7844 UDP" \
        "region2.v2.argotunnel.com 7844 TCP" \
        "region2.v2.argotunnel.com 7844 UDP" \
        "api.cloudflare.com 443 TCP"; do
        read -r host port protocol <<<"${endpoint}"
        nc_options=(-z -w 1)
        if [[ "${protocol}" == "UDP" ]]; then
            nc_options+=(-u)
        fi

        bashio::log.debug "Checking ${host} ${protocol} port ${port}"
        if ! nc "${nc_options[@]}" "${host}" "${port}" &>/dev/null; then
            bashio::log.warning "${host} ${protocol} port ${port} not reachable"
            all_reachable=false
        fi
    done

    if [[ "${all_reachable}" != "true" ]]; then
        bashio::log.warning "Some necessary services may not be reachable from your host."
        bashio::log.warning "Please review lines above and check your firewall/router settings."
    fi
}

# ------------------------------------------------------------------------------
# Waits until DNS can resolve Cloudflare. After a power outage, the network may
# come up after the app; failing then would leave the app stopped.
# ------------------------------------------------------------------------------
waitForDns() {
    bashio::log.trace "${FUNCNAME[0]}"
    local started="${SECONDS}" next_warning="${SECONDS}" waited=false

    # Either name is enough, so a DNS filter blocking one cannot stall startup
    until getent hosts region1.v2.argotunnel.com &>/dev/null ||
        getent hosts api.cloudflare.com &>/dev/null; do
        if (( SECONDS >= next_warning )); then
            bashio::log.warning "Cannot resolve region1.v2.argotunnel.com or api.cloudflare.com yet. Waiting for DNS before connecting to Cloudflare; check the network and DNS settings if this persists."
            next_warning=$((SECONDS + 60))
        fi
        waited=true
        # The local proxy does not need the internet. A host with no stored
        # certificate gets one at Caddy's next retry after DNS returns, not at once
        touch /dev/shm/start-caddy
        sleep 5
    done

    if bashio::var.true "${waited}"; then
        bashio::log.info "DNS is available after $((SECONDS - started))s, continuing"
    fi
}

# ------------------------------------------------------------------------------
# Check if Cloudflared certificate (authorization) is available
# ------------------------------------------------------------------------------
hasCertificate() {
    bashio::log.trace "${FUNCNAME[0]}"
    bashio::log.info "Checking for existing certificate..."
    if bashio::fs.file_exists "${data_path}/cert.pem"; then
        bashio::log.info "Existing certificate found"
        return "${__BASHIO_EXIT_OK}"
    fi

    bashio::log.notice "No certificate found"
    return "${__BASHIO_EXIT_NOK}"
}

# ------------------------------------------------------------------------------
# Create cloudflare certificate
# ------------------------------------------------------------------------------
createCertificate() {
    bashio::log.trace "${FUNCNAME[0]}"
    bashio::log.info "Creating new certificate..."
    bashio::log.notice
    bashio::log.notice "Please follow the Cloudflare Auth-Steps:"
    bashio::log.notice
    if ! cloudflared tunnel login; then
        bashio::exit.nok "Cloudflare login failed or was not completed. Restart the app to generate a new authorization link."
    fi

    if ! bashio::fs.file_exists /root/.cloudflared/cert.pem; then
        bashio::exit.nok "Cloudflare login completed without an authorization certificate. Restart the app to generate a new authorization link."
    fi

    bashio::log.info "Cloudflare authentication succeeded; moving the certificate to '${data_path}'."

    mv /root/.cloudflared/cert.pem "${data_path}/cert.pem" || bashio::exit.nok "Failed to move auth file"

    hasCertificate || bashio::exit.nok "Failed to create certificate"
}

# ------------------------------------------------------------------------------
# Helper: Prints the Cloudflare tunnel with ID tunnel_uuid as JSON, including a
# deleted one. Fails if Cloudflare cannot be queried or does not list it.
# ------------------------------------------------------------------------------
getTunnel() {
    local tunnels
    tunnels=$(cloudflared --origincert="${data_path}/cert.pem" tunnel \
        list --output="json" --show-deleted --id="${tunnel_uuid}") &&
        jq -ec '.[0] // empty' <<<"${tunnels}"
}

# ------------------------------------------------------------------------------
# Check if the tunnel credentials exist and belong to the configured tunnel.
# Discards the credentials of a tunnel that was deleted in Cloudflare.
# ------------------------------------------------------------------------------
hasTunnel() {
    bashio::log.trace "${FUNCNAME[0]}"
    bashio::log.info "Checking for existing tunnel..."

    # Check if tunnel file(s) exist
    if ! bashio::fs.file_exists "${data_path}/tunnel.json"; then
        bashio::log.notice "No tunnel file found"
        return "${__BASHIO_EXIT_NOK}"
    fi

    # Get tunnel UUID from JSON
    tunnel_uuid="$(bashio::jq "${data_path}/tunnel.json" ".TunnelID")"

    bashio::log.info "Existing tunnel with ID ${tunnel_uuid} found"

    # Get tunnel name from Cloudflare API by tunnel id with exponential retry logic
    bashio::log.info "Checking if existing tunnel matches name given in config"

    local tunnel existing_tunnel_name
    if ! tunnel=$(runWithRetry "query Cloudflare API for tunnel name" getTunnel); then
        bashio::log.error "Could not verify tunnel name due to a persistent network or API error."
        bashio::exit.nok
    fi

    # cloudflared prints the zero time 0001-01-01T00:00:00Z if it is not deleted
    if jq -e '(.deleted_at // "") | . != "" and (startswith("0001-") | not)' <<<"${tunnel}" >/dev/null; then
        bashio::log.warning "Tunnel ${tunnel_uuid} was deleted in Cloudflare. Discarding its credentials to set up the tunnel '${tunnel_name}' again."
        rm -f -- "${data_path}/tunnel.json" ||
            bashio::exit.nok "Failed to remove the credentials of the deleted tunnel from ${data_path}/tunnel.json."
        return "${__BASHIO_EXIT_NOK}"
    fi

    existing_tunnel_name=$(jq -r '.name' <<<"${tunnel}")
    bashio::log.debug "Existing Cloudflare Tunnel name: $existing_tunnel_name"

    if [[ $tunnel_name != "$existing_tunnel_name" ]]; then
        bashio::log.error "Existing Cloudflare Tunnel name does not match app config."
        bashio::log.error "---------------------------------------"
        bashio::log.error "App Configuration tunnel name: ${tunnel_name}"
        bashio::log.error "Tunnel credentials file tunnel name: ${existing_tunnel_name}"
        bashio::log.error "---------------------------------------"
        bashio::log.error "Align app configuration to match existing tunnel credential file"
        bashio::log.error "or re-install the app."
        bashio::exit.nok
    fi
    bashio::log.info "Existing Cloudflare Tunnel name matches config, proceeding with existing tunnel file"

    return "${__BASHIO_EXIT_OK}"
}

# ------------------------------------------------------------------------------
# Helper: Creates the tunnel once. A failed attempt may still have created it at
# Cloudflare, e.g. if the response was lost, so then fetch its credentials.
# ------------------------------------------------------------------------------
createOrRecoverTunnel() {
    cloudflared --origincert="${data_path}/cert.pem" --cred-file="${data_path}/tunnel.json" tunnel --loglevel "${CLOUDFLARED_LOG}" create "${tunnel_name}" ||
        recoverTunnel
}

# ------------------------------------------------------------------------------
# Create Cloudflare Tunnel with name from HA-App-Config
# ------------------------------------------------------------------------------
createTunnel() {
    bashio::log.trace "${FUNCNAME[0]}"
    bashio::log.info "Creating new tunnel..."

    if ! runWithRetry "create tunnel" createOrRecoverTunnel; then
        bashio::exit.nok "Failed to create tunnel after multiple attempts.
    Please check the Cloudflare Zero Trust Dashboard for an existing tunnel with the name ${tunnel_name} and delete it:
    Visit https://one.dash.cloudflare.com, then click on Networks -> Tunnels"
    fi

    bashio::log.debug "Created new tunnel credentials."

    hasTunnel || bashio::exit.nok "Failed to create tunnel"
}

# ------------------------------------------------------------------------------
# Identify routing options that cannot be applied to a remote-managed tunnel.
# ------------------------------------------------------------------------------
logIgnoredRoutingOptions() {
    bashio::log.trace "${FUNCNAME[0]}"
    local -a ignored_options=()
    local option

    for option in external_hostname additional_hosts tunnel_name catch_all_service nginx_proxy_manager use_builtin_proxy; do
        if withSafeConfig bashio::config.has_value "${option}"; then
            ignored_options+=("${option}")
        fi
    done

    if ((${#ignored_options[@]} > 0)); then
        bashio::log.warning "Ignoring local routing options because a tunnel token is set: ${ignored_options[*]}. Configure these routes in Cloudflare."
    fi
}

# ------------------------------------------------------------------------------
# Re-fetch credentials when a locally managed tunnel exists but its file is gone.
# ------------------------------------------------------------------------------
recoverTunnel() {
    bashio::log.trace "${FUNCNAME[0]}"
    local recovered_credentials="${data_path}/tunnel.json.recovered"

    rm -f -- "${recovered_credentials}"
    if cloudflared --origincert="${data_path}/cert.pem" tunnel token \
        --cred-file="${recovered_credentials}" "${tunnel_name}"; then
        if ! mv -- "${recovered_credentials}" "${data_path}/tunnel.json"; then
            bashio::exit.nok "Failed to save recovered tunnel credentials to ${data_path}/tunnel.json."
        fi
        bashio::log.info "Recovered credentials for the existing tunnel '${tunnel_name}'."
        return 0
    fi

    rm -f -- "${recovered_credentials}"
    return 1
}

# ------------------------------------------------------------------------------
# Prints the local tunnel config as JSON. Configured values are passed to jq as
# arguments, never as program text.
#
# Arguments:
#   $1 Service for requests that match no hostname (the catch-all route)
# ------------------------------------------------------------------------------
buildCloudflaredConfig() {
    local fallback_service="$1"

    jq -n \
        --arg tunnel "${tunnel_uuid}" \
        --arg credentials_file "${data_path}/tunnel.json" \
        --arg hostname "${external_hostname}" \
        --arg ha_service "${ha_url}" \
        --arg fallback_service "${fallback_service}" \
        '{
            tunnel: $tunnel,
            "credentials-file": $credentials_file,
            ingress: (
                (if $hostname == "" then [] else [{hostname: $hostname, service: $ha_service}] end)
                + ($ARGS.positional | map(
                    .disableChunkedEncoding as $disable_chunked_encoding
                    | del(.disableChunkedEncoding, .internalOnly)
                    | if $disable_chunked_encoding == null then .
                      else .originRequest += {disableChunkedEncoding: $disable_chunked_encoding}
                      end
                ))
                + [{service: $fallback_service}]
                | map(.originRequest += {noTLSVerify: true})
            )
        }' \
        --jsonargs "${additional_hosts[@]}"
}

# ------------------------------------------------------------------------------
# Create Cloudflare config with variables from HA-App-Config
# ------------------------------------------------------------------------------
createConfig() {
    local config
    local fallback_service
    bashio::log.trace "${FUNCNAME[0]}"
    bashio::log.info "Creating config file..."

    # Check if NGINX Proxy Manager is used to finalize configuration
    if withSafeConfig bashio::config.true 'nginx_proxy_manager'; then
        bashio::log.warning "Running with Nginxproxymanager support, make sure the app is installed and running."
        fallback_service="http://a0d7b954-nginxproxymanager:80"
    elif withSafeConfig bashio::config.has_value 'catch_all_service'; then
        bashio::log.info "Running with Catch all Service"
        fallback_service="$(withSafeConfig bashio::config 'catch_all_service')"
    else
        # Send all other requests to HTTP 404
        fallback_service="http_status:404"
    fi

    if ! config=$(buildCloudflaredConfig "${fallback_service}") ||
        ! config=$(applyProxyToIngress "${config}"); then
        bashio::exit.nok "Failed to build Cloudflare config."
    fi

    # Write content of config variable to config file for cloudflared
    if ! printf '%s\n' "${config}" >"${CLOUDFLARED_CONFIG_FILE}"; then
        bashio::exit.nok "Failed to write Cloudflare config to ${CLOUDFLARED_CONFIG_FILE}."
    fi

    # Validate config using cloudflared
    bashio::log.info "Validating config file..."
    bashio::log.debug "Validating generated Cloudflare config."
    cloudflared tunnel --config="${CLOUDFLARED_CONFIG_FILE}" --loglevel "${CLOUDFLARED_LOG}" ingress validate ||
        bashio::exit.nok "Validation of Config failed, please check the logs above."

    bashio::log.debug "Cloudflare config validated."
}

# ------------------------------------------------------------------------------
# Routes the DNS records of external_hostname and all additional hosts to the
# tunnel, replacing existing records with the same name
# ------------------------------------------------------------------------------
createDNS() {
    bashio::log.trace "${FUNCNAME[0]}"
    local -a hostnames=()
    local additional_host hostname

    if [[ -n "${external_hostname}" ]]; then
        hostnames+=("${external_hostname}")
    fi
    for additional_host in "${additional_hosts[@]}"; do
        hostnames+=("$(jq -r '.hostname' <<<"${additional_host}")")
    done

    for hostname in "${hostnames[@]}"; do
        bashio::log.info "Creating DNS entry ${hostname}..."
        runWithRetry "create DNS entry for ${hostname}" \
            cloudflared --origincert="${data_path}/cert.pem" tunnel --loglevel "${CLOUDFLARED_LOG}" route dns -f "${tunnel_uuid}" "${hostname}" ||
            bashio::exit.nok "Failed to create DNS entry ${hostname}."
    done
}

# ------------------------------------------------------------------------------
# Set Cloudflared log level
# ------------------------------------------------------------------------------
setCloudflaredLogLevel() {

    # Set cloudflared log to "info" as default
    CLOUDFLARED_LOG="info"

    # Check if user wishes to change log severity
    local -a run_parameters
    local run_parameter
    readRunParameters
    for run_parameter in "${run_parameters[@]}"; do
        bashio::log.trace "Checking configured run parameter."
        if [[ $run_parameter == --loglevel=* ]]; then
            CLOUDFLARED_LOG=${run_parameter#*=}
            bashio::log.trace "Setting Cloudflared log level from run parameters."
        fi
    done

    bashio::log.debug "Cloudflared log level configured."

}

# ------------------------------------------------------------------------------
# Check the optional tunnel token file. A file that exists but cannot be used
# stops the app instead of falling back to a locally managed tunnel, which could
# move the DNS records of the remote tunnel.
# ------------------------------------------------------------------------------
checkTunnelTokenFile() {
    bashio::log.trace "${FUNCNAME[0]}"

    local docs_url="https://github.com/homeassistant-apps/app-cloudflared/blob/main/cloudflared/DOCS.md#tunnel-token-file-recommended"
    local token_file="${CLOUDFLARED_TUNNEL_TOKEN_FILE}"
    local token

    if [[ ! -e "${token_file}" && ! -L "${token_file}" ]]; then
        # Windows Notepad adds .txt to the file name
        if [[ -e "${token_file}.txt" ]]; then
            bashio::exit.nok "Found ${token_file}.txt but no ${token_file}. Rename the file to ${token_file##*/}, without the .txt extension; see ${docs_url}"
        fi
        return 0
    fi

    if [[ ! -f "${token_file}" || ! -r "${token_file}" ]]; then
        bashio::exit.nok "${token_file} exists but is not a readable file. Save the tunnel token in it, or delete it to use a locally managed tunnel; see ${docs_url}"
    fi
    if ! token=$(<"${token_file}"); then
        bashio::exit.nok "Unable to read ${token_file}."
    fi

    # cloudflared ignores leading and trailing whitespace
    token="${token#"${token%%[![:space:]]*}"}"
    token="${token%"${token##*[![:space:]]}"}"
    if [[ -z "${token}" ]]; then
        bashio::exit.nok "${token_file} is empty. Save the tunnel token in it, or delete it to use a locally managed tunnel; see ${docs_url}"
    fi
    if [[ "${token}" == *[[:space:]]* ]]; then
        bashio::exit.nok "${token_file} must contain only the tunnel token, without spaces or line breaks; see ${docs_url}"
    fi

    bashio::log.info "Using the tunnel token from ${token_file}."
}

# ------------------------------------------------------------------------------
# Check how the remote tunnel token is stored
# ------------------------------------------------------------------------------
checkTunnelTokenStorage() {
    bashio::log.trace "${FUNCNAME[0]}"

    local docs_url="https://github.com/homeassistant-apps/app-cloudflared/blob/main/cloudflared/DOCS.md#option-tunnel_token"
    local stored_options stored_token
    if ! stored_options=$(withSafeConfig bashio::app.options); then
        bashio::exit.nok "Unable to inspect the stored tunnel_token option."
    fi

    if ! stored_token=$(jq -er '
        if type == "object" then
            (.tunnel_token // "" | strings)
        else
            error("Expected an options object")
        end
    ' <<<"${stored_options}"); then
        bashio::exit.nok "Unable to parse the stored tunnel_token option."
    fi

    case "${stored_token}" in
        "")
            checkTunnelTokenFile
            return 0
            ;;
        "!secret "*)
            if withSafeConfig bashio::config.is_empty 'tunnel_token'; then
                bashio::exit.nok "The secret referenced by tunnel_token is empty. Set the token in secrets.yaml; see ${docs_url}"
            fi
            bashio::log.info "Using tunnel_token from Home Assistant secrets."
            ;;
        "!"*)
            bashio::exit.nok "tunnel_token starts with '!' but is not a secret reference. Use exactly '!secret <name>'; see ${docs_url}"
            ;;
        *)
            bashio::log.notice "tunnel_token is stored in plain text in the app configuration. Consider moving it to the tunnel token file ${CLOUDFLARED_TUNNEL_TOKEN_FILE}; see ${docs_url}"
            ;;
    esac

    if [[ -e "${CLOUDFLARED_TUNNEL_TOKEN_FILE}" || -L "${CLOUDFLARED_TUNNEL_TOKEN_FILE}" ]]; then
        bashio::log.warning "Ignoring ${CLOUDFLARED_TUNNEL_TOKEN_FILE} because the tunnel_token option is set. Remove tunnel_token from the app configuration to use the file."
    fi
}

# ==============================================================================
# RUN LOGIC
# ------------------------------------------------------------------------------
main() {
    bashio::log.trace "${FUNCNAME[0]}"

    setCloudflaredLogLevel
    checkTunnelTokenStorage

    local token_source
    token_source=$(getTunnelTokenSource)

    # Run connectivity checks if debug mode activated
    if bashio::debug; then
        bashio::log.debug "Checking connectivity to Cloudflare"
        checkConnectivity
    fi

    if [[ -n "${token_source}" ]] ||
        withSafeConfig bashio::config.has_value 'external_hostname'; then
        checkHomeAssistantProxyConfig
    fi

    # Run service with tunnel token without creating config
    if [[ -n "${token_source}" ]]; then
        waitForDns
        bashio::log.info "Using Cloudflare Remote Management Tunnel"
        bashio::log.info "Routing options are ignored; post_quantum, run_parameters and log_level still apply."
        logIgnoredRoutingOptions
        bashio::exit.ok
    fi

    validateConfigAndSetVars
    setupBuiltinProxy

    waitForDns

    if ! hasCertificate; then
        createCertificate
    fi

    if ! hasTunnel; then
        if recoverTunnel; then
            hasTunnel || bashio::exit.nok "Failed to verify recovered tunnel credentials."
        else
            bashio::log.notice "Could not recover credentials for '${tunnel_name}'; attempting to create a new tunnel."
            createTunnel
        fi
    fi

    createConfig

    createDNS

    bashio::log.info "Finished setting up the Cloudflare Tunnel"
    # Only now, so that Caddy asks for certificates once the DNS entries exist
    touch /dev/shm/start-caddy
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    # Ends the caddy-wait service if prepare stops before allowing Caddy to start
    trap 'touch /dev/shm/prepare-exited' EXIT
    main "$@"
fi
