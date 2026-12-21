# shellcheck shell=bash
# Assertions and a case runner shared by the shell test suites.
#
# run_test runs each case in a subshell with errexit enabled, so mocks, globals
# and traps defined by a case end with it and cannot affect the next case.

TEST_FAILURES=0

# Prints a failure and exits the current case, or the suite outside a case.
fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

# Fails unless two strings are equal. Compare arrays with "${array[*]@Q}".
#
# Arguments:
#   $1 Expected value
#   $2 Actual value
#   $3 Description of the value for the failure message
assert_eq() {
    if [[ "$1" != "$2" ]]; then
        printf "FAIL: %s: expected '%s', got '%s'\n" "$3" "$1" "$2" >&2
        return 1
    fi
}

# Runs a case in a subshell and records whether it passed.
#
# Arguments:
#   $1 Name of the case
#   $@ Command that runs the case
run_test() {
    local name="$1" status
    shift

    # Calling the case in an `if` would disable errexit throughout its body.
    set +e
    (
        set -e
        "$@"
    )
    status=$?
    set -e

    if ((status == 0)); then
        printf 'PASS: %s\n' "${name}"
    else
        printf 'FAIL: %s (exit %s)\n' "${name}" "${status}" >&2
        TEST_FAILURES=$((TEST_FAILURES + 1))
    fi
}

# Sets CASE_DIR to a new temporary directory that is removed when the case
# ends. Call it only inside a case, because it replaces the EXIT trap.
make_case_dir() {
    CASE_DIR="$(mktemp -d)"
    trap 'rm -rf -- "${CASE_DIR}"' EXIT
}

# Prints the result of the suite and fails if any case failed.
finish_tests() {
    if ((TEST_FAILURES > 0)); then
        printf '%s test(s) failed.\n' "${TEST_FAILURES}" >&2
        exit 1
    fi
    printf 'All tests passed.\n'
}
