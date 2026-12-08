#!/usr/bin/env bash
# SC1091: sourced test helpers are loaded dynamically and ShellCheck cannot resolve them here.
# SC2034: TEST_CONFIG is used by the Bashio mock layer.
# SC2154: ha_url and tunnel_name are populated by validateConfigAndSetVars.
# SC2317: test cases override logging and command functions that are invoked indirectly.
# shellcheck disable=SC1091,SC2034,SC2154,SC2317
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

# shellcheck source=./bashio-mocks.sh
source "${ROOT_DIR}/tests/bashio-mocks.sh"
# shellcheck source=../rootfs/etc/s6-overlay/s6-rc.d/prepare/run.sh
source "${ROOT_DIR}/rootfs/etc/s6-overlay/s6-rc.d/prepare/run.sh"

TEST_FAILURES=0

assert_eq() {
    if [[ "$1" != "$2" ]]; then
        printf "FAIL: %s: expected '%s', got '%s'\n" "$3" "$1" "$2" >&2
        return 1
    fi
}

run_test() {
    local name="$1" status
    shift

    # Calling the case in an `if` would disable errexit throughout its body.
    set +e
    ( set -e; "$@" )
    status=$?
    set -e

    if [[ ${status} -eq 0 ]]; then
        printf 'PASS: %s\n' "${name}"
    else
        printf 'FAIL: %s (exit %s)\n' "${name}" "${status}" >&2
        TEST_FAILURES=$((TEST_FAILURES + 1))
    fi
}

check_config() {
    local yaml_fixture="$1" storage_fixture="$2" expected_url="$3"
    case_dir="$(mktemp -d)"
    export HOMEASSISTANT_CONFIG_FILE="${case_dir}/configuration.yaml"
    export HOMEASSISTANT_STORAGE_HTTP="${case_dir}/http"
    trap 'rm -f -- "${case_dir}/configuration.yaml" "${case_dir}/http"; rmdir -- "${case_dir}"' EXIT
    cp "${SCRIPT_DIR}/resources/${yaml_fixture}" "${HOMEASSISTANT_CONFIG_FILE}"
    if [[ -n "${storage_fixture}" ]]; then
        cp "${SCRIPT_DIR}/resources/${storage_fixture}" "${HOMEASSISTANT_STORAGE_HTTP}"
    fi

    TEST_CONFIG=([external_hostname]="example.com")
    if [[ -n "${4:-}" ]]; then
        TEST_CONFIG[tunnel_name]="$4"
    fi
    validateConfigAndSetVars
    assert_eq "${expected_url}" "${ha_url}" "Home Assistant URL"
    assert_eq "${4:-homeassistant}" "${tunnel_name}" "tunnel name"
}

check_mock_config() {
    local config hosts
    unset TEST_APP_CONFIG
    assert_eq '{}' "$(bashio::app.config)" "empty app config"
    TEST_APP_CONFIG='{"additional_hosts":[{"hostname":"one.example"},{"hostname":"two.example"}]}'
    config="$(bashio::app.config)"
    hosts="$(bashio::jq "${config}" '.additional_hosts[]')"
    assert_eq $'{"hostname":"one.example"}\n{"hostname":"two.example"}' "${hosts}" "compact JSON objects"
}

capture_startup_logs() {
    TEST_LOG_MESSAGES=()
    bashio::log.trace() { TEST_LOG_MESSAGES+=("trace: $*"); }
    bashio::log.info() { TEST_LOG_MESSAGES+=("info: $*"); }
    bashio::log.debug() { TEST_LOG_MESSAGES+=("debug: $*"); }
    bashio::log.notice() { TEST_LOG_MESSAGES+=("notice: $*"); }
    bashio::log.warning() { TEST_LOG_MESSAGES+=("warning: $*"); }
    bashio::log.error() { TEST_LOG_MESSAGES+=("error: $*"); }
}

