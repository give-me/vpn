#!/usr/bin/env bash

set -o errexit
set -o pipefail
set -o nounset
umask 077

# Usage: ./test.sh unit|ss|ws|all
if [[ $# -ne 1 || ! "${1}" =~ ^(unit|ss|ws|all)$ ]]; then
  echo "Usage: ${0} unit|ss|ws|all" >&2
  exit 1
fi
SCRIPT_DIR="$(cd -- "$(dirname -- "${0}")" && pwd)"

#-------------
# Local tests
#-------------

run_unit() {
  local orig_path="${PATH}" tmp_dir pass=0 fail=0
  tmp_dir="$(mktemp -d)"
  UNIT_TMP="${tmp_dir}"
  trap 'rm -rf -- "${UNIT_TMP}"' EXIT

  ok()   { pass=$((pass + 1)); printf 'PASS: %s\n' "${1}"; }
  bad()  { fail=$((fail + 1)); printf 'FAIL: %s\n' "${1}" >&2; }
  chk()  { local m="${1}"; shift; if "$@"; then ok "${m}"; else bad "${m}"; fi; }
  eq()   { if [[ "${2}" == "${3}" ]]; then ok "${1}"; else bad "${1} (got=$(printf '%q' "${2}"), want=$(printf '%q' "${3}"))"; fi; }
  has_s() { if grep --quiet --fixed-strings -- "${3}" <<<"${2}"; then ok "${1}"; else bad "${1} (missing $(printf '%q' "${3}"))"; fi; }
  mode_of() { stat -c '%a' "${1}" 2>/dev/null || stat -f '%Lp' "${1}"; }

  # 1. Syntax & shellcheck on repo scripts and all embedded scripts
  bash -n "${SCRIPT_DIR}/install.sh" "${SCRIPT_DIR}/test.sh"
  # shellcheck source=/dev/null
  source "${SCRIPT_DIR}/install.sh"
  local gw_start="${tmp_dir}/start.sh" r_reset="${tmp_dir}/reset.sh" r_check="${tmp_dir}/check.sh"
  write_gateway_start_script "${gw_start}"
  awk -v q="'" -v f1="${r_reset}" -v f2="${r_check}" '
    BEGIN { pat = "bash -s\"? <<" q "EOL" q "$"; idx = 0; on = 0 }
    !on && $0 ~ pat { idx++; on = 1; next }
    on && $0 == "EOL" { on = 0; next }
    on { if (idx == 1) print > f1; else if (idx == 2) print > f2 }
  ' "${SCRIPT_DIR}/test.sh"
  [[ -s "${r_reset}" && -s "${r_check}" ]]
  bash -n "${gw_start}" "${r_reset}" "${r_check}"
  ok "bash -n on repo and embedded scripts"

  if command -v shellcheck >/dev/null 2>&1; then
    shellcheck --shell=bash --severity=style "${SCRIPT_DIR}/install.sh" "${SCRIPT_DIR}/test.sh" "${gw_start}" "${r_reset}" "${r_check}"
    ok "shellcheck --severity=style on all Bash scripts"
  elif [[ -n "${CI-}" ]]; then
    bad "shellcheck is required in CI"; exit 1
  fi

  # 2. Helper unit tests
  local kv_file="${tmp_dir}/sample.kv" secret="" port=""
  printf '# comment\n\nsecret=%s\r\nport=8443\n' "$(kv_quote "abc'123\$(touch ${tmp_dir}/pwn)")" >"${kv_file}"
  load_kv "${kv_file}" secret port
  eq "load_kv quoted string" "${secret}" "abc'123\$(touch ${tmp_dir}/pwn)"
  eq "load_kv unquoted int" "${port}" "8443"
  chk "load_kv no code execution" test ! -e "${tmp_dir}/pwn"
  printf 'ROOT=/tmp/hijack\n' >"${tmp_dir}/bad.kv"
  if ( load_kv "${tmp_dir}/bad.kv" secret port ) 2>/dev/null; then bad "load_kv rejects unknown key"; else ok "load_kv rejects unknown key"; fi
  eq "yaml_quote" "$(yaml_quote "a'b'c")" "'a''b''c'"

  mkdir -p -- "${tmp_dir}/wa"
  printf 'orig\n' >"${tmp_dir}/wa/f"
  if write_atomic "${tmp_dir}/wa/f" bad-mode <<<"corrupt" 2>/dev/null; then bad "write_atomic bad mode"
  else
    eq "write_atomic preserves target on failure" "$(cat "${tmp_dir}/wa/f")" "orig"
    eq "write_atomic cleans temp on failure" "$(find "${tmp_dir}/wa" -name ".${TITLE}.*")" ""
  fi

  local r
  for _ in 1 2 3 4 5; do r="$(generate_rand)"; [[ "${#r}" -eq 50 && "${r}" =~ ^[A-Za-z0-9]{50}$ ]]; done
  ok "generate_rand"
  chk "validators" eval '
    is_ipv4 1.2.3.4 && ! is_ipv4 01.2.3.4 && ! is_ipv4 256.1.1.1 &&
    is_ipv4_usable 203.0.113.10 && ! is_ipv4_usable 127.0.0.1 && ! is_ipv4_usable 169.254.1.1 && ! is_ipv4_usable 224.0.0.1 &&
    is_hostname vpn.example.com && is_hostname vpn.example.com. && ! is_hostname 123.456 && ! is_hostname "a'\''b.com" &&
    is_port 443 && is_port 65535 && ! is_port 0 && ! is_port 65536 && ! is_port 080 &&
    is_redirect_url "https://example.com/p?a=1" && ! is_redirect_url "https://example.com/'\''x" && ! is_redirect_url "ftp://x.com" &&
    is_nordvpn_group "United States" && ! is_nordvpn_group "-evil" && ! is_nordvpn_group "bad%n" &&
    is_ws_path "abc123_.-Z" && ! is_ws_path "." && ! is_ws_path ".." && ! is_ws_path "a/b"
  '
  printf '\r\r\n  United States  \r\n' | { prompt "Country" 2>/dev/null; [[ "${REPLY}" == "United States" ]]; }
  printf '1\r\n' | { choose "Pick" "a" "A [1]" "b" "B \$2" 2>/dev/null; [[ "${REPLY}" == "a" ]]; }
  printf '2' | { choose "Pick" "a" "A" "b" "B" 2>/dev/null; [[ "${REPLY}" == "b" ]]; }
  printf '18446744073709551617\n2\n' | { choose "Pick" "a" "A" "b" "B" 2>/dev/null; [[ "${REPLY}" == "b" ]]; }
  ok "prompt and choose CRLF, EOF, and overflow guard"

  # 3. port_in_use + embedded start.sh tests
  local ps_dir="${tmp_dir}/ps" gw_dir="${tmp_dir}/gw"
  mkdir -p -- "${ps_dir}" "${gw_dir}"
  cat >"${ps_dir}/ss" <<'SH'
#!/usr/bin/env bash
case "$*" in *"-uan"*"sport = :9002"*) echo "ESTAB 0 0 10.0.0.1:9002 1.1.1.1:51820" ;; *"-tln"*"sport = :9001"*) echo "LISTEN 0 128 0.0.0.0:9001 0.0.0.0:*" ;; esac
SH
  cat >"${ps_dir}/docker" <<'SH'
#!/usr/bin/env bash
case "${1-}" in ps) printf 'gateway\nother\n' ;; port) [[ "${2-}" == "gateway" ]] && echo "12345/tcp -> 0.0.0.0:9001" || echo "8080/tcp -> 0.0.0.0:9003" ;; esac
SH
  chmod +x -- "${ps_dir}/ss" "${ps_dir}/docker"
  run_port_test() {
    local PATH="${ps_dir}:${orig_path}" DOCKER="${ps_dir}/docker"
    export DOCKER
    ! port_in_use 9001 tcp && port_in_use 9002 udp && port_in_use 9003 tcp && ! port_in_use 9004 tcp
  }
  run_port_test
  ok "port_in_use"

  cat >"${gw_dir}/ip" <<'SH'
