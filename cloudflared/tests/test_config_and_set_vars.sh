#!/usr/bin/env bash
# SC1091: sourced test helpers are loaded dynamically and ShellCheck cannot resolve them here.
# SC2034: TEST_CONFIG is used by the Bashio mock layer.
# SC2154: ha_url and tunnel_name are populated by validateConfigAndSetVars.
# shellcheck disable=SC1091,SC2034,SC2154
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

# shellcheck source=./test-helpers.sh
source "${SCRIPT_DIR}/test-helpers.sh"
# shellcheck source=./bashio-mocks.sh
source "${ROOT_DIR}/tests/bashio-mocks.sh"
# Cases that need a tunnel token file point this to their own directory.
CLOUDFLARED_TUNNEL_TOKEN_FILE="/nonexistent/cloudflared-tests/tunnel_token"
# shellcheck source=../rootfs/etc/s6-overlay/s6-rc.d/prepare/run.sh
source "${ROOT_DIR}/rootfs/etc/s6-overlay/s6-rc.d/prepare/run.sh"

set_ingress_globals() {
    tunnel_uuid="tunnel-id"
    data_path="/data"
    external_hostname="$1"
    ha_url="https://homeassistant:443"
    shift
    additional_hosts=("$@")
}

check_ingress_document() {
    set_ingress_globals ha.example.com \
        '{"hostname":"router.example.com","service":"http://192.168.1.1","disableChunkedEncoding":false}' \
        '{"hostname":"nas.example.com","service":"http://192.168.1.2:5000"}'
    local config
    config=$(buildCloudflaredConfig 'http://catch.example/"quoted\path')
    assert_eq '{"tunnel":"tunnel-id","credentials-file":"/data/tunnel.json","ingress":[{"hostname":"ha.example.com","service":"https://homeassistant:443","originRequest":{"noTLSVerify":true}},{"hostname":"router.example.com","service":"http://192.168.1.1","originRequest":{"disableChunkedEncoding":false,"noTLSVerify":true}},{"hostname":"nas.example.com","service":"http://192.168.1.2:5000","originRequest":{"noTLSVerify":true}},{"service":"http://catch.example/\"quoted\\path","originRequest":{"noTLSVerify":true}}]}' \
        "$(jq -c . <<<"${config}")" "ingress document"
}

check_ingress_without_primary_hostname() {
    set_ingress_globals "" \
        '{"hostname":"one.example.com","service":"http://192.168.1.1"}' \
        '{"hostname":"two.example.com","service":"http://192.168.1.2"}'
    local config
    config=$(buildCloudflaredConfig http_status:404)
    assert_eq '[["one.example.com","http://192.168.1.1"],["two.example.com","http://192.168.1.2"],[null,"http_status:404"]]' \
        "$(jq -c '[.ingress[] | [.hostname, .service]]' <<<"${config}")" "routes"
}

check_ingress_rejects_malformed_host() {
    set_ingress_globals ha.example.com '{"hostname":'
    if buildCloudflaredConfig http_status:404 >/dev/null 2>&1; then
        fail "malformed additional host was accepted"
    fi
}

# The app config mock is called indirectly by validateConfigAndSetVars.
# shellcheck disable=SC2329
check_failed_additional_hosts_read() {
    TEST_CONFIG=([external_hostname]="example.com" [additional_hosts]="configured")
    bashio::app.config() { return 1; }
    local output status=0
    output=$(validateConfigAndSetVars 2>&1) || status=$?
    assert_eq 1 "${status}" "exit status"
    assert_eq "ERROR: Unable to read configured additional_hosts." "${output}" "error"
}

# The app config mock is called indirectly by validateConfigAndSetVars.
# shellcheck disable=SC2329
check_duplicate_hostname() {
    TEST_CONFIG=([external_hostname]="$1" [additional_hosts]="configured")
    TEST_APP_CONFIG="$2"
    local output status=0
    output=$(validateConfigAndSetVars 2>&1) || status=$?
    assert_eq 1 "${status}" "exit status"
    assert_eq "ERROR: '$3' is configured more than once. Each hostname in 'external_hostname' and 'additional_hosts' must be unique." \
        "${output}" "error"
}

