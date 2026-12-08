# shellcheck shell=bash

# Bashio logs API responses at debug and config/helper arguments at trace.
# Limit only the config read; the subshell preserves the caller's log level.
withSafeConfig() (
    if (( __BASHIO_LOG_LEVEL > __BASHIO_LOG_LEVEL_INFO )); then
        bashio::log.level info
    fi
    "$@"
)