#!/usr/bin/env bash
printf 'ip %s\n' "$*" >>"${GW_LOG}"
case "$*" in "-4 route show default") echo "default via 172.17.0.1 dev mocketh0" ;; *addr\ show*) echo "2: mocketh0 inet 172.17.0.2/16 brd 172.17.255.255 scope global mocketh0" ;; esac
SH
  cat >"${gw_dir}/nft" <<'SH'
#!/usr/bin/env bash
cat >"${GW_NFT}"
SH
  cat >"${gw_dir}/timeout" <<'SH'
#!/usr/bin/env bash
while [[ "${1-}" == -* ]]; do shift; done; shift; exec "$@"
SH
  cat >"${gw_dir}/nordvpn_mock" <<'SH'
#!/usr/bin/env bash
printf 'nordvpn %s\n' "$*" >>"${GW_LOG}"
case "${1-}" in
  account)
    case "${MOCK_ACCT:-ok}" in
      logged_out) echo "You are not logged in."; exit 1 ;;
      timeout) echo "Whoops! Connection timed out."; exit 1 ;;
      token_timeout) echo "failed to refresh token: i/o timeout"; exit 1 ;;
    esac ;;
  status) echo "Status: Disconnected" ;;
  allowlist) [[ "${2-}" != "add" ]] || : >"${GW_LOG}.allow" ;;
  settings)
    printf 'Technology: NORDLYNX\nFirewall: enabled\nFirewall Mark: 0xe1f1\nRouting: enabled\nLAN Discovery: disabled\nKill Switch: enabled\n'
    [[ ! -f "${GW_LOG}.allow" ]] || printf 'Allowlisted ports:\n 12345 (TCP)\n 23456 (TCP)\n 12345 (UDP)\n' ;;