# logIgnoredRoutingOptions only reads fixed option names and must not log values.
# shellcheck disable=SC2329
check_remote_ignored_routing_options() {
    TEST_CONFIG=(
        [tunnel_token]="sensitive-token"
        [external_hostname]="ha.example.com"
        [additional_hosts]="configured"
        [catch_all_service]="http://private.example"
        [use_builtin_proxy]="true"
    )
    local warnings=""
    # shellcheck disable=SC2329
    bashio::log.warning() { warnings+="$*"; }
    logIgnoredRoutingOptions
    assert_eq \
        "Ignoring local routing options because a tunnel token is set: external_hostname additional_hosts catch_all_service use_builtin_proxy. Configure these routes in Cloudflare." \
        "${warnings}" "remote routing warning"
}

# cloudflared and the certificate file checks are called indirectly by
# createCertificate.
# shellcheck disable=SC2329
check_certificate_login_failures() {
    # shellcheck disable=SC2329
    cloudflared() { return 1; }
    local output status=0
    output=$(createCertificate 2>&1) || status=$?
    assert_eq 1 "${status}" "login failure exit status"
    assert_eq "ERROR: Cloudflare login failed or was not completed. Restart the app to generate a new authorization link." "${output}" "login failure message"

    # shellcheck disable=SC2329
    cloudflared() { return 0; }
    # shellcheck disable=SC2329
    bashio::fs.file_exists() { return 1; }
    status=0
    output=$(createCertificate 2>&1) || status=$?
    assert_eq 1 "${status}" "missing certificate exit status"
    assert_eq "ERROR: Cloudflare login completed without an authorization certificate. Restart the app to generate a new authorization link." "${output}" "missing certificate message"
}

# cloudflared is called indirectly by recoverTunnel.
# shellcheck disable=SC2329
check_tunnel_credentials_recovery() {
    make_case_dir
    data_path="${CASE_DIR}"
    tunnel_name="homeassistant"
    cloudflared() {
        [[ "$*" == *" tunnel token "* ]] || return 1
        printf '{"TunnelID":"recovered-id"}\n' >"${data_path}/tunnel.json.recovered"
    }

    recoverTunnel
    assert_eq '{"TunnelID":"recovered-id"}' "$(jq -c . "${data_path}/tunnel.json")" "recovered credentials"
    [[ ! -e "${data_path}/tunnel.json.recovered" ]] || return 1

    rm -f -- "${data_path}/tunnel.json"
    cloudflared() { return 1; }
    if recoverTunnel; then
        fail "credential recovery unexpectedly succeeded"
    fi
    [[ ! -e "${data_path}/tunnel.json" && ! -e "${data_path}/tunnel.json.recovered" ]] || return 1
}

# cloudflared and sleep are called indirectly by createTunnel.
# shellcheck disable=SC2329
check_tunnel_create_lost_response() {
    make_case_dir
    data_path="${CASE_DIR}"
    tunnel_name="homeassistant"
    CLOUDFLARED_LOG=info
    local create_calls=0 created=false
    # The tunnel is created at Cloudflare, but the command reports a failure.
    cloudflared() {
        case " $* " in
            *" create homeassistant "*)
                create_calls=$((create_calls + 1))
                created=true
                return 1
                ;;
            *" tunnel token "*)
                [[ "${created}" == true ]] || return 1
                printf '{"TunnelID":"created-id"}\n' >"${data_path}/tunnel.json.recovered"
                ;;
            *" list --output=json "*) printf '[{"name":"homeassistant"}]\n' ;;
            *) return 1 ;;
        esac
    }
    sleep() { fail "unexpected retry"; }

    createTunnel
    assert_eq 1 "${create_calls}" "create attempts"
    assert_eq created-id "${tunnel_uuid}" "tunnel ID"
}

# cloudflared and sleep are called indirectly by hasTunnel.
# shellcheck disable=SC2329
check_existing_tunnel() {
    local deleted_at="$1" expected_status="$2"
    make_case_dir
    data_path="${CASE_DIR}"
    tunnel_name="homeassistant"
    printf '{"TunnelID":"old-id"}\n' >"${data_path}/tunnel.json"
    # Without --show-deleted, Cloudflare omits deleted tunnels and cloudflared prints null.
    cloudflared() {
        [[ " $* " == *" list "* && " $* " == *" --id=old-id "* ]] || return 1
        if [[ " $* " != *" --show-deleted "* && "${deleted_at}" != 0001-* ]]; then
            printf 'null\n'
            return 0
        fi
        printf '[{"id":"old-id","name":"homeassistant","deleted_at":"%s"}]\n' "${deleted_at}"
    }
    sleep() { fail "unexpected retry"; }

    local status=0
    hasTunnel || status=$?
    assert_eq "${expected_status}" "${status}" "existing tunnel status"
    if ((expected_status == 0)); then
        [[ -e "${data_path}/tunnel.json" ]] || fail "credentials of the active tunnel were removed"
    else
        [[ ! -e "${data_path}/tunnel.json" ]] || fail "credentials of the deleted tunnel were kept"
    fi
}

