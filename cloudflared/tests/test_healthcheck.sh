#!/usr/bin/env bash
# SC1091: sourced files are loaded dynamically and ShellCheck cannot resolve them here.
# SC2034: values are consumed by the sourced health check.
# SC2317, SC2329: mocks are called indirectly by the health check.
# shellcheck disable=SC1091,SC2034,SC2317,SC2329
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
HEALTHCHECK="${ROOT_DIR}/rootfs/usr/bin/healthcheck"

# shellcheck source=./bashio-mocks.sh
source "${ROOT_DIR}/tests/bashio-mocks.sh"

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

# Starts a case in a fresh state directory with the tunnel ready or not ready.
# The caller is a subshell started by run_test, so the trap and exports end with it.
setup_case() {
    CASE_DIR="$(mktemp -d)"
    trap 'rm -rf -- "${CASE_DIR}"' EXIT
    LOG_FILE="${CASE_DIR}/log"
    CURL_ARGS_FILE="${CASE_DIR}/curl-args"
    CURL_EXIT="$1"
    NOW="$(date +"%s")"
    export HEALTHCHECK_STATE_DIR="${CASE_DIR}/state"
    mkdir "${HEALTHCHECK_STATE_DIR}"
    : >"${LOG_FILE}"

    bashio::log.info() { printf 'INFO: %s\n' "$*" >>"${LOG_FILE}"; }
    bashio::log.error() { printf 'ERROR: %s\n' "$*" >>"${LOG_FILE}"; }
    curl() {
        printf '%s\n' "$*" >>"${CURL_ARGS_FILE}"
        return "${CURL_EXIT}"
    }

    # shellcheck source=../rootfs/usr/bin/healthcheck
    source "${HEALTHCHECK}"
}

# Sets how many seconds ago a state file was written.
set_age() {
    printf '%s' "$((NOW - $2))" >"${HEALTHCHECK_STATE_DIR}/$1"
}

# Runs the health check once and stores its exit code in STATUS.
run_healthcheck() {
    set +e
    ( main )
    STATUS=$?
    set -e
}

state() {
    cat "${HEALTHCHECK_STATE_DIR}/$1"
}

check_ready_at_start() {
    setup_case 0
    run_healthcheck
    assert_eq 0 "${STATUS}" "exit code"
    assert_eq "INFO: App is healthy" "$(<"${LOG_FILE}")" "log"
    assert_eq "HEALTHY" "$(state LAST_REPORTED_HEALTH_STATE)" "reported state"
    assert_eq "$(state STARTED_TIMESTAMP)" "$(state LAST_ONLINE_TIMESTAMP)" "online timestamp"
    assert_eq "--silent --fail --max-time 5 --output /dev/null http://127.0.0.1:36500/ready" \
        "$(<"${CURL_ARGS_FILE}")" "ready request"
}

check_not_ready_within_restart_timeout() {
    setup_case 22
    set_age STARTED_TIMESTAMP 3590
    run_healthcheck
    assert_eq 0 "${STATUS}" "exit code"
    assert_eq "INFO: App is healthy" "$(<"${LOG_FILE}")" "log"
}

check_never_ready_after_restart_timeout() {
    setup_case 22
    set_age STARTED_TIMESTAMP 3610
    run_healthcheck
    assert_eq 1 "${STATUS}" "exit code"
    assert_eq "ERROR: App is unhealthy: Tunnel has not connected within 3600 seconds after start" \
        "$(<"${LOG_FILE}")" "log"
    assert_eq "UNHEALTHY" "$(state LAST_REPORTED_HEALTH_STATE)" "reported state"
}

check_offline_within_offline_timeout() {
    setup_case 22
    set_age STARTED_TIMESTAMP 7200
    set_age LAST_ONLINE_TIMESTAMP 290
    run_healthcheck
    assert_eq 0 "${STATUS}" "exit code"
}

check_offline_after_offline_timeout() {
    setup_case 22
    set_age STARTED_TIMESTAMP 7200
    set_age LAST_ONLINE_TIMESTAMP 310
    run_healthcheck
    assert_eq 1 "${STATUS}" "exit code"
    assert_eq "ERROR: App is unhealthy: Tunnel has been disconnected for more than 300 seconds" \
        "$(<"${LOG_FILE}")" "log"
}

check_state_is_logged_once() {
    setup_case 22
    set_age STARTED_TIMESTAMP 100
    run_healthcheck
    run_healthcheck
    assert_eq "INFO: App is healthy" "$(<"${LOG_FILE}")" "healthy log"

    : >"${LOG_FILE}"
    set_age STARTED_TIMESTAMP 3610
    run_healthcheck
    assert_eq 1 "${STATUS}" "exit code"
    run_healthcheck
    assert_eq 1 "${STATUS}" "repeated exit code"
    assert_eq 1 "$(grep -c '^ERROR: App is unhealthy' "${LOG_FILE}")" "unhealthy log count"
}

check_recovery() {
    setup_case 0
    set_age STARTED_TIMESTAMP 7200
    set_age LAST_ONLINE_TIMESTAMP 4000
    printf 'UNHEALTHY' >"${HEALTHCHECK_STATE_DIR}/LAST_REPORTED_HEALTH_STATE"
    run_healthcheck
    assert_eq 0 "${STATUS}" "exit code"
    assert_eq "INFO: App is healthy" "$(<"${LOG_FILE}")" "log"
    assert_eq "HEALTHY" "$(state LAST_REPORTED_HEALTH_STATE)" "reported state"
    assert_eq "1" "$(( $(state LAST_ONLINE_TIMESTAMP) >= NOW ))" "online timestamp refreshed"
}

check_invalid_state_files() {
    setup_case 22
    printf 'not-a-number' >"${HEALTHCHECK_STATE_DIR}/STARTED_TIMESTAMP"
    printf '12 34' >"${HEALTHCHECK_STATE_DIR}/LAST_ONLINE_TIMESTAMP"
    run_healthcheck
    assert_eq 0 "${STATUS}" "exit code"
    assert_eq "1" "$(( $(state STARTED_TIMESTAMP) >= NOW ))" "started timestamp reset"
}

check_ready_url_matches_run_script() {
    setup_case 0
    local metrics_port
    metrics_port=$(sed -n 's/.*--metrics="*0\.0\.0\.0:\([0-9]*\)".*/\1/p' "${ROOT_DIR}/rootfs/run.sh")
    assert_eq "http://127.0.0.1:${metrics_port}/ready" "${HEALTHCHECK_READY_URL}" "ready URL"
}

run_test "tunnel ready at start" check_ready_at_start
run_test "tunnel not ready within the restart timeout" check_not_ready_within_restart_timeout
run_test "tunnel never ready after the restart timeout" check_never_ready_after_restart_timeout
run_test "tunnel offline within the offline timeout" check_offline_within_offline_timeout
run_test "tunnel offline after the offline timeout" check_offline_after_offline_timeout
run_test "state changes are logged once" check_state_is_logged_once
run_test "recovery after unhealthy" check_recovery
run_test "invalid state files are ignored" check_invalid_state_files
run_test "ready URL matches the metrics address in run.sh" check_ready_url_matches_run_script

if [[ ${TEST_FAILURES} -ne 0 ]]; then
    printf '%s test(s) failed.\n' "${TEST_FAILURES}" >&2
    exit 1
fi

printf 'All tests passed.\n'
