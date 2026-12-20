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

# The warning mock is called indirectly by validateConfigAndSetVars.
# shellcheck disable=SC2329
check_config_warnings() {
    local expected_warnings="$1" warnings=""
    shift
    bashio::log.warning() { warnings+="$*"$'\n'; }
    check_config "$@"
    # Paths are relative to the temporary case directory.
    warnings="${warnings//"${case_dir}/"/}"
    assert_eq "${expected_warnings}" "${warnings%$'\n'}" "warnings"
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

# Mocks in this case are called indirectly by runWithRetry.
# shellcheck disable=SC2329
check_retry_exhaustion() {
    local calls=0
    local -a delays=() warnings=()
    sleep() { delays+=("$1"); }
    bashio::log.warning() { warnings+=("$*"); }
    always_fail() { calls=$((calls + 1)); return 1; }

    if runWithRetry 4 2 "reach Cloudflare" always_fail; then
        printf 'FAIL: exhausted retries returned success\n' >&2
        return 1
    fi
    assert_eq 4 "${calls}" "attempts"
    assert_eq "2 4 8" "${delays[*]}" "backoff delays"
    assert_eq 4 "${#warnings[@]}" "warning count"
    assert_eq "Failed to reach Cloudflare (Attempt 4/4). No attempts remain." "${warnings[3]}" "final warning"
}

# Mocks in this case are called indirectly by runWithRetry.
# shellcheck disable=SC2329
check_retry_transient_failure() {
    local calls=0
    local -a delays=()
    sleep() { delays+=("$1"); }
    fail_twice() { calls=$((calls + 1)); ((calls > 2)); }

    runWithRetry 4 2 "reach Cloudflare" fail_twice
    assert_eq 3 "${calls}" "attempts"
    assert_eq "2 4" "${delays[*]}" "backoff delays"
}

run_test "Bashio JSON queries" check_mock_config
run_test "retry exhaustion skips final backoff" check_retry_exhaustion
run_test "retry succeeds after transient failures" check_retry_transient_failure
run_test "v1 HTTP storage" check_config config-basic.yaml http-v1.json http://homeassistant:80
run_test "v1 HTTPS storage" check_config config-basic.yaml http-v1-ssl.json https://homeassistant:443
run_test "v2 HTTP storage" check_config config-basic.yaml http-v2.json http://homeassistant:80
run_test "v2 HTTPS storage" check_config config-basic.yaml http-v2-ssl.json https://homeassistant:443
run_test "YAML without storage" check_config config-basic.yaml '' https://homeassistant:443
run_test "defaults without storage" check_config config-default.yaml '' http://homeassistant:8123
run_test "unknown storage version" check_config config-basic.yaml http-v-1.json http://homeassistant:80
run_test "v3 HTTPS storage" check_config_warnings '' config-default.yaml http-v3-ssl.json https://homeassistant:443
run_test "storage settings without TLS override YAML" check_config config-basic.yaml http-v2-port-only.json http://homeassistant:80
run_test "missing storage settings use YAML" check_config_warnings '' config-basic.yaml http-v2-no-settings.json https://homeassistant:443
# Invalid fixtures use .txt so repository JSON and YAML linters skip them.
run_test "malformed storage uses YAML" check_config_warnings \
    'Unable to parse Home Assistant HTTP storage at http, falling back to configuration.yaml' \
    config-basic.yaml http-malformed.txt https://homeassistant:443
run_test "complete storage skips YAML" check_config_warnings '' config-invalid.txt http-v2.json http://homeassistant:80
run_test "null YAML TLS values" check_config config-null-tls.yaml '' http://homeassistant:8443
run_test "custom tunnel name" check_config config-default.yaml '' http://homeassistant:8123 my-tunnel

if [[ ${TEST_FAILURES} -ne 0 ]]; then
    printf '%s test(s) failed.\n' "${TEST_FAILURES}" >&2
    exit 1
fi

printf 'All tests passed.\n'
