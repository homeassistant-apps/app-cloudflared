#!/usr/bin/env bash
# SC1091: sourced test helpers are loaded dynamically and ShellCheck cannot resolve them here.
# SC2034: TEST_CONFIG is used by the Bashio mock layer.
# SC2154: ha_url and tunnel_name are populated by validateConfigAndSetVars.
# shellcheck disable=SC1091,SC2034,SC2154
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

run_test "Bashio JSON queries" check_mock_config
run_test "v1 HTTP storage" check_config config-basic.yaml http-v1.json http://homeassistant:80
run_test "v1 HTTPS storage" check_config config-basic.yaml http-v1-ssl.json https://homeassistant:443
run_test "v2 HTTP storage" check_config config-basic.yaml http-v2.json http://homeassistant:80
run_test "v2 HTTPS storage" check_config config-basic.yaml http-v2-ssl.json https://homeassistant:443
run_test "YAML without storage" check_config config-basic.yaml '' https://homeassistant:443
run_test "defaults without storage" check_config config-default.yaml '' http://homeassistant:8123
run_test "unknown storage version" check_config config-basic.yaml http-v-1.json http://homeassistant:80
run_test "custom tunnel name" check_config config-default.yaml '' http://homeassistant:8123 my-tunnel

# The mocks are called by waitForDns.
# shellcheck disable=SC2329
check_wait_for_dns() {
    local resolvable_host="$1" wait_cycles="$2" expected_warnings="$3" expected_infos="$4"
    local sleep_count=0 warning_count=0 info_count=0

    getent() { (( sleep_count >= wait_cycles )) && [[ "$2" == "${resolvable_host}" ]]; }
    sleep() { sleep_count=$((sleep_count + 1)); SECONDS=$((SECONDS + $1)); }
    bashio::log.warning() { warning_count=$((warning_count + 1)); }
    bashio::log.info() { info_count=$((info_count + 1)); }

    waitForDns
    assert_eq "${wait_cycles}" "${sleep_count}" "wait cycles"
    assert_eq "${expected_warnings}" "${warning_count}" "warnings"
    assert_eq "${expected_infos}" "${info_count}" "info messages"
}

run_test "DNS ready" check_wait_for_dns region1.v2.argotunnel.com 0 0 0
run_test "DNS ready for API only" check_wait_for_dns api.cloudflare.com 0 0 0
run_test "DNS ready after 65s" check_wait_for_dns region1.v2.argotunnel.com 13 2 1

if [[ ${TEST_FAILURES} -ne 0 ]]; then
    printf '%s test(s) failed.\n' "${TEST_FAILURES}" >&2
    exit 1
fi

printf 'All tests passed.\n'
