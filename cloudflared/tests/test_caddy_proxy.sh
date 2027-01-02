#!/usr/bin/env bash
# Runs inside the app image: the real prepare script and Caddy, with the
# Supervisor and Cloudflare faked. Use a fresh container, it writes to /etc.
# SC1091: sourced files are loaded dynamically.
# SC2034: globals are read by Bashio and the sourced scripts.
# SC2317: mocks are called indirectly.
# shellcheck disable=SC1091,SC2034,SC2317
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
CACHE_DIR="$(mktemp -d)"
CA=/data/caddy/pki/authorities/local/root.crt

source "${SCRIPT_DIR}/test-helpers.sh"
source /usr/lib/bashio/bashio.sh
source "${ROOT_DIR}/rootfs/etc/s6-overlay/s6-rc.d/prepare/run.sh"

builtin exec {LOG_FD}>&1
HOMEASSISTANT_CONFIG_FILE="${SCRIPT_DIR}/resources/config-default.yaml"
HOMEASSISTANT_STORAGE_HTTP=/nonexistent

# One backend stands in for Home Assistant and the additional hosts
BACKEND=http://127.0.0.1:8123
HOSTS='"external_hostname":"ha.example.com","additional_hosts":[
    {"hostname":"public.example.com","service":"'"${BACKEND}"'"},
    {"hostname":"internal.example.com","service":"'"${BACKEND}"'","internalOnly":true},
    {"hostname":"tls.example.com","service":"https://127.0.0.1:5443"},
    {"hostname":"ssh.example.com","service":"ssh://nas:22"},
    {"hostname":"ws.example.com","service":"ws://nas:80"},
    {"hostname":"vault.example.com","service":"ssh://nas:22","internalOnly":true}]'

curl() {
    local arg
    for arg in "$@"; do
        case "${arg}" in
            */addons/self/info*)
                printf '{"result":"ok","data":{"options":%s,"network":{"443/tcp":%s}}}\n200' "${TEST_OPTIONS}" "${HTTPS_PORT:-8443}"
                return
                ;;
            */addons/self/options/config*)
                printf '{"result":"ok","data":%s}\n200' "${TEST_OPTIONS}"
                return
                ;;
        esac
    done
    command curl "$@"
}

cloudflared() {
    case " $* " in
        *" ingress validate "*) command cloudflared "$@" ;;
        *" list --output=json "*) printf '[{"name":"homeassistant"}]\n' ;;
        *" route dns "*)
            printf '%s\n' "${*: -1}" >>/tmp/dns
            [[ ! -f /dev/shm/start-caddy ]] || touch /tmp/caddy-before-dns
            ;;
        *) fail "Unexpected cloudflared invocation" ;;
    esac
}

# With OFFLINE set, DNS fails until the first wait
getent() { [[ -z "${OFFLINE:-}" || -f /tmp/online ]]; }
sleep() {
    [[ ! -f /dev/shm/start-caddy ]] || touch /tmp/caddy-while-offline
    touch /tmp/online
}

