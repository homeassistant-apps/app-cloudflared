#!/usr/bin/env bash
# SC1091: test helpers and startup scripts are sourced dynamically.
# SC2034: globals are consumed by the sourced startup scripts and mocks.
# SC2154: TEST_CONFIG is an associative array declared in the sourced mocks.
# SC2317, SC2329: mocks are called indirectly by the startup scripts.
# shellcheck disable=SC1091,SC2034,SC2154,SC2317,SC2329
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=./test-helpers.sh
source "${SCRIPT_DIR}/test-helpers.sh"
# shellcheck source=./bashio-mocks.sh
source "${SCRIPT_DIR}/bashio-mocks.sh"
source "${ROOT_DIR}/rootfs/etc/s6-overlay/s6-rc.d/prepare/run.sh"

# A file matching the glob in the populated run parameters proves that they are
# passed on without pathname expansion.
TEST_DIR="$(mktemp -d)"
trap 'rm -rf -- "${TEST_DIR}"' EXIT
: >"${TEST_DIR}/--label=globbed"
cd "${TEST_DIR}"
CLOUDFLARED_TUNNEL_TOKEN_FILE="${TEST_DIR}/tunnel_token"

# Records the command that run.sh would start instead of replacing the shell.
exec() {
    COMMAND_ARGS=("$@")
    : >"${TEST_DIR}/command-called"
}

# Arguments:
#   $1 remote (tunnel_token option), file (token file), option-and-file or local
#   $2 populated, empty or omitted run_parameters
check_launch() {
    local mode="$1" list="$2"
    local -a parameters=() expected=(cloudflared tunnel --no-autoupdate --metrics=0.0.0.0:36500)
    # cloudflared would prefer these over the chosen configuration
    export TUNNEL_TOKEN="STALE_TUNNEL_TOKEN" TUNNEL_TOKEN_FILE="/stale/tunnel_token"
    rm -f -- "${CLOUDFLARED_TUNNEL_TOKEN_FILE}"
    case "${list}" in
        populated)
            parameters=(
                "--label=home assistant"
                --loglevel=debug
                '--label=glob*'
                "--tag=literal \$HOME"
                $'--label=line one\nline two'
                '--label=trailing '
            )
            TEST_APP_CONFIG=$(jq -cn --args '{run_parameters: $ARGS.positional}' -- "${parameters[@]}")
            TEST_CONFIG[run_parameters]=$(jq -r '.run_parameters[]' <<<"${TEST_APP_CONFIG}")
            TEST_CONFIG[post_quantum]="true"
            expected+=(--post-quantum "${parameters[@]}")
            ;;
        empty) TEST_APP_CONFIG='{"run_parameters":[]}' ;;
        omitted) TEST_APP_CONFIG='{}' ;;
    esac

    case "${mode}" in
        remote | option-and-file)
            TEST_CONFIG[tunnel_token]="SYNTHETIC_TUNNEL_TOKEN"
            expected+=(run)
            ;;
        file) expected+=(run "--token-file=${CLOUDFLARED_TUNNEL_TOKEN_FILE}") ;;
        local) expected+=(--origincert=/data/cert.pem --config=/tmp/config.json run) ;;
    esac
    if [[ "${mode}" == *file ]]; then
        printf 'SYNTHETIC_FILE_TOKEN' >"${CLOUDFLARED_TUNNEL_TOKEN_FILE}"
    fi

    source "${ROOT_DIR}/rootfs/run.sh"
    assert_eq "${expected[*]@Q}" "${COMMAND_ARGS[*]@Q}" "launch arguments"
    case "${mode}" in
        remote | option-and-file)
            assert_eq "SYNTHETIC_TUNNEL_TOKEN" "${TUNNEL_TOKEN:-}" "remote token environment"
            ;;
        *) assert_eq "unset" "${TUNNEL_TOKEN-unset}" "${mode} token environment" ;;
    esac
    [[ ! -v TUNNEL_TOKEN_FILE ]] || fail "TUNNEL_TOKEN_FILE was passed to cloudflared"
}

check_prepare_log_level() {
    TEST_APP_CONFIG='{"run_parameters":["--loglevel=warning","--label=home assistant","--loglevel=debug","--label=home --loglevel=error"]}'
    TEST_CONFIG[run_parameters]=$(jq -r '.run_parameters[]' <<<"${TEST_APP_CONFIG}")
    setCloudflaredLogLevel
    assert_eq debug "${CLOUDFLARED_LOG}" "log level from whole arguments"

    TEST_APP_CONFIG='{}'
    unset 'TEST_CONFIG[run_parameters]'
    setCloudflaredLogLevel
    assert_eq info "${CLOUDFLARED_LOG}" "default log level"
}

# Arguments:
#   $1 launcher (run.sh) or prepare (setCloudflaredLogLevel)
#   $2 How reading run_parameters fails
check_invalid_run_parameters() {
    local consumer="$1" failure="$2"
    TEST_CONFIG=([run_parameters]="configured" [tunnel_token]="SYNTHETIC_TUNNEL_TOKEN")
    case "${failure}" in
        config-read)
            TEST_APP_CONFIG='{"run_parameters":["--label=valid"]}'
            bashio::app.config() { printf '%s' "${TEST_APP_CONFIG}"; return 42; }
            ;;
        invalid-json) TEST_APP_CONFIG='{"run_parameters":[' ;;
        invalid-array) TEST_APP_CONFIG='{"run_parameters":"--label=not-a-list"}' ;;
        invalid-item) TEST_APP_CONFIG='{"run_parameters":["--label=valid",42]}' ;;
        nul) TEST_APP_CONFIG='{"run_parameters":["--label=invalid\u0000value"]}' ;;
    esac

    rm -f -- "${TEST_DIR}/command-called"
    if (
        if [[ "${consumer}" == "launcher" ]]; then
            source "${ROOT_DIR}/rootfs/run.sh"
        else
            setCloudflaredLogLevel
        fi
    ) >"${TEST_DIR}/errors.log" 2>&1; then
        fail "${consumer} accepted ${failure}"
    fi
    [[ ! -e "${TEST_DIR}/command-called" ]] || fail "Launched cloudflared after ${failure}"
    grep -q 'Unable to .*run_parameters' "${TEST_DIR}/errors.log" ||
        fail "${consumer} did not report ${failure}"
}

for mode in remote file option-and-file local; do
    for list in populated empty omitted; do
        run_test "${mode} launch with ${list} run parameters" check_launch "${mode}" "${list}"
    done
done
run_test "prepare parses whole arguments and restores the default" check_prepare_log_level
for consumer in launcher prepare; do
    for failure in config-read invalid-json invalid-array invalid-item nul; do
        run_test "${consumer} rejects ${failure}" check_invalid_run_parameters "${consumer}" "${failure}"
    done
done

finish_tests