check_config() {
    local yaml_fixture="$1" storage_fixture="$2" expected_url="$3"
    make_case_dir
    export HOMEASSISTANT_CONFIG_FILE="${CASE_DIR}/configuration.yaml"
    export HOMEASSISTANT_STORAGE_HTTP="${CASE_DIR}/http"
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
    warnings="${warnings//"${CASE_DIR}/"/}"
    assert_eq "${expected_warnings}" "${warnings%$'\n'}" "warnings"
}

check_proxy_config() {
    local yaml_config="$1" storage_config="$2" expected_warnings="$3" output
    make_case_dir
    export HOMEASSISTANT_CONFIG_FILE="${CASE_DIR}/configuration.yaml"
    export HOMEASSISTANT_STORAGE_HTTP="${CASE_DIR}/http"
    printf '%s\n' "${yaml_config}" >"${HOMEASSISTANT_CONFIG_FILE}"
    if [[ -n "${storage_config}" ]]; then
        printf '%s\n' "${storage_config}" >"${HOMEASSISTANT_STORAGE_HTTP}"
    fi

    local -a warnings=()
    # The warning mock is called indirectly by checkHomeAssistantProxyConfig.
    # shellcheck disable=SC2329
    bashio::log.warning() { warnings+=("$*"); }
    checkHomeAssistantProxyConfig
    output="$(printf '%s\n' "${warnings[@]}")"
    assert_eq "${expected_warnings}" "${output}" "proxy warnings"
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

check_tunnel_token_storage() {
    local stored_token="$1" resolved_token="$2" expected_status="$3" expected_message="$4"
    local output status=0
    TEST_STORED_OPTIONS=$(jq -cn --arg token "${stored_token}" '{tunnel_token: $token}')
    TEST_CONFIG[tunnel_token]="${resolved_token}"
    # Called indirectly by checkTunnelTokenStorage.
    # shellcheck disable=SC2329
    bashio::log.info() { printf '%s\n' "$*"; }
    # shellcheck disable=SC2329
    bashio::log.notice() { printf '%s\n' "$*"; }
    output=$(checkTunnelTokenStorage 2>&1) || status=$?
    assert_eq "${expected_status}" "${status}" "storage check status"
    if [[ -n "${expected_message}" ]]; then
        [[ "${output}" == *"${expected_message}"* ]] ||
            { printf "FAIL: expected message '%s', got '%s'\n" "${expected_message}" "${output}" >&2; return 1; }
    fi
    if [[ -n "${resolved_token}" && "${output}" == *"${resolved_token}"* ]]; then
        printf 'FAIL: storage check exposed the resolved token\n' >&2
        return 1
    fi
}

check_local_tunnel_token_storage() {
    local output
    TEST_STORED_OPTIONS='{}'
    unset 'TEST_CONFIG[tunnel_token]'
    output=$(checkTunnelTokenStorage 2>&1)
    assert_eq "" "${output}" "local tunnel output"
}

check_tunnel_token_storage_read_failure() {
    unset TEST_STORED_OPTIONS
    local output status=0
    output=$(checkTunnelTokenStorage 2>&1) || status=$?
    assert_eq 1 "${status}" "storage read failure status"
    [[ "${output}" == *"Unable to inspect the stored tunnel_token option."* ]] ||
        { printf 'FAIL: storage read failure was not reported\n' >&2; return 1; }
}

# Creates CLOUDFLARED_TUNNEL_TOKEN_FILE in a new case directory.
#
# Arguments:
#   $1 absent, valid, padded, empty, blank, command, two-lines, directory,
#      broken-symlink, extension or backup
setup_tunnel_token_file() {
    make_case_dir
    CLOUDFLARED_TUNNEL_TOKEN_FILE="${CASE_DIR}/tunnel_token"
    local file="${CLOUDFLARED_TUNNEL_TOKEN_FILE}"
    case "$1" in
        absent) ;;
        valid) printf 'SYNTHETIC_TUNNEL_TOKEN' >"${file}" ;;
        padded) printf '\n  SYNTHETIC_TUNNEL_TOKEN \r\n\n' >"${file}" ;;
        empty) : >"${file}" ;;
        blank) printf ' \n\t\n' >"${file}" ;;
        command) printf 'cloudflared service install SYNTHETIC_TUNNEL_TOKEN\n' >"${file}" ;;
        two-lines) printf 'SYNTHETIC_TUNNEL_TOKEN\nSYNTHETIC_TUNNEL_TOKEN\n' >"${file}" ;;
        directory) mkdir "${file}" ;;
        broken-symlink) ln -s "${CASE_DIR}/missing" "${file}" ;;
        extension) printf 'SYNTHETIC_TUNNEL_TOKEN' >"${file}.txt" ;;
        backup) printf 'SYNTHETIC_TUNNEL_TOKEN' >"${file}.bak" ;;
        *) fail "Unknown token file setup $1" ;;
    esac
}