prepare() {
    local status
    TEST_OPTIONS="$1"
    rm -rf -- "${CACHE_DIR:?}"/* /tmp/config.json /tmp/dns /tmp/online /tmp/caddy-* /dev/shm/start-caddy
    set +e
    (
        set -e
        main
    ) >/tmp/prepare.log 2>&1
    status=$?
    set -e
    if ((status != 0)); then
        cat /tmp/prepare.log >&2
        fail "prepare exited with ${status}"
    fi
}

# Caddy issues certificates just after it starts, so retry until it can answer
status() {
    command curl --silent --output /dev/null --write-out '%{http_code}' --max-time 5 --cacert "${CA}" \
        --retry 10 --retry-delay 1 --retry-all-errors "$@" || true
}

# cloudflared connects over loopback, LAN clients do not
assert_from_tunnel() {
    local family
    for family in -4 -6; do
        assert_eq "$2" "$(status "${family}" -H "Host: $1" https://caddy.localhost/)" "$1 from Cloudflare (IPv${family#-})"
    done
}

routes() {
    jq -r '[.ingress[] | select(.hostname) | "\(.hostname)=\(.service)"] | join(" ")' /tmp/config.json
}

# The rule that cloudflared itself picks for a hostname
rule_for() {
    command cloudflared tunnel --config /tmp/config.json ingress rule "https://$1" |
        sed -n 's/^[[:space:]]*service: //p'
}

assert_from_lan() {
    assert_eq "$2" "$(status --resolve "$1:443:$(hostname -i | awk '{print $1}')" "https://$1/")" "$1 from the LAN"
}

# What a backend gets for a request that arrives with these headers
headers_seen() {
    command curl --silent --cacert "${CA}" -H "Host: $1" -H "CF-Connecting-IP: 203.0.113.7" \
        -H "X-Forwarded-Prefix: /prefix" -H "X-Ingress-Path: /ingress" \
        -H "Cf-Access-Authenticated-User-Email: someone@example.com" https://caddy.localhost/
}

caddy_enabled() {
    local marker=/etc/s6-overlay/user-bundles.d/user/contents.d/caddy
    rm -f "${marker}"
    # A new process, as s6 runs it, so it cannot borrow functions from this shell
    (export -f curl && export TEST_OPTIONS CACHE_DIR && bashio "${ROOT_DIR}/rootfs/etc/s6-overlay/s6-rc.d/caddy/condition_caddy.sh")
    [[ -e "${marker}" ]] && echo yes || echo no
}

check_proxy_on() {
    prepare "{${HOSTS},\"use_builtin_proxy\":true}"

    caddy respond --listen 127.0.0.1:8123 \
        --body '{http.request.header.X-Forwarded-For}|{http.request.header.X-Forwarded-Prefix}{http.request.header.X-Ingress-Path}|{http.request.header.Cf-Access-Authenticated-User-Email}' \
        >/tmp/backend.log 2>&1 &
    local backend=$!
    printf '\nhttps://127.0.0.1:5443, https://tls.example.com:5443 {\n\ttls internal\n\trespond "{http.request.host}"\n}\n' \
        >>/etc/caddy/Caddyfile
    XDG_DATA_HOME=/data caddy start --config /etc/caddy/Caddyfile >/tmp/caddy.log 2>&1

    assert_from_tunnel ha.example.com 200
    assert_from_tunnel public.example.com 200
    assert_from_tunnel internal.example.com 403
    assert_eq http_status:403 "$(rule_for internal.example.com.)" "internal host rule with a trailing dot"
    assert_from_lan ha.example.com 200
    assert_from_lan internal.example.com 200
    assert_eq "203.0.113.7||someone@example.com" "$(headers_seen ha.example.com)" "headers to Home Assistant"
    assert_eq "203.0.113.7||someone@example.com" "$(headers_seen public.example.com)" "headers to an additional host"
    assert_eq tls.example.com "$(headers_seen tls.example.com)" "Host sent to an HTTPS backend"
    # As with Cloudflare's "Remove visitor IP headers" transform
    assert_eq "127.0.0.1||" "$(command curl -4 --silent --cacert "${CA}" -H 'Host: public.example.com' https://caddy.localhost/)" \
        "address without CF-Connecting-IP"
    local lan
    lan="$(hostname -i | awk '{print $1}')"
    assert_eq "${lan}||" "$(command curl --silent --cacert "${CA}" --resolve "public.example.com:443:${lan}" \
        -H 'CF-Connecting-IP: 203.0.113.7' -H 'X-Forwarded-For: 203.0.113.8' \
        -H 'Cf-Access-Authenticated-User-Email: admin@example.com' https://public.example.com/)" \
        "a LAN client cannot choose its address or pose as Cloudflare"

    assert_eq yes "$(caddy_enabled)" "Caddy service enabled"
    bash "${ROOT_DIR}/rootfs/etc/s6-overlay/s6-rc.d/caddy/check_readiness.sh" || fail "Caddy readiness check"
    # cloudflared, unlike curl, needs this entry to find Caddy
    assert_eq 1 "$(grep -cx '127.0.0.1 caddy.localhost' /etc/hosts)" "hosts entry"
    assert_eq "http_status:404" "$(jq -r '.ingress[-1].service' /tmp/config.json)" "catch-all route"
    local caddy=https://caddy.localhost
    assert_eq "ha.example.com=${caddy} public.example.com=${caddy} internal.example.com=${caddy} tls.example.com=${caddy} ssh.example.com=ssh://nas:22 ws.example.com=ws://nas:80 internal.example.com.=http_status:403 vault.example.com.=http_status:403 vault.example.com=http_status:403" \
        "$(routes)" "tunnel routes"
    assert_eq '[{"caPool":"/data/caddy/pki/authorities/local/root.crt","http2Origin":true}]' \
        "$(jq -c '[.ingress[] | select(.service == "https://caddy.localhost") | .originRequest] | unique' /tmp/config.json)" "Caddy routes"
    assert_eq "ha.example.com public.example.com internal.example.com tls.example.com ssh.example.com ws.example.com" "$(xargs </tmp/dns)" "DNS entries"

    # A backend that is down is logged, without what the request carried
    kill "${backend}"
    command sleep 1
    command curl --silent --output /dev/null --cacert "${CA}" -H 'Host: public.example.com' \
        -H 'X-Api-Key: do-not-log' 'https://caddy.localhost/?authSig=do-not-log'
    command sleep 1
    grep -q 'dial tcp 127.0.0.1:8123' /tmp/caddy.log || fail "the unreachable backend was not logged"
    ! grep -q do-not-log /tmp/caddy.log || fail "a header or the URI reached the log"
}

check_other_services() {
    prepare '{"external_hostname":"ha.example.com","use_builtin_proxy":true,"additional_hosts":[
        {"hostname":"hello.example.com","service":"hello_world"},
        {"hostname":"bastion.example.com","service":"bastion"},
        {"hostname":"socks.example.com","service":"socks-proxy"},
        {"hostname":"h2c.example.com","service":"h2c://127.0.0.1:5000"},
        {"hostname":"upper.example.com","service":"HTTPS://127.0.0.1:5443"}]}'
    local caddy=https://caddy.localhost
    assert_eq "ha.example.com=${caddy} hello.example.com=hello_world bastion.example.com=bastion socks.example.com=socks-proxy h2c.example.com=h2c://127.0.0.1:5000 upper.example.com=${caddy}" \
        "$(routes)" "tunnel routes"
    assert_eq 1 "$(grep -c tls_insecure_skip_verify /etc/caddy/Caddyfile)" "an uppercase HTTPS backend"
}

check_automatic_https() {
    # prepare validates the Caddyfile, so this also covers that branch of the template
    HTTPS_PORT=443 prepare "{${HOSTS},\"use_builtin_proxy\":true}"
    ! grep -q local_certs /etc/caddy/Caddyfile || fail "with 443 exposed, certificates are still local"
    grep -q disable_tlsalpn_challenge /etc/caddy/Caddyfile || fail "TLS-ALPN challenge left on"
}

# The gate that the caddy-wait service runs, with a time limit
caddy_wait() {
    local script status=0
    script="$(sed -n 's|^/bin/sh -c "\(.*\)"$|\1|p' "${ROOT_DIR}/rootfs/etc/s6-overlay/s6-rc.d/caddy-wait/up")"
    command timeout 3 sh -c "${script}" || status=$?
    echo "${status}"
}

check_caddy_start() {
    local services="${ROOT_DIR}/rootfs/etc/s6-overlay/s6-rc.d"
    [[ -e "${services}/caddy/dependencies.d/caddy-wait" && ! -e "${services}/caddy/dependencies.d/prepare" ]] ||
        fail "Caddy must wait for caddy-wait, not for all of prepare"
    # Without this image setting, the Caddy service is never added
    assert_eq /etc/s6-overlay/s6-rc.d/caddy/condition_caddy.sh "${S6_STAGE2_HOOK:-}" "stage-2 hook"

    prepare "{${HOSTS},\"use_builtin_proxy\":true}"
    [[ ! -f /tmp/caddy-before-dns ]] || fail "online, Caddy was allowed before the DNS entries existed"
    assert_eq 0 "$(caddy_wait)" "caddy-wait after prepare"

    OFFLINE=1 prepare "{${HOSTS},\"use_builtin_proxy\":true}"
    [[ -f /tmp/caddy-while-offline ]] || fail "offline, Caddy was not allowed during the DNS wait"

    # A rejected config, run the way the service runs it
    rm -f /dev/shm/start-caddy /dev/shm/prepare-exited
    (
        export TEST_OPTIONS='{"external_hostname":"NOT A HOSTNAME","use_builtin_proxy":true}'
        export -f curl
        ! bashio "${services}/prepare/run.sh"
    ) >/tmp/rejected.log 2>&1 || fail "a rejected config did not fail prepare"
    assert_eq 1 "$(caddy_wait)" "caddy-wait after prepare failed"
}

check_proxy_off() {
    prepare "{${HOSTS},\"catch_all_service\":\"http://catch-all\"}"

    assert_eq "ha.example.com=http://homeassistant:8123 public.example.com=${BACKEND} tls.example.com=https://127.0.0.1:5443 ssh.example.com=ssh://nas:22 ws.example.com=ws://nas:80 internal.example.com.=http_status:403 internal.example.com=http_status:403 vault.example.com.=http_status:403 vault.example.com=http_status:403" \
        "$(routes)" "tunnel routes"
    assert_eq "ha.example.com public.example.com tls.example.com ssh.example.com ws.example.com" "$(xargs </tmp/dns)" "DNS entries"
    # A DNS record left from when the proxy was on must not reach the catch-all
    assert_eq http_status:403 "$(rule_for internal.example.com)" "internal host rule"
    assert_eq http_status:403 "$(rule_for internal.example.com.)" "internal host rule with a trailing dot"
    assert_eq http://catch-all "$(rule_for other.example.com)" "catch-all rule"
    assert_eq no "$(caddy_enabled)" "Caddy service enabled"

    TEST_OPTIONS='{"tunnel_token":"t","use_builtin_proxy":true}'
    rm -rf -- "${CACHE_DIR:?}"/*
    assert_eq no "$(caddy_enabled)" "Caddy service enabled with a tunnel token"

    TEST_OPTIONS='{"use_builtin_proxy":true}'
    rm -rf -- "${CACHE_DIR:?}"/*
    echo t >/tmp/tunnel_token
    assert_eq no "$(CLOUDFLARED_TUNNEL_TOKEN_FILE=/tmp/tunnel_token caddy_enabled)" \
        "Caddy service enabled with a tunnel token file"

    prepare '{"external_hostname":"ha.example.com","additional_hosts":[
        {"hostname":"internal.example.com","service":"http://nas","internalOnly":true}]}'
    assert_eq "ha.example.com" "$(xargs </tmp/dns)" "DNS entries with only internal hosts"
}

mkdir -p /data
echo cert >/data/cert.pem
echo '{"TunnelID":"00000000-0000-0000-0000-000000000001"}' >/data/tunnel.json
echo "127.0.0.1 homeassistant" >>/etc/hosts
cp "${ROOT_DIR}/rootfs/etc/caddy/Caddyfile.gtpl" /etc/caddy/Caddyfile.gtpl

run_test "with the proxy, internal hosts are blocked from Cloudflare only" check_proxy_on
run_test "without the proxy, internal hosts are not exposed" check_proxy_off
run_test "services that are not HTTP stay out of Caddy" check_other_services
run_test "with port 443 exposed, certificates come from the HTTP challenge" check_automatic_https
run_test "Caddy starts with prepare, or during the wait for DNS" check_caddy_start
finish_tests
