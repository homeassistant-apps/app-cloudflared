#!/usr/bin/env bash
# SC1091: Bashio is supplied by the app image and the prepare script is sourced dynamically.
# SC2034: globals are consumed by Bashio and the sourced startup scripts.
# SC2317: mocks are called indirectly by the startup scripts.
# shellcheck disable=SC1091,SC2034,SC2317
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

if [[ -e /tmp/config.json ]]; then
    printf 'Run logging tests in a fresh app container; /tmp/config.json already exists.\n' >&2
    exit 1
fi

TEST_DIR="$(mktemp -d)"
CACHE_DIR="${TEST_DIR}/cache"
mkdir "${CACHE_DIR}"
trap 'rm -f -- "${TEST_DIR}/startup.log" "${TEST_DIR}/tunnel.json" "${TEST_DIR}/tunnel_token" "${CACHE_DIR}"/addons.self.*.cache /tmp/config.json; rmdir -- "${CACHE_DIR}" "${TEST_DIR}"' EXIT
CLOUDFLARED_TUNNEL_TOKEN_FILE="${TEST_DIR}/tunnel_token"

# shellcheck source=./test-helpers.sh
source "${SCRIPT_DIR}/test-helpers.sh"
source /usr/lib/bashio/bashio.sh
source "${ROOT_DIR}/rootfs/etc/s6-overlay/s6-rc.d/prepare/run.sh"

# Keep the real API, cache, config and logging helpers; replace network transport.
curl() {
    local arg stored_options="${TEST_STORED_OPTIONS:-}"
    [[ -n "${stored_options}" ]] || stored_options='{}'
    for arg in "$@"; do
        case "${arg}" in
            */addons/self/info*)
                printf '{"result":"ok","data":{"options":%s}}\n200' "${stored_options}"
                return
                ;;
        esac
    done
    printf '{"result":"ok","data":%s}\n200' "${TEST_APP_CONFIG}"
}

cloudflared() {
    case " $* " in
        *" ingress validate "*) command cloudflared "$@" ;;
        *" list --output=json "*) printf '[{"name":"homeassistant"}]\n' ;;
        *" create homeassistant "*)
            printf '{"TunnelID":"00000000-0000-0000-0000-000000000001","TunnelSecret":"SYNTHETIC_CREDENTIAL"}\n' >"${data_path}/tunnel.json"
            ;;
        *" route dns "*) : ;;
        *) fail "Unexpected cloudflared invocation" ;;
    esac
}

getent() { :; }

checkConnectivity() { :; }

