# shellcheck shell=bash

# The prepare service writes the local tunnel config here and run.sh starts
# cloudflared with it.
# shellcheck disable=SC2034
CLOUDFLARED_CONFIG_FILE="/tmp/config.json"

# Optional file with the remote tunnel token in the app's own config folder
# (the app_config mapping), used when the tunnel_token option is empty.
CLOUDFLARED_TUNNEL_TOKEN_FILE="${CLOUDFLARED_TUNNEL_TOKEN_FILE:-/config/tunnel_token}"

# Prints where the remote tunnel token comes from: "option", "file", or nothing
# for a locally managed tunnel. The option wins, so existing setups are kept.
# A broken symlink counts as a file, so the prepare service rejects it instead
# of falling back to a locally managed tunnel.
getTunnelTokenSource() {
    if withSafeConfig bashio::config.has_value 'tunnel_token'; then
        printf 'option'
    elif [[ -e "${CLOUDFLARED_TUNNEL_TOKEN_FILE}" || -L "${CLOUDFLARED_TUNNEL_TOKEN_FILE}" ]]; then
        printf 'file'
    fi
}

# Bashio logs API responses at debug and config/helper arguments at trace.
# Limit only the config read; the subshell preserves the caller's log level.
withSafeConfig() (
    if (( __BASHIO_LOG_LEVEL > __BASHIO_LOG_LEVEL_INFO )); then
        bashio::log.level info
    fi
    "$@"
)

# Populate the caller's run_parameters array without shell splitting or globbing.
readRunParameters() {
    local app_config
    if ! app_config=$(withSafeConfig bashio::app.config); then
        bashio::exit.nok "Unable to read app configuration for run_parameters."
    fi

    # shellcheck disable=SC2034
    readarray -d '' -t run_parameters < <(
        jq -j '
            if type != "object" then
                error("Expected an app configuration object")
            elif .run_parameters == null then
                empty
            elif (.run_parameters | type) != "array" then
                error("Expected a run_parameters array")
            else
                .run_parameters[]
                | if type != "string" then
                    error("Expected a string in run_parameters")
                  elif (explode | any(. == 0)) then
                    error("NUL is not allowed in run_parameters")
                  else
                    . + "\u0000"
                  end
            end
        ' <<<"${app_config}"
    )
    # readarray does not propagate errors from its process substitution.
    if ! wait "$!"; then
        bashio::exit.nok "Unable to parse configured run_parameters."
    fi
}
