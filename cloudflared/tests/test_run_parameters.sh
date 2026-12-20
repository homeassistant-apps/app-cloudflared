#!/usr/bin/env bash
# SC1091: test helpers and startup scripts are sourced dynamically.
# SC2034: globals are consumed by the sourced startup scripts and mocks.
# SC2154: TEST_CONFIG is an associative array declared in the sourced mocks.
# SC2317: mocks are called indirectly by the startup scripts.
# shellcheck disable=SC1091,SC2034,SC2154,SC2317
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=cloudflared/tests/bashio-mocks.sh
source "${SCRIPT_DIR}/bashio-mocks.sh"
source "${ROOT_DIR}/rootfs/etc/s6-overlay/s6-rc.d/prepare/run.sh"

TEST_DIR="$(mktemp -d)"
trap 'rm -f -- "${TEST_DIR}/--label=globbed" "${TEST_DIR}/errors.log" "${TEST_DIR}/command-called"; rmdir -- "${TEST_DIR}"' EXIT
: >"${TEST_DIR}/--label=globbed"
cd "${TEST_DIR}"

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

exec() {
    COMMAND_ARGS=("$@")
    : >"${TEST_DIR}/command-called"
}

assert_command_args() {
    local -a expected=("$@")
    local index
    [[ ${#expected[@]} -eq ${#COMMAND_ARGS[@]} ]] ||
        fail "Expected ${#expected[@]} arguments, got ${#COMMAND_ARGS[@]}"
    for ((index = 0; index < ${#expected[@]}; index++)); do
        [[ "${expected[index]}" == "${COMMAND_ARGS[index]}" ]] ||
            fail "Argument ${index} was changed"
    done
}

for mode in remote local; do
    for list in populated empty omitted; do
        (
            TEST_CONFIG=([tunnel_name]="homeassistant")
            expected=(cloudflared tunnel --no-autoupdate --metrics=0.0.0.0:36500)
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

            if [[ "${mode}" == "remote" ]]; then
                TEST_CONFIG[tunnel_token]="SYNTHETIC_TUNNEL_TOKEN"
                expected+=(run --token=SYNTHETIC_TUNNEL_TOKEN)
            else
                expected+=(--origincert=/data/cert.pem --config=/tmp/config.json run homeassistant)
            fi

            source "${ROOT_DIR}/rootfs/run.sh"
            assert_command_args "${expected[@]}"
            printf 'PASS: %s launch with %s run parameters\n' "${mode}" "${list}"
        )
    done
done

(
    TEST_APP_CONFIG='{"run_parameters":["--loglevel=warning","--label=home assistant","--loglevel=debug","--label=home --loglevel=error"]}'
    TEST_CONFIG[run_parameters]=$(jq -r '.run_parameters[]' <<<"${TEST_APP_CONFIG}")
    setCloudflaredLogLevel
    [[ "${CLOUDFLARED_LOG}" == "debug" ]] || fail "Prepare parsed a log level from inside a label"

    TEST_APP_CONFIG='{}'
    unset 'TEST_CONFIG[run_parameters]'
    setCloudflaredLogLevel
    [[ "${CLOUDFLARED_LOG}" == "info" ]] || fail "Missing parameters did not restore the default log level"
    printf 'PASS: prepare parses whole arguments and restores the default\n'
)

rm -f -- "${TEST_DIR}/command-called"
for consumer in launcher prepare; do
    for failure in config-read invalid-json invalid-array invalid-item nul; do
        (
            TEST_CONFIG=([run_parameters]="configured" [tunnel_token]="SYNTHETIC_TUNNEL_TOKEN")
            case "${failure}" in
                config-read)
                    TEST_APP_CONFIG='{"run_parameters":["--label=valid"]}'
                    # Called indirectly by readRunParameters.
                    # shellcheck disable=SC2329
                    bashio::app.config() { printf '%s' "${TEST_APP_CONFIG}"; return 42; }
                    ;;
                invalid-json) TEST_APP_CONFIG='{"run_parameters":[' ;;
                invalid-array) TEST_APP_CONFIG='{"run_parameters":"--label=not-a-list"}' ;;
                invalid-item) TEST_APP_CONFIG='{"run_parameters":["--label=valid",42]}' ;;
                nul) TEST_APP_CONFIG='{"run_parameters":["--label=invalid\u0000value"]}' ;;
            esac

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
            printf 'PASS: %s rejects %s\n' "${consumer}" "${failure}"
        )
    done
done

printf 'All run parameter tests passed.\n'