# The log mocks are called indirectly by checkTunnelTokenStorage.
#
# Arguments:
#   $1 Token file setup, see setup_tunnel_token_file
#   $2 Expected exit status
#   $3 Expected message, or empty for no output
# shellcheck disable=SC2329
check_tunnel_token_file() {
    local expected_status="$2" expected_message="$3"
    local output status=0
    setup_tunnel_token_file "$1"
    TEST_STORED_OPTIONS='{}'
    unset 'TEST_CONFIG[tunnel_token]'
    bashio::log.info() { printf '%s\n' "$*"; }
    bashio::log.warning() { printf '%s\n' "$*"; }
    output=$(checkTunnelTokenStorage 2>&1) || status=$?
    assert_eq "${expected_status}" "${status}" "token file check status"
    if [[ -z "${expected_message}" ]]; then
        assert_eq "" "${output}" "token file check output"
    elif [[ "${output}" != *"${expected_message}"* ]]; then
        fail "expected message '${expected_message}', got '${output}'"
    fi
    [[ "${output}" != *SYNTHETIC_* ]] || fail "token file check exposed the token"
}

# An option keeps working when a token file exists, even an unusable one.
#
# Arguments:
#   $1 Stored tunnel_token option
# shellcheck disable=SC2329
check_tunnel_token_option_overrides_file() {
    local output status=0
    setup_tunnel_token_file empty
    TEST_STORED_OPTIONS=$(jq -cn --arg token "$1" '{tunnel_token: $token}')
    TEST_CONFIG[tunnel_token]="SYNTHETIC_OPTION_TOKEN"
    bashio::log.info() { printf '%s\n' "$*"; }
    bashio::log.notice() { printf '%s\n' "$*"; }
    bashio::log.warning() { printf '%s\n' "$*"; }
    output=$(checkTunnelTokenStorage 2>&1) || status=$?
    assert_eq 0 "${status}" "option with token file status"
    [[ "${output}" == *"Ignoring ${CLOUDFLARED_TUNNEL_TOKEN_FILE} because the tunnel_token option is set."* ]] ||
        fail "ignored token file was not reported: '${output}'"
    [[ "${output}" != *SYNTHETIC_* ]] || fail "storage check exposed the token"
    assert_eq option "$(getTunnelTokenSource)" "token source"
}

# Arguments:
#   $1 tunnel_token option value, or empty
#   $2 Token file setup, see setup_tunnel_token_file
#   $3 Expected source: option, file or empty for a locally managed tunnel
check_tunnel_token_source() {
    setup_tunnel_token_file "$2"
    TEST_CONFIG[tunnel_token]="$1"
    assert_eq "$3" "$(getTunnelTokenSource)" "token source"
}

# Mocks in this case are called indirectly by runWithRetry.
# shellcheck disable=SC2329
check_retry_exhaustion() {
    local calls=0
    local -a delays=() warnings=()
    sleep() { delays+=("$1"); }
    bashio::log.warning() { warnings+=("$*"); }
    always_fail() { calls=$((calls + 1)); return 1; }

    if runWithRetry "reach Cloudflare" always_fail; then
        fail "exhausted retries returned success"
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

    runWithRetry "reach Cloudflare" fail_twice
    assert_eq 3 "${calls}" "attempts"
    assert_eq "2 4" "${delays[*]}" "backoff delays"
}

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

# The mocks are called indirectly by checkConnectivity.
# shellcheck disable=SC2329
check_connectivity() {
    local blocked_protocol="$1" expected_warnings="$2"
    local -a warnings=()
    nc() {
        local protocol=TCP
        [[ " $* " != *" -u "* ]] || protocol=UDP
        [[ "${protocol}" != "${blocked_protocol}" ]]
    }
    bashio::log.warning() { warnings+=("$*"); }

    checkConnectivity
    assert_eq "${expected_warnings}" "$(printf '%s\n' "${warnings[@]}")" "warnings"
}