assert_not_logged() {
    local marker="$1" message
    for message in "${TEST_LOG_MESSAGES[@]}"; do
        if [[ "${message}" == *"${marker}"* ]]; then
            printf 'FAIL: log output exposed sensitive value: %s\n' "${message}" >&2
            return 1
        fi
    done
}

test_remote_tunnel_token_is_not_logged() {
    local token="SYNTHETIC_TUNNEL_TOKEN"
    capture_startup_logs
    TEST_CONFIG=([tunnel_token]="${token}")
    TEST_APP_CONFIG="{\"tunnel_token\":\"${token}\"}"
    exec() { TEST_COMMAND_ARGS=("$@"); }

    # shellcheck source=../rootfs/run.sh
    source "${ROOT_DIR}/rootfs/run.sh"

    assert_not_logged "${token}"
    assert_eq "--token=${token}" "${TEST_COMMAND_ARGS[${#TEST_COMMAND_ARGS[@]}-1]}" "tunnel token passed to cloudflared"
}

test_additional_host_values_are_not_logged() {
    local service="http://SYNTHETIC_INTERNAL_SERVICE"
    capture_startup_logs
    TEST_TMPDIR="$(mktemp -d)"
    trap 'rm -rf -- "${TEST_TMPDIR}"' EXIT
    HOMEASSISTANT_CONFIG_FILE="${SCRIPT_DIR}/resources/config-default.yaml"
    HOMEASSISTANT_STORAGE_HTTP="${TEST_TMPDIR}/missing-http-storage"
    export HOMEASSISTANT_CONFIG_FILE HOMEASSISTANT_STORAGE_HTTP
    TEST_CONFIG=([external_hostname]="example.com" [additional_hosts]="configured")
    TEST_APP_CONFIG="{\"additional_hosts\":[{\"hostname\":\"router.example.com\",\"service\":\"${service}\"}]}"

    validateConfigAndSetVars

    assert_not_logged "${service}"
}

test_generated_credentials_are_not_logged() {
    local credential="SYNTHETIC_TUNNEL_CREDENTIAL"
    capture_startup_logs
    TEST_TMPDIR="$(mktemp -d)"
    trap 'rm -rf -- "${TEST_TMPDIR}"' EXIT
    data_path="${TEST_TMPDIR}"
    tunnel_name="homeassistant"
    CLOUDFLARED_LOG="info"
    cloudflared() {
        printf '{"TunnelID":"test-id","Secret":"%s"}\n' "${credential}" >"${data_path}/tunnel.json"
    }
    hasTunnel() { return 0; }

    createTunnel

    assert_not_logged "${credential}"
}

run_test "Bashio JSON queries" check_mock_config
run_test "remote tunnel token is not logged" test_remote_tunnel_token_is_not_logged
run_test "additional host values are not logged" test_additional_host_values_are_not_logged
run_test "generated tunnel credentials are not logged" test_generated_credentials_are_not_logged
run_test "v1 HTTP storage" check_config config-basic.yaml http-v1.json http://homeassistant:80
run_test "v1 HTTPS storage" check_config config-basic.yaml http-v1-ssl.json https://homeassistant:443
run_test "v2 HTTP storage" check_config config-basic.yaml http-v2.json http://homeassistant:80
run_test "v2 HTTPS storage" check_config config-basic.yaml http-v2-ssl.json https://homeassistant:443
run_test "YAML without storage" check_config config-basic.yaml '' https://homeassistant:443
run_test "defaults without storage" check_config config-default.yaml '' http://homeassistant:8123
run_test "unknown storage version" check_config config-basic.yaml http-v-1.json http://homeassistant:80
run_test "custom tunnel name" check_config config-default.yaml '' http://homeassistant:8123 my-tunnel

if [[ ${TEST_FAILURES} -ne 0 ]]; then
    printf '%s test(s) failed.\n' "${TEST_FAILURES}" >&2
    exit 1
fi

printf 'All tests passed.\n'