esac
SH
  chmod +x -- "${gw_dir}"/*
  run_gw_test() {
    local PATH="${gw_dir}:${orig_path}" GW_LOG="${tmp_dir}/gw.log" GW_NFT="${tmp_dir}/gw.nft"
    export GW_LOG GW_NFT
    : >"${GW_LOG}"
    # shellcheck source=/dev/null
    source "${gw_start}"
    SETTINGS="${tmp_dir}/gw_set"
    printf 'token=%s\n' "$(kv_quote "tok'123")" >"${SETTINGS}"
    [[ "$(read_token)" == "tok'123" ]]
    ALLOW_TCP="12345 23456" ALLOW_UDP="12345" HOST_MTU="1460" guard
    grep -Fq 'flush table ' "${GW_NFT}"
    if [[ -d /proc/sys/net/ipv6 ]]; then grep -Fq 'meta nfproto ipv6 drop' "${GW_NFT}"; fi
    grep -Fq 'input iifname "nordlynx" drop' "${GW_NFT}"
    grep -Fq 'meta mark != 0xe1f1 drop' "${GW_NFT}"
    grep -Fq 'ct state invalid,untracked drop' "${GW_NFT}"
    grep -Fq 'ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16 } drop' "${GW_NFT}"
    grep -Fq 'ct direction original tcp dport 12345 drop' "${GW_NFT}"
    grep -Fq 'ct direction original udp sport 12345 drop' "${GW_NFT}"
    grep -Fq 'ip rule add iif lo ipproto 6 sport 12345 lookup main priority 32000' "${GW_LOG}"
    grep -Fq 'ip rule add iif lo ipproto 17 sport 12345 lookup main priority 32000' "${GW_LOG}"
    grep -Fq 'ip rule add iif lo from 172.17.0.2/32 lookup main priority 32050' "${GW_LOG}"
    grep -Fq 'ip link set dev mocketh0 mtu 1460' "${GW_LOG}"
    # shellcheck disable=SC2317,SC2329
    nordvpn() { "${gw_dir}/nordvpn_mock" "$@"; }
    : >"${GW_LOG}"; ! MOCK_ACCT="timeout" login && ! grep -q 'nordvpn logout' "${GW_LOG}"
    : >"${GW_LOG}"; ! MOCK_ACCT="token_timeout" login && ! grep -q 'nordvpn logout' "${GW_LOG}"
    : >"${GW_LOG}"; MOCK_ACCT="logged_out" login
    grep -Fq 'nordvpn logout --persist-token' "${GW_LOG}" && grep -Fq "nordvpn login --token tok'123" "${GW_LOG}"
    : >"${GW_LOG}"; rm -f -- "${GW_LOG}.allow"
    ALLOW_TCP="12345 23456" ALLOW_UDP="12345" configure
    grep -Fq 'nordvpn set lan-discovery off' "${GW_LOG}" && grep -Fq 'nordvpn set routing on' "${GW_LOG}" &&
      grep -Fq 'nordvpn allowlist add port 12345 protocol TCP' "${GW_LOG}"
  }
  ( run_gw_test )
  ok "embedded start.sh guard(), read_token(), login(), and configure()"

  # 4. Dry-run installer E2E (install + 1.0 live upgrade + failure guards)
  local st="${tmp_dir}/st"
  mkdir -p -- "${st}"
  printf '#!/usr/bin/env bash\necho "1.1.1.1 via 192.0.2.1 dev eth0 src 203.0.113.10 uid 0"\n' >"${st}/ip"
  cat >"${st}/ss" <<'SH'
#!/usr/bin/env bash
if [[ -n "${MOCK_BUSY_PORT-}" && "$*" == *"sport = :${MOCK_BUSY_PORT}"* ]]; then echo "LISTEN 0 128 0.0.0.0:${MOCK_BUSY_PORT}"; fi
SH
  cat >"${st}/systemctl" <<'SH'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >>"${E2E_LOG}"
[[ "${1-}" != "--version" ]] || echo "systemd 255 (255.4-1ubuntu8)"
SH
  printf '#!/usr/bin/env bash\necho '\''{"results":[{"name":"1.27.4"}]}'\''\n' >"${st}/curl"
  cat >"${st}/docker" <<'SH'
#!/usr/bin/env bash
printf 'docker %s\n' "$*" >>"${E2E_LOG}"
case "${1-}" in
  images) echo "sha256:aaa111" ;;
  inspect) [[ "$*" != *"Health.Status"* ]] || echo "healthy" ;;
  run)
    if [[ "$*" == *"mikefarah/yq"* ]]; then [[ "$*" == *"unwrapScalar"* ]] && echo "1.27.4" || cat
    elif [[ "$*" == *"login-file"* ]]; then : >"${E2E_LOG}.logged_in"
    elif [[ "$*" == *" account"* ]]; then [[ -f "${E2E_LOG}.logged_in" ]] || exit 1
    fi ;;
esac
SH
  chmod +x -- "${st}"/*
  run_inst() {
    local rc=0
    env PATH="${st}:${orig_path}" VPN_ROOT="${1}" VPN_SYSTEMD="${2}" VPN_SKIP_ROOT_CHECK=1 \
      VPN_LOCK_FILE="${1}.lock" E2E_LOG="${3}" bash "${SCRIPT_DIR}/install.sh" <<<"${4}" >"${3}.out" 2>&1 || rc=$?
    return "${rc}"
  }

  local r1="${tmp_dir}/r1" s1="${tmp_dir}/s1" l1="${tmp_dir}/l1"
  mkdir -p -- "${s1}"
  run_inst "${r1}" "${s1}" "${l1}" "Nvpn.example.com"$'\n'"YY1"$'\n'"8443"$'\n'"YY1"$'\n'"Y1"$'\n'"https://example.org/ok"$'\n'"tok12345"$'\n'"YUnited States"$'\n' || { cat "${l1}.out" >&2; exit 1; }
  eq "E2E A: domain" "$(cat "${r1}/settings/public")" "vpn.example.com"
  has_s "E2E A: SS replay reject" "$(cat "${r1}/data/shadowsocks-ss.json")" "policy: reject"
  has_s "E2E A: WS persist: false" "$(cat "${r1}/data/shadowsocks-ws.json")" "persist: false"
  has_s "E2E A: WS redirect" "$(cat "${r1}/data/shadowsocks-ws.json")" "https://example.org/ok"
  has_s "E2E A: WS Nginx header" "$(cat "${r1}/data/shadowsocks-ws.json")" "nginx/1.27.4"
  has_s "E2E A: gateway caps" "$(cat "${s1}/vpn-gateway.service")" "--cap-drop ALL --cap-add NET_ADMIN --cap-add NET_RAW --cap-add CHOWN --cap-add SETGID"
  has_s "E2E A: gateway GROUP" "$(cat "${s1}/vpn-gateway.service")" '--env "GROUP=United States"'
  has_s "E2E A: WS --read-only" "$(cat "${s1}/vpn-gateway-shadowsocks-ws.service")" "--read-only"
  has_s "E2E A: WS non-root user" "$(cat "${s1}/vpn-gateway-shadowsocks-ws.service")" "--user 65534:65534"
  has_s "E2E A: WS volume chown" "$(cat "${l1}")" "--entrypoint chown ghcr.io/give-me/outlinecaddy:latest -hR 65534:65534 /data"
  if ! grep -q NET_BIND_SERVICE "${s1}/vpn-gateway-shadowsocks-ws.service"; then ok "E2E A: WS no NET_BIND_SERVICE"; else bad "E2E A: WS no NET_BIND_SERVICE"; fi
  if ! grep -q tok12345 "${l1}" "${r1}/bin/uninstall.sh"; then ok "E2E A: token off docker CLI & uninstall"; else bad "E2E A: token off docker CLI & uninstall"; fi
  if ! grep -q -- "--revoke-token" "${r1}/bin/uninstall.sh" &&
    grep -q -- "--cap-drop ALL --cap-add NET_ADMIN --cap-add NET_RAW --cap-add CHOWN --cap-add SETGID" "${r1}/bin/uninstall.sh" &&
    grep -q "nordvpn logout" "${r1}/bin/uninstall.sh" &&
    grep -q "ubuntu:24.04" "${r1}/bin/uninstall.sh" &&
    grep -q "HOST_MTU=" "${r1}/bin/uninstall.sh" && grep -q "DOCKER=\"${st}/docker\"" "${r1}/bin/uninstall.sh" &&
    ! grep -q "image rm --force" "${r1}/bin/uninstall.sh"; then
    ok "E2E A: uninstall hardening"
  else
    bad "E2E A: uninstall hardening"
  fi
  sh -n "${r1}/bin/uninstall.sh"
  if command -v shellcheck >/dev/null 2>&1; then shellcheck --shell=sh --severity=style "${r1}/bin/uninstall.sh"; fi
  ok "E2E A: uninstall.sh syntax and shellcheck"
  local ss_p ws_p
  ss_p="$(awk -F= '$1=="server_port"{print $2}' "${r1}/settings/shadowsocks-ss")"
  ws_p="$(awk -F= '$1=="https_port"{print $2}' "${r1}/settings/shadowsocks-ws")"
  chk "E2E A: internal ports in 61000-65535" test "${ss_p}" -ge 61000 -a "${ss_p}" -le 65535 -a "${ws_p}" -ge 61000 -a "${ws_p}" -le 65535
  eq "E2E A: perms (root/gw/ss/ws/guide/reinstall/uninstall)" \
    "$(mode_of "${r1}")/$(mode_of "${r1}/settings/gateway")/$(mode_of "${r1}/data/shadowsocks-ss.json")/$(mode_of "${r1}/data/shadowsocks-ws.json")/$(mode_of "${r1}/guide.txt")/$(mode_of "${r1}/bin/reinstall.sh")/$(mode_of "${r1}/bin/uninstall.sh")" \
    "700/600/400/400/600/700/700"

  # Scenario B: 1.0 live upgrade (0644 -> 0600, preserve SS secret, remove disabled WS)
  chmod -- 644 "${r1}/settings/shadowsocks-ss" "${r1}/settings/shadowsocks-ws" "${r1}/settings/gateway"
  local orig_sec l1b="${tmp_dir}/l1b"
  orig_sec="$(grep '^secret=' "${r1}/settings/shadowsocks-ss")"
  : >"${l1b}.logged_in"
  run_inst "${r1}" "${s1}" "${l1b}" "YYNN" || { cat "${l1b}.out" >&2; exit 1; }
  eq "E2E B: tightened SS mode" "$(mode_of "${r1}/settings/shadowsocks-ss")" "600"
  eq "E2E B: preserved SS secret" "$(grep '^secret=' "${r1}/settings/shadowsocks-ss")" "${orig_sec}"
  chk "E2E B: removed disabled WS" test ! -e "${r1}/settings/shadowsocks-ws" -a ! -e "${r1}/data/shadowsocks-ws.json" -a ! -e "${s1}/vpn-gateway-shadowsocks-ws.service"

  # Scenarios C, D, E: 0-channel fail, busy 443 skip, corrupted gateway settings non-destructive abort
  mkdir -p -- "${tmp_dir}/s2" "${tmp_dir}/s3" "${tmp_dir}/r4/settings" "${tmp_dir}/r4/data" "${tmp_dir}/s4"
  if run_inst "${tmp_dir}/r2" "${tmp_dir}/s2" "${tmp_dir}/l2" "Nvpn.example.com"$'\n'"NN"; then bad "E2E C"
  else has_s "E2E C: 0 channels fail fast" "$(cat "${tmp_dir}/l2.out")" "At least one channel must be enabled"; fi

  MOCK_BUSY_PORT=443 run_inst "${tmp_dir}/r3" "${tmp_dir}/s3" "${tmp_dir}/l3" "Nvpn.example.com"$'\n'"YNtok99999"$'\n'"N" || { cat "${tmp_dir}/l3.out" >&2; exit 1; }
  chk "E2E D: busy 443 skips WS" test -f "${tmp_dir}/r3/data/shadowsocks-ss.json" -a ! -e "${tmp_dir}/r3/data/shadowsocks-ws.json"

  # Default WS fallback 404 when custom status code is declined
  mkdir -p -- "${tmp_dir}/s3w"
  run_inst "${tmp_dir}/r3w" "${tmp_dir}/s3w" "${tmp_dir}/l3w" "Nvpn.example.com"$'\n'"NYNNtok88888"$'\n'"N" || { cat "${tmp_dir}/l3w.out" >&2; exit 1; }
  has_s "E2E D2: WS default 404 fallback" "$(cat "${tmp_dir}/r3w/data/shadowsocks-ws.json")" "status_code: 404"

  printf 'vpn.example.com\n' >"${tmp_dir}/r4/settings/public"
  printf 'bad_key=oops\n' >"${tmp_dir}/r4/settings/gateway"
  printf '{"keep":true}\n' >"${tmp_dir}/r4/data/shadowsocks-ws.json"
  if run_inst "${tmp_dir}/r4" "${tmp_dir}/s4" "${tmp_dir}/l4" "YYNN"; then bad "E2E E"
  else
    if [[ -f "${tmp_dir}/r4/data/shadowsocks-ws.json" && ! -e "${tmp_dir}/r4/settings/shadowsocks-ss" ]] && ! grep -q "systemctl stop" "${tmp_dir}/l4"; then
      ok "E2E E: abort preserves live WS and skips stop"
    else
      bad "E2E E: abort preserves live WS and skips stop"
    fi
  fi

  printf '\nSummary: %d passed, %d failed\n' "${pass}" "${fail}"
  (( fail == 0 ))
}

if [[ "${1}" == "unit" ]]; then
  run_unit
  exit 0
fi

#-------------
# Live VM test
#-------------

CHANNELS=" ${1} "
if [[ "${1}" == "all" ]]; then CHANNELS=" ss ws "; fi
ROOT="/opt/vpn-gateway"
ENV_FILE="${SCRIPT_DIR}/test.env"
LOG_FILE="${SCRIPT_DIR}/test.log"
: >>"${ENV_FILE}"
: >"${LOG_FILE}"
chmod -- 600 "${ENV_FILE}" "${LOG_FILE}"
mask_log() {
  local line
  while IFS= read -r line || [[ -n "${line}" ]]; do
    printf '%s\n' "${line}"
    if [[ "${line}" == *ss://* || "${line}" == *ssconf://* ]]; then
      line="$(sed -E 's|ss://[^[:space:]#]+|ss://***|g; s|ssconf://[^[:space:]#]+|ssconf://***|g' <<<"${line}")"
    fi
    printf '%s\n' "${line}" >>"${LOG_FILE}"
  done
}
exec > >(mask_log) 2>&1

kv_quote() { local s=${1//\'/\'\\\'\'}; printf "'%s'" "${s}"; }

load_env_key() {
  local want="${1}" line key val found=0 last=""
  [[ -f "${ENV_FILE}" ]] || return 1
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line%$'\r'}"
    [[ -n "${line}" && "${line}" != \#* && "${line}" == *=* ]] || continue
    key="${line%%=*}"
    [[ "${key}" == "${want}" ]] || continue
    val="${line#*=}"
    if [[ "${val}" == \'*\' ]]; then val="${val#\'}"; val="${val%\'}"; val=${val//\'\\\'\'/\'}; fi
    last="${val}" found=1
  done <"${ENV_FILE}"
  (( found )) && printf '%s' "${last}"
}

setting() {
  local name="${1}" label="${2}" secret="${3:-0}" val=""
  [[ -z "${!name-}" ]] || return 0
  if val="$(load_env_key "${name}")" && [[ -n "${val}" ]]; then printf -v "${name}" '%s' "${val}"; return 0; fi
  if (( secret )); then read -r -s -p "${label}: " val; printf '\n' >&2; else read -r -p "${label}: " val; fi
  [[ -n "${val}" ]] || { echo "${label} is not specified" >&2; exit 1; }
  printf -v "${name}" '%s' "${val}"
  printf '%s=%s\n' "${name}" "$(kv_quote "${val}")" >>"${ENV_FILE}"
}

VM="${VM-}" TOKEN="${TOKEN-}" DOMAIN="${DOMAIN-}"
setting VM    "Virtual machine as user@host"
setting TOKEN "NordVPN token" 1
if [[ "${CHANNELS}" == *" ws "* ]]; then
  setting DOMAIN "Domain of the virtual machine"
  DOMAIN="${DOMAIN%.}"
  [[ "${DOMAIN}" == *.* && ! "${DOMAIN}" =~ ^[0-9.]+$ && "${DOMAIN}" =~ ^[A-Za-z0-9.-]+$ ]] || {
    echo "FAIL: invalid DOMAIN: ${DOMAIN}" >&2; exit 1
  }
fi

SSH=(ssh -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=15 -o ServerAliveCountMax=3 "${VM}")
SSH_N=(ssh -n -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=15 -o ServerAliveCountMax=3 "${VM}")
SSH_CLEANUP=(ssh -n -o StrictHostKeyChecking=accept-new -o BatchMode=yes -o ConnectTimeout=5 "${VM}")
REMOTE_SCRIPT=""
cleanup_remote() {
  [[ -z "${REMOTE_SCRIPT}" ]] || "${SSH_CLEANUP[@]}" \
    "sudo --non-interactive rm --force -- $(printf '%q' "${REMOTE_SCRIPT}")" >/dev/null 2>&1 || :
}
trap cleanup_remote EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

"${SSH_N[@]}" true || { echo "FAIL: cannot connect via SSH to ${VM}" >&2; exit 1; }
"${SSH_N[@]}" 'sudo --non-interactive true' || { echo "FAIL: passwordless sudo is required on ${VM}" >&2; exit 1; }

# Answer installer prompts (Y/N are keys, the rest are lines)
if [[ "${CHANNELS}" == *" ws "* ]]; then answers="N${DOMAIN}"$'\n'; else answers="Y"; fi
if [[ "${CHANNELS}" == *" ss "* ]]; then answers+="YN"; else answers+="N"; fi
if [[ "${CHANNELS}" == *" ws "* ]]; then answers+="YNN"; fi
answers+="${TOKEN}"$'\n'"N"

# Reset prior installation cleanly (preserve shadowsocks-ws volume for ACME rate limits)
"${SSH[@]}" "sudo --non-interactive env ROOT=$(kv_quote "${ROOT}") bash -s" <<'EOL'
set -o errexit
set -o pipefail
set -o nounset
if docker exec gateway test -x /usr/bin/nordvpn >/dev/null 2>&1; then
  timeout 120s docker exec gateway nordvpn logout --persist-token >/dev/null 2>&1 || :
fi
systemctl disable --now vpn-gateway.service >/dev/null 2>&1 || :
systemctl stop vpn-gateway-shadowsocks-ss.service vpn-gateway-shadowsocks-ws.service >/dev/null 2>&1 || :
rm --force -- /etc/systemd/system/vpn-gateway*.service
systemctl daemon-reload >/dev/null 2>&1 || :
systemctl reset-failed vpn-gateway.service vpn-gateway-shadowsocks-ss.service vpn-gateway-shadowsocks-ws.service >/dev/null 2>&1 || :
docker rm --force --volumes gateway shadowsocks-ss shadowsocks-ws >/dev/null 2>&1 || :
docker volume rm --force gateway >/dev/null 2>&1 || :
rm --recursive --force -- "${ROOT:?}/settings" "${ROOT:?}/data" "${ROOT:?}/bin" "${ROOT:?}/guide.txt"
EOL

# Stage install.sh into a root-owned 0600 file and run via bash -c (exercising BASH_EXECUTION_STRING)
REMOTE_SCRIPT="$("${SSH_N[@]}" 'sudo --non-interactive bash -c "umask 077 && mktemp /tmp/vpn-gateway-install.XXXXXX"')"
if [[ ! "${REMOTE_SCRIPT}" =~ ^/tmp/vpn-gateway-install\.[A-Za-z0-9]+$ ]]; then
  echo "FAIL: invalid remote temp path: ${REMOTE_SCRIPT}" >&2; REMOTE_SCRIPT=""; exit 1
fi
"${SSH[@]}" "sudo --non-interactive tee $(printf '%q' "${REMOTE_SCRIPT}") >/dev/null" <"${SCRIPT_DIR}/install.sh"
"${SSH[@]}" "sudo --non-interactive env TERM=xterm REMOTE_SCRIPT=$(printf '%q' "${REMOTE_SCRIPT}") bash -c 'set -o errexit; script=\"\$(cat -- \"\${REMOTE_SCRIPT}\")\"; rm --force -- \"\${REMOTE_SCRIPT}\"; bash -c \"\${script}\"'" <<<"${answers}"
REMOTE_SCRIPT=""

re_answers="Y"
if [[ "${CHANNELS}" == *" ss "* ]]; then re_answers+="Y"; else re_answers+="N"; fi
if [[ "${CHANNELS}" == *" ws "* ]]; then re_answers+="YNN"; fi
re_answers+="N"

"${SSH[@]}" "sudo --non-interactive env \
  CHANNELS=$(kv_quote "${CHANNELS}") \
  DOMAIN=$(kv_quote "${DOMAIN}") \
  ROOT=$(kv_quote "${ROOT}") \
  RE_ANSWERS=$(kv_quote "${re_answers}") \
  TEST_UNINSTALL=$(kv_quote "${TEST_UNINSTALL:-0}") \
  bash -s" <<'EOL'
set -o errexit
set -o pipefail
set -o nounset

cleanup_sslocal() {
  docker rm --force sslocal >/dev/null 2>&1 || :
  if [[ "${CHANNELS}" == *" ss "* ]]; then docker image rm --force ghcr.io/shadowsocks/sslocal-rust:latest >/dev/null 2>&1 || :; fi
}
trap cleanup_sslocal EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

CONTAINERS=(gateway)
SERVICES=(vpn-gateway.service)
if [[ "${CHANNELS}" == *" ss "* ]]; then CONTAINERS+=(shadowsocks-ss); SERVICES+=(vpn-gateway-shadowsocks-ss.service); fi
if [[ "${CHANNELS}" == *" ws "* ]]; then CONTAINERS+=(shadowsocks-ws); SERVICES+=(vpn-gateway-shadowsocks-ws.service); fi

load_setting() {
  local line val
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line%$'\r'}"
    [[ "${line}" == "${2}="* ]] || continue
    val="${line#*=}"
    if [[ "${val}" == \'*\' ]]; then val="${val#\'}"; val="${val%\'}"; val=${val//\'\\\'\'/\'}; fi
    printf '%s' "${val}"
    return 0
  done <"${1}"
  return 1
}

check_containers() {
  ready() {
    local u id
    [[ "$(docker inspect --format '{{.State.Health.Status}}' gateway 2>/dev/null || :)" == "healthy" ]] || return 1
    for u in "${SERVICES[@]}"; do systemctl is-active --quiet "${u}" || return 1; done
    for id in "${CONTAINERS[@]}"; do [[ "$(docker inspect --format '{{.State.Running}}' "${id}" 2>/dev/null || :)" == "true" ]] || return 1; done
  }
  local u id
  for _ in $(seq 1 18); do ready && break; sleep 10; done
  systemctl status 'vpn-gateway*' --no-pager --lines=0 || :
  docker ps --all --format 'table {{.Names}}\t{{.Status}}'
  for u in "${SERVICES[@]}"; do systemctl is-active --quiet "${u}" || { echo "FAIL: ${u} is not active"; systemctl status "${u}" --no-pager || :; exit 1; }; done
  for id in "${CONTAINERS[@]}"; do [[ "$(docker inspect --format '{{.State.Running}}' "${id}" 2>/dev/null || :)" == "true" ]] || { echo "FAIL: ${id} is down"; docker logs --tail 20 "${id}" || :; exit 1; }; done
  [[ "$(docker inspect --format '{{.State.Health.Status}}' gateway)" == "healthy" ]] || { echo "FAIL: tunnel unhealthy"; docker logs --tail 20 gateway || :; exit 1; }
  docker logs --tail 3 gateway
  echo "OK: containers"
}

container_ids() { local id; for id in "${CONTAINERS[@]}"; do printf '%s=%s\n' "${id}" "$(docker inspect --format '{{.Id}}' "${id}" 2>/dev/null || :)"; done; }

assert_new_containers() {
  local before="${1}" after name old new
  after="$(container_ids)"
  for name in "${CONTAINERS[@]}"; do
    old="$(awk -F= -v k="${name}" '$1==k{print $2}' <<<"${before}")"
    new="$(awk -F= -v k="${name}" '$1==k{print $2}' <<<"${after}")"
    [[ -n "${new}" && "${new}" != "${old}" ]] || { echo "FAIL: ${name} did not get a new container (${old} -> ${new})"; exit 1; }
  done
  echo "OK: recreated ${CONTAINERS[*]}"
}

check_ss() {
  local url host_ip answer ss_ip listening=0
  host_ip="$(curl -4 -fsS -m 15 https://api.ipify.org 2>/dev/null || :)"
  url="$(grep -m 1 -o 'ss://[^ ]*' "${ROOT}/guide.txt" | sed 's|@[^:]*:|@127.0.0.1:|; s|/?prefix=[^#]*||')"
  docker rm --force sslocal >/dev/null 2>&1 || :
  docker run --rm --detach --name sslocal --net host ghcr.io/shadowsocks/sslocal-rust:latest \
    sslocal -U --server-url "${url}" --local-addr 127.0.0.1:1080 >/dev/null
  for _ in $(seq 1 15); do
    if [[ -n "$(ss -H -tln 'sport = :1080' 2>/dev/null || :)" ]]; then listening=1; break; fi
    sleep 1
  done
  (( listening )) || { echo "FAIL: sslocal did not listen"; docker logs sslocal || :; exit 1; }
  answer="$(curl -4 -s -m 15 --socks5-hostname 127.0.0.1:1080 https://api.nordvpn.com/v1/helpers/ips/insights || :)"
  ss_ip="$(curl -4 -fsS -m 15 --socks5-hostname 127.0.0.1:1080 https://api.ipify.org 2>/dev/null || :)"
  python3 - 127.0.0.1 1080 <<'PY' || { docker rm --force sslocal >/dev/null 2>&1 || :; echo "FAIL: ss UDP ASSOCIATE"; exit 1; }
import socket, struct, sys
def rx(s, n):
    b = b""
    while len(b) < n:
        c = s.recv(n - len(b))
        if not c: raise EOFError()
        b += c
    return b
host, port = sys.argv[1], int(sys.argv[2])
for dns in ("1.1.1.1", "8.8.8.8"):
    t = u = None
    try:
        t = socket.create_connection((host, port), timeout=10); t.settimeout(10)
        t.sendall(b"\x05\x01\x00"); assert rx(t, 2) == b"\x05\x00"
        t.sendall(b"\x05\x03\x00\x01\x00\x00\x00\x00\x00\x00"); h = rx(t, 4); assert h[:2] == b"\x05\x00"
        if h[3] == 1: rh, fam = socket.inet_ntoa(rx(t, 4)), socket.AF_INET
        elif h[3] == 3: rh, fam = rx(t, rx(t, 1)[0]).decode(), socket.AF_INET
        else: rh, fam = socket.inet_ntop(socket.AF_INET6, rx(t, 16)), socket.AF_INET6
        rp = struct.unpack("!H", rx(t, 2))[0]
        if rh in ("0.0.0.0", "::"): rh, fam = host, socket.AF_INET
        u = socket.socket(fam, socket.SOCK_DGRAM); u.settimeout(5)
        q = b"\x42\x42\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x03one\x03one\x03one\x03one\x00\x00\x01\x00\x01"
        u.sendto(b"\x00\x00\x00\x01" + socket.inet_aton(dns) + struct.pack("!H", 53) + q, (rh, rp))
        r, _ = u.recvfrom(512)
        assert len(r) > 22 and r[3] == 1 and r[10:12] == b"\x42\x42" and (r[12] & 0x80) and (r[13] & 0x0F) == 0 and ((r[16] << 8) | r[17]) > 0
        sys.exit(0)
    except Exception: pass
    finally:
        if u: u.close()
        if t: t.close()
sys.exit(1)
PY
  docker rm --force sslocal >/dev/null 2>&1 || :
  if grep --quiet '"protected":true' <<<"${answer}" && [[ -n "${host_ip}" && -n "${ss_ip}" && "${ss_ip}" != "${host_ip}" ]]; then
    echo "OK: ss TCP+UDP (host=${host_ip}, tunnel=${ss_ip})"
  else
    echo "FAIL: ss (host=${host_ip}, tunnel=${ss_ip}, insights=${answer})"; exit 1
  fi
}

check_ws() {
  local key_path tcp_path udp_path body ws_tcp="" ws_udp=""
  key_path="$(load_setting "${ROOT}/settings/shadowsocks-ws" key_path)"
  tcp_path="$(load_setting "${ROOT}/settings/shadowsocks-ws" tcp_path)"
  udp_path="$(load_setting "${ROOT}/settings/shadowsocks-ws" udp_path)"
  grep --quiet "ssconf://${DOMAIN}/${key_path}" "${ROOT}/guide.txt" || { echo "FAIL: missing ssconf URL"; exit 1; }
  for _ in $(seq 1 12); do
    body="$(curl -4 -fsS -m 15 --resolve "${DOMAIN}:443:127.0.0.1" "https://${DOMAIN}/${key_path}" 2>/dev/null || :)"
    if grep --quiet '^transport:' <<<"${body}"; then
      ws_tcp="$(curl -4 -sS -o /dev/null -w '%{http_code}' --http1.1 -m 5 --resolve "${DOMAIN}:443:127.0.0.1" \
        -H "Connection: Upgrade" -H "Upgrade: websocket" -H "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==" -H "Sec-WebSocket-Version: 13" \
        "https://${DOMAIN}/${tcp_path}" 2>/dev/null || :)"
      ws_udp="$(curl -4 -sS -o /dev/null -w '%{http_code}' --http1.1 -m 5 --resolve "${DOMAIN}:443:127.0.0.1" \
        -H "Connection: Upgrade" -H "Upgrade: websocket" -H "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==" -H "Sec-WebSocket-Version: 13" \
        "https://${DOMAIN}/${udp_path}" 2>/dev/null || :)"
      if [[ "${ws_tcp}" == "101" && "${ws_udp}" == "101" ]]; then
        local fb
        fb="$(curl -4 -sS -o /dev/null -w '%{http_code}' -m 5 --resolve "${DOMAIN}:443:127.0.0.1" "https://${DOMAIN}/not-found-probe" 2>/dev/null || :)"
        [[ "${fb}" == "404" ]] || { echo "FAIL: ws fallback status=${fb:-none} (want 404)"; exit 1; }
        echo "OK: ws (tcp=101, udp=101, fallback=404)"; return 0
      fi
    fi
    sleep 10
  done
  echo "FAIL: ws (tcp=${ws_tcp:-none}, udp=${ws_udp:-none})"; docker logs --tail 20 shadowsocks-ws || :; exit 1
}

check_channels() {
  check_containers
  if [[ "${CHANNELS}" == *" ss "* ]]; then check_ss; fi
  if [[ "${CHANNELS}" == *" ws "* ]]; then check_ws; fi
}

check_channels
[[ "$(stat -c '%a' "${ROOT}")" == "700" && "$(stat -c '%a' "${ROOT}/settings/gateway")" == "600" && "$(stat -c '%a' "${ROOT}/guide.txt")" == "600" ]] || { echo "FAIL: permissions"; exit 1; }
if [[ "${CHANNELS}" == *" ss "* ]]; then [[ "$(stat -c '%a' "${ROOT}/data/shadowsocks-ss.json")" == "400" && "$(docker exec shadowsocks-ss id -u)" == "65534" ]] || { echo "FAIL: ss perms/uid"; exit 1; }; fi
if [[ "${CHANNELS}" == *" ws "* ]]; then [[ "$(stat -c '%a' "${ROOT}/data/shadowsocks-ws.json")" == "400" && "$(docker exec shadowsocks-ws id -u)" == "65534" ]] || { echo "FAIL: ws perms/uid"; exit 1; }; fi
bash -n "${ROOT}/bin/reinstall.sh" && sh -n "${ROOT}/bin/uninstall.sh"
docker exec gateway nft list table inet gateway >/dev/null 2>&1 || docker exec gateway nft list table ip gateway >/dev/null
echo "OK: permissions and leak guard"

# Survive systemctl restart
before="$(container_ids)"; systemctl restart vpn-gateway; check_channels; assert_new_containers "${before}"

# Auto-recover after gateway crash
before="$(container_ids)"; old="$(docker inspect --format '{{.Id}}' gateway)"; docker kill gateway >/dev/null
new_id=""
for _ in $(seq 1 30); do
  new_id="$(docker inspect --format '{{.Id}}' gateway 2>/dev/null || :)"
  if [[ -n "${new_id}" && "${new_id}" != "${old}" ]]; then break; fi
  sleep 1
done
[[ -n "${new_id}" && "${new_id}" != "${old}" ]] || { echo "FAIL: gateway was not restarted"; exit 1; }
check_channels; assert_new_containers "${before}"

# Idempotent reinstall preserves settings and recreates containers
before="$(container_ids)"; settings_before="$(sha256sum "${ROOT}/settings/"* | sort)"
env TERM=xterm "${ROOT}/bin/reinstall.sh" <<<"${RE_ANSWERS}"
check_channels; assert_new_containers "${before}"
[[ "${settings_before}" == "$(sha256sum "${ROOT}/settings/"* | sort)" ]] || { echo "FAIL: reinstall altered settings"; exit 1; }
echo "OK: reinstall.sh"

# Opt-in uninstall verification (revokes NordVPN token)
if [[ "${TEST_UNINSTALL}" == "1" ]]; then
  "${ROOT}/bin/uninstall.sh"
  [[ ! -e "${ROOT}" && ! -e /etc/systemd/system/vpn-gateway.service ]] || { echo "FAIL: leftover files/units"; exit 1; }
  [[ -z "$(docker ps --all --quiet --filter name='^/(gateway|shadowsocks-ss|shadowsocks-ws)$')" ]] || { echo "FAIL: leftover containers"; exit 1; }
  [[ -z "$(docker volume ls --quiet --filter name='^(gateway|shadowsocks-ws)$')" ]] || { echo "FAIL: leftover volumes"; exit 1; }
  echo "OK: uninstall.sh"
fi

echo "OK: all"
EOL