# cloudflared is called indirectly by createDNS.
# shellcheck disable=SC2329
check_create_dns() {
    local -a routed_hostnames=()
    cloudflared() { routed_hostnames+=("${*: -1}"); }
    set_ingress_globals "$1" \
        '{"hostname":"router.example.com","service":"http://192.168.1.1"}' \
        '{"hostname":"nas.example.com","service":"http://192.168.1.2"}'
    CLOUDFLARED_LOG=info

    createDNS
    assert_eq "$2" "${routed_hostnames[*]}" "routed hostnames"
}

run_test "Bashio JSON queries" check_mock_config
run_test "local tunnel token storage" check_local_tunnel_token_storage
run_test "plain-text tunnel token notice" check_tunnel_token_storage "plaintext-token" "plaintext-token" 0 "stored in plain text"
run_test "secret tunnel token accepted" check_tunnel_token_storage "!secret cloudflared_tunnel_token" "resolved-secret-token" 0 "Using tunnel_token from Home Assistant secrets"
run_test "empty tunnel secret rejected" check_tunnel_token_storage "!secret cloudflared_tunnel_token" "" 1 "secret referenced by tunnel_token is empty"
run_test "malformed tunnel secret reference rejected" check_tunnel_token_storage "!secretfoo" "!secretfoo" 1 "not a secret reference"
run_test "tunnel token storage read failure" check_tunnel_token_storage_read_failure
run_test "no tunnel token file" check_tunnel_token_file absent 0 ""
run_test "tunnel token file accepted" check_tunnel_token_file valid 0 "Using the tunnel token from"
run_test "tunnel token file whitespace trimmed" check_tunnel_token_file padded 0 "Using the tunnel token from"
run_test "empty tunnel token file rejected" check_tunnel_token_file empty 1 "tunnel_token is empty"
run_test "blank tunnel token file rejected" check_tunnel_token_file blank 1 "tunnel_token is empty"
run_test "pasted install command rejected" check_tunnel_token_file command 1 "must contain only the tunnel token"
run_test "multi-line tunnel token file rejected" check_tunnel_token_file two-lines 1 "must contain only the tunnel token"
run_test "tunnel token directory rejected" check_tunnel_token_file directory 1 "is not a readable file"
run_test "broken tunnel token symlink rejected" check_tunnel_token_file broken-symlink 1 "is not a readable file"
run_test "tunnel token file extension rejected" check_tunnel_token_file extension 1 "Rename the file to tunnel_token, without the .txt extension"
run_test "tunnel token backup file ignored" check_tunnel_token_file backup 0 ""
run_test "plain-text option overrides token file" check_tunnel_token_option_overrides_file "SYNTHETIC_OPTION_TOKEN"
run_test "secret option overrides token file" check_tunnel_token_option_overrides_file "!secret cloudflared_tunnel_token"
run_test "token source without token" check_tunnel_token_source "" absent ""
run_test "token source from option" check_tunnel_token_source "SYNTHETIC_TUNNEL_TOKEN" absent option
run_test "token source from file" check_tunnel_token_source "" valid file
run_test "token source prefers option" check_tunnel_token_source "SYNTHETIC_TUNNEL_TOKEN" valid option
run_test "token source keeps broken symlink" check_tunnel_token_source "" broken-symlink file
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
run_test "ingress document" check_ingress_document
run_test "ingress without primary hostname" check_ingress_without_primary_hostname
run_test "malformed additional host" check_ingress_rejects_malformed_host
run_test "failed additional_hosts read" check_failed_additional_hosts_read
run_test "additional host duplicates external_hostname" check_duplicate_hostname ha.example.com \
    '{"additional_hosts":[{"hostname":"ha.example.com","service":"http://192.168.1.1"}]}' ha.example.com
run_test "duplicate additional hosts" check_duplicate_hostname '' \
    '{"additional_hosts":[{"hostname":"nas.example.com","service":"http://192.168.1.1"},{"hostname":"nas.example.com","service":"http://192.168.1.2"}]}' nas.example.com