for level in info debug trace; do
    for mode in remote remote-secret empty-secret remote-file empty-file local failed-read; do
        rm -f -- "${CACHE_DIR}"/addons.self.*.cache "${TEST_DIR}/tunnel.json" "${CLOUDFLARED_TUNNEL_TOKEN_FILE}"

        # Do not put the subshell in an if: that disables errexit inside it.
        set +e
        (
            set -e
            builtin exec {LOG_FD}>&1
            unset TUNNEL_TOKEN
            bashio::log.level "${level}"
            expected_log_level="${__BASHIO_LOG_LEVEL}"

            if [[ "${mode}" == "failed-read" ]]; then
                # Called indirectly by Bashio's API helper.
                # shellcheck disable=SC2329
                curl() { printf 'SYNTHETIC_FAILED_RESPONSE'; return 1; }
                if ( setCloudflaredLogLevel ) >/dev/null; then
                    fail "Configuration read failure was hidden"
                fi
            else
                TEST_APP_CONFIG='{"tunnel_name":"homeassistant","post_quantum":true,"run_parameters":["--label=SYNTHETIC_LABEL with spaces","--loglevel=info"]}'
                expected_args=(cloudflared tunnel --no-autoupdate --metrics=0.0.0.0:36500 --post-quantum "--label=SYNTHETIC_LABEL with spaces" --loglevel=info)

                if [[ "${mode}" == "remote" ]]; then
                    TEST_APP_CONFIG=$(jq -c '.tunnel_token = "SYNTHETIC_TUNNEL_TOKEN"' <<<"${TEST_APP_CONFIG}")
                    TEST_STORED_OPTIONS='{"tunnel_token":"SYNTHETIC_TUNNEL_TOKEN"}'
                    ( main )
                    expected_args+=(run)
                elif [[ "${mode}" == "remote-secret" ]]; then
                    TEST_APP_CONFIG=$(jq -c '.tunnel_token = "SYNTHETIC_TUNNEL_TOKEN"' <<<"${TEST_APP_CONFIG}")
                    TEST_STORED_OPTIONS='{"tunnel_token":"!secret cloudflared_tunnel_token"}'
                    ( main )
                    expected_args+=(run)
                elif [[ "${mode}" == "empty-secret" ]]; then
                    TEST_APP_CONFIG=$(jq -c '.tunnel_token = ""' <<<"${TEST_APP_CONFIG}")
                    TEST_STORED_OPTIONS='{"tunnel_token":"!secret cloudflared_tunnel_token"}'
                    main_status=0
                    ( main ) || main_status=$?
                    [[ "${main_status}" -ne 0 ]] || fail "Empty secret unexpectedly started"
                elif [[ "${mode}" == "remote-file" ]]; then
                    TEST_STORED_OPTIONS='{}'
                    printf 'SYNTHETIC_TUNNEL_TOKEN\n' >"${CLOUDFLARED_TUNNEL_TOKEN_FILE}"
                    ( main )
                    expected_args+=(run "--token-file=${CLOUDFLARED_TUNNEL_TOKEN_FILE}")
                elif [[ "${mode}" == "empty-file" ]]; then
                    TEST_STORED_OPTIONS='{}'
                    : >"${CLOUDFLARED_TUNNEL_TOKEN_FILE}"
                    main_status=0
                    ( main ) || main_status=$?
                    [[ "${main_status}" -ne 0 ]] || fail "Empty token file unexpectedly started"
                else
                    TEST_STORED_OPTIONS='{}'
                    TEST_APP_CONFIG=$(jq -c '. + {
                        external_hostname: "example.com",
                        additional_hosts: [{
                            hostname: "router.example.com",
                            service: "http://SYNTHETIC_INTERNAL_SERVICE:1234",
                            disableChunkedEncoding: false
                        }],
                        catch_all_service: "http://SYNTHETIC_CATCH_ALL:5678"
                    }' <<<"${TEST_APP_CONFIG}")
                    HOMEASSISTANT_CONFIG_FILE="${SCRIPT_DIR}/resources/config-default.yaml"
                    HOMEASSISTANT_STORAGE_HTTP="${TEST_DIR}/missing-http-storage"

                    setCloudflaredLogLevel
                    validateConfigAndSetVars
                    data_path="${TEST_DIR}"
                    createTunnel
                    createConfig
                    createDNS
                    jq -e '
                        [.ingress[].service] == [
                            "http://homeassistant:8123",
                            "http://SYNTHETIC_INTERNAL_SERVICE:1234",
                            "http://SYNTHETIC_CATCH_ALL:5678"
                        ] and .ingress[1].originRequest.disableChunkedEncoding == false
                    ' /tmp/config.json >/dev/null
                    expected_args+=(--origincert=/data/cert.pem --config=/tmp/config.json run)
                fi

                # Called by the sourced startup script.
                # shellcheck disable=SC2329
                exec() { TEST_COMMAND_ARGS=("$@"); }
                if [[ "${mode}" != empty-* ]]; then
                    source "${ROOT_DIR}/rootfs/run.sh"
                    assert_eq "${expected_args[*]@Q}" "${TEST_COMMAND_ARGS[*]@Q}" "launch arguments"
                    if [[ "${mode}" == "local" || "${mode}" == "remote-file" ]]; then
                        [[ -z "${TUNNEL_TOKEN:-}" ]] || fail "${mode} unexpectedly set TUNNEL_TOKEN"
                    else
                        [[ "${TUNNEL_TOKEN:-}" == "SYNTHETIC_TUNNEL_TOKEN" ]] || fail "Remote token was not passed through TUNNEL_TOKEN"
                    fi
                fi
            fi

            [[ "${__BASHIO_LOG_LEVEL}" == "${expected_log_level}" ]] || fail "App log level was changed"
            bashio::log.trace "Startup trace remains enabled."
        ) >"${TEST_DIR}/startup.log" 2>&1
        status=$?
        set -e

        if [[ ${status} -ne 0 ]]; then
            cat "${TEST_DIR}/startup.log" >&2
            fail "${mode} startup at ${level} (exit ${status})"
        fi
        if grep -Fq 'SYNTHETIC_' "${TEST_DIR}/startup.log"; then
            fail "${mode} startup at ${level} exposed a sensitive marker"
        fi
        if [[ "${mode}" == "failed-read" ]]; then
            grep -Eq 'Failed to get (addon|app) config from Supervisor API' "${TEST_DIR}/startup.log" ||
                fail "Configuration-read error message was hidden"
        elif [[ "${mode}" == "empty-secret" ]]; then
            grep -q 'secret referenced by tunnel_token is empty' "${TEST_DIR}/startup.log" ||
                fail "Empty secret error message was hidden"
        elif [[ "${mode}" == "empty-file" ]]; then
            grep -q 'tunnel_token is empty' "${TEST_DIR}/startup.log" ||
                fail "Empty token file error message was hidden"
        else
            grep -q 'Connecting Cloudflare Tunnel' "${TEST_DIR}/startup.log" ||
                fail "Startup status message was hidden"
        fi
        if [[ "${mode}" == "remote-file" ]]; then
            grep -q 'Using the tunnel token from' "${TEST_DIR}/startup.log" ||
                fail "Token file status message was hidden"
        fi
        if [[ "${level}" == "trace" ]]; then
            grep -q 'Startup trace remains enabled.' "${TEST_DIR}/startup.log" ||
                fail "App trace messages were disabled"
        fi
        printf 'PASS: %s startup logging at %s\n' "${mode}" "${level}"
    done
done

printf 'All startup logging tests passed.\n'