run_test "list ignored remote routing options" check_remote_ignored_routing_options
run_test "report Cloudflare login failures" check_certificate_login_failures
run_test "recover existing tunnel credentials" check_tunnel_credentials_recovery
run_test "tunnel created despite failed create" check_tunnel_create_lost_response
run_test "existing tunnel kept" check_existing_tunnel 0001-01-01T00:00:00Z 0
run_test "deleted tunnel credentials discarded" check_existing_tunnel 2026-12-28T10:00:00Z 1
run_test "valid YAML proxy settings" check_proxy_config \
    $'http:\n  use_x_forwarded_for: true\n  trusted_proxies:\n    - 172.30.33.0/24\n    - fd0c:ac1e:2100::/48' '' ''
run_test "missing YAML proxy settings" check_proxy_config \
    'http: {}' '' \
    $'Home Assistant is not configured to trust reverse proxies. Enable Trust X-Forwarded-For under HTTP server settings; see https://github.com/homeassistant-apps/app-cloudflared/blob/main/cloudflared/DOCS.md#http-server\nHome Assistant may reject Cloudflared requests. Add 172.30.33.0/24 fd0c:ac1e:2100::/48 under HTTP server > Trusted proxies; see https://github.com/homeassistant-apps/app-cloudflared/blob/main/cloudflared/DOCS.md#http-server'
run_test "storage proxy settings override YAML" check_proxy_config \
    'http: {}' \
    '{"version":2,"data":{"stable":{"use_x_forwarded_for":true,"trusted_proxies":["172.30.33.0/24","fd0c:ac1e:2100::/48"]}}}' ''
run_test "missing IPv6 trusted proxy" check_proxy_config \
    $'http:\n  use_x_forwarded_for: true\n  trusted_proxies:\n    - 172.30.33.0/24' '' \
    'Home Assistant may reject Cloudflared requests. Add fd0c:ac1e:2100::/48 under HTTP server > Trusted proxies; see https://github.com/homeassistant-apps/app-cloudflared/blob/main/cloudflared/DOCS.md#http-server'
run_test "trusted proxy networks containing the app networks" check_proxy_config \
    $'http:\n  use_x_forwarded_for: true\n  trusted_proxies:\n    - 172.16.0.0/12\n    - FD0C:AC1E::/32' '' ''
run_test "trusted proxies inside the app networks" check_proxy_config \
    $'http:\n  use_x_forwarded_for: true\n  trusted_proxies:\n    - 172.30.33.1\n    - 172.30.33.0/25\n    - fd0c:ac1e:2100:1::/64\n    - not-a-network' '' \
    'Home Assistant may reject Cloudflared requests. Add 172.30.33.0/24 fd0c:ac1e:2100::/48 under HTTP server > Trusted proxies; see https://github.com/homeassistant-apps/app-cloudflared/blob/main/cloudflared/DOCS.md#http-server'
run_test "single trusted proxy network" check_proxy_config \
    $'http:\n  use_x_forwarded_for: true\n  trusted_proxies: 172.30.0.0/16' '' \
    'Home Assistant may reject Cloudflared requests. Add fd0c:ac1e:2100::/48 under HTTP server > Trusted proxies; see https://github.com/homeassistant-apps/app-cloudflared/blob/main/cloudflared/DOCS.md#http-server'
run_test "storage without proxy settings uses YAML" check_proxy_config \
    $'http:\n  use_x_forwarded_for: true\n  trusted_proxies:\n    - 172.30.33.0/24' '{"version":2,"data":{}}' \
    'Home Assistant may reject Cloudflared requests. Add fd0c:ac1e:2100::/48 under HTTP server > Trusted proxies; see https://github.com/homeassistant-apps/app-cloudflared/blob/main/cloudflared/DOCS.md#http-server'
run_test "included YAML proxy settings are not checked" check_proxy_config \
    'http: !include http.yaml' '' ''
run_test "DNS routes for all hostnames" check_create_dns ha.example.com \
    "ha.example.com router.example.com nas.example.com"
run_test "DNS routes without external_hostname" check_create_dns "" \
    "router.example.com nas.example.com"
run_test "all Cloudflare endpoints reachable" check_connectivity "" ""
run_test "Cloudflare UDP endpoints blocked" check_connectivity UDP \
    $'region1.v2.argotunnel.com UDP port 7844 not reachable\nregion2.v2.argotunnel.com UDP port 7844 not reachable\nSome necessary services may not be reachable from your host.\nPlease review lines above and check your firewall/router settings.'

run_test "DNS ready" check_wait_for_dns region1.v2.argotunnel.com 0 0 0
run_test "DNS ready for API only" check_wait_for_dns api.cloudflare.com 0 0 0
run_test "DNS ready after 65s" check_wait_for_dns region1.v2.argotunnel.com 13 2 1

finish_tests
