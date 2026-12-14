#!/usr/bin/env bash

set -o errexit
set -o pipefail
set -o nounset
umask 077

# Usage: ./test.sh unit | ./test.sh nordvpn|custom ss|ws|all
VPN="" CHANNELS=""
if [[ $# -eq 1 && "${1}" == "unit" ]]; then
  MODE="unit"
elif [[ $# -eq 2 && "${1}" =~ ^(nordvpn|custom)$ && "${2}" =~ ^(ss|ws|all)$ ]]; then
  MODE="live" VPN="${1}" CHANNELS=" ${2} "
  if [[ "${2}" == "all" ]]; then CHANNELS=" ss ws "; fi
else
  echo "Usage: ${0} unit | ${0} nordvpn|custom ss|ws|all" >&2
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
  local gw_start="${tmp_dir}/start_nv.sh" wg_start="${tmp_dir}/start_wg.sh" r_reset="${tmp_dir}/reset.sh" r_check="${tmp_dir}/check.sh"
  write_gateway_start_script nordvpn "${gw_start}"
  write_gateway_start_script custom "${wg_start}"
  awk -v q="'" -v f1="${r_reset}" -v f2="${r_check}" '
    BEGIN { pat = "bash -s\"? <<" q "EOL" q "$"; idx = 0; on = 0 }
    !on && $0 ~ pat { idx++; on = 1; next }
    on && $0 == "EOL" { on = 0; next }
    on { if (idx == 1) print > f1; else if (idx == 2) print > f2 }
  ' "${SCRIPT_DIR}/test.sh"
  [[ -s "${r_reset}" && -s "${r_check}" ]]
  bash -n "${gw_start}" "${wg_start}" "${r_reset}" "${r_check}"
  ok "bash -n on repo and embedded scripts"

  if command -v shellcheck >/dev/null 2>&1; then
    shellcheck --shell=bash --severity=style "${SCRIPT_DIR}/install.sh" "${SCRIPT_DIR}/test.sh" "${gw_start}" "${wg_start}" "${r_reset}" "${r_check}"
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

  # 3. port_in_use + embedded NordVPN & Custom VPN start.sh + compile_wireguard tests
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
case "$*" in
  "-4 route show default") echo "default via 172.17.0.1 dev mocketh0" ;;
  *addr\ show*) echo "2: mocketh0 inet 172.17.0.2/16 brd 172.17.255.255 scope global mocketh0" ;;
  *"route show dev mocketh0 proto kernel scope link"*) [[ -z "${MOCK_OVERLAP-}" ]] || echo "172.17.0.0/16 src 172.17.0.2" ;;
esac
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
  cat >"${gw_dir}/wg" <<'SH'
#!/usr/bin/env bash
if [[ "${1-}" == "pubkey" ]]; then echo "DERIVEDPUBKEY12345678901234567890123456789A="; fi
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
    : >"${GW_LOG}"; if MOCK_ACCT="timeout" login || grep -q 'nordvpn logout' "${GW_LOG}"; then return 1; fi
    : >"${GW_LOG}"; if MOCK_ACCT="token_timeout" login || grep -q 'nordvpn logout' "${GW_LOG}"; then return 1; fi
    : >"${GW_LOG}"; MOCK_ACCT="logged_out" login
    grep -Fq 'nordvpn logout --persist-token' "${GW_LOG}"
    grep -Fq "nordvpn login --token tok'123" "${GW_LOG}"
    : >"${GW_LOG}"; rm -f -- "${GW_LOG}.allow"
    ALLOW_TCP="12345 23456" ALLOW_UDP="12345" configure
    grep -Fq 'nordvpn set lan-discovery off' "${GW_LOG}"
    grep -Fq 'nordvpn set routing on' "${GW_LOG}"
    grep -Fq 'nordvpn allowlist add port 12345 protocol TCP' "${GW_LOG}"
  }
  ( run_gw_test )
  ok "embedded NordVPN start.sh guard(), read_token(), login(), and configure()"

  local wg_priv="EBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBA="
  local wg_pub="ICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICA="
  local wg_psk="MDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDA="
  run_wg_test() {
    local PATH="${gw_dir}:${orig_path}" GW_LOG="${tmp_dir}/wg.log" GW_NFT="${tmp_dir}/wg.nft"
    export GW_LOG GW_NFT
    local cfg="${tmp_dir}/wg.conf" compiled="${tmp_dir}/wg.data" compiled_dom="${tmp_dir}/wg.dom.data" compiled_psk="${tmp_dir}/wg.psk.data"
    cat >"${cfg}" <<WG
[Interface]
PrivateKey = ${wg_priv}
Address = 10.66.0.2/32, fc00:bbbb::2/128
DNS = 9.9.9.9, 2620:fe::fe
PreUp = touch ${tmp_dir}/pwn_wg
[Peer]
PublicKey = ${wg_pub}
Endpoint = 198.51.100.5:51820
AllowedIPs = 0.0.0.0/1, 128.0.0.0/1, ::/0
WG
    DOCKER_SUBNETS="172.17.0.0/16" compile_wireguard "${cfg}"
    [[ "${CV_ENDPOINT}" == "198.51.100.5:51820" && ! -e "${tmp_dir}/pwn_wg" ]]
    printf '%s\n' "${CV_COMPILED}" >"${compiled}"

    sed 's|198.51.100.5:51820|vpn.example.com:51820|' "${cfg}" >"${cfg}.dom"
    DOCKER_SUBNETS="172.17.0.0/16" compile_wireguard "${cfg}.dom"
    printf '%s\n' "${CV_COMPILED}" >"${compiled_dom}"

    printf '[Interface]\nPrivateKey = %s\nAddress = 10.66.0.2/24\n[Peer]\nPublicKey = %s\nPresharedKey = %s\nEndpoint = 198.51.100.5:51820\nAllowedIPs = 0.0.0.0/0\nPersistentKeepalive = off\n' \
      "${wg_priv}" "${wg_pub}" "${wg_psk}" >"${cfg}.psk"
    DOCKER_SUBNETS="172.17.0.0/16" compile_wireguard "${cfg}.psk"
    printf '%s\n' "${CV_COMPILED}" >"${compiled_psk}"

    # Multi-peer valid split default (0.0.0.0/1 + 128.0.0.0/1)
    printf '[Interface]\nPrivateKey = %s\nAddress = 10.66.0.2/32\n[Peer]\nPublicKey = %s\nEndpoint = 198.51.100.5:51820\nAllowedIPs = 0.0.0.0/1\n[Peer]\nPublicKey = %s\nEndpoint = 198.51.100.6:51820\nAllowedIPs = 128.0.0.0/1\n' \
      "${wg_priv}" "${wg_pub}" "${wg_psk}" >"${cfg}.mp"
    DOCKER_SUBNETS=$'172.17.0.0/16\n172.18.0.0/16' compile_wireguard "${cfg}.mp"
    [[ "${CV_ENDPOINT}" == "198.51.100.5:51820 198.51.100.6:51820" ]]

    # Invalid configs must all be rejected on the host
    local bad_idx=0 bad_body
    for bad_body in \
      "$(printf '[Interface]\nPrivateKey = %s\nAddress = 10.66.0.2/32\nJc = 4\n[Peer]\nPublicKey = %s\nEndpoint = 198.51.100.5:51820\nAllowedIPs = 0.0.0.0/0\n' "${wg_priv}" "${wg_pub}")" \
      "$(printf '[Interface]\nPrivateKey = %s\nAddress = 10.66.0.2/32\n[Peer]\nPublicKey = %s\nEndpoint = [2001:db8::1]:51820\nAllowedIPs = 0.0.0.0/0\n' "${wg_priv}" "${wg_pub}")" \
      "$(printf '[Interface]\nPrivateKey = %s\nAddress = 10.66.0.2/32\n[Peer]\nPublicKey = %s\nEndpoint = localhost.:51820\nAllowedIPs = 0.0.0.0/0\n' "${wg_priv}" "${wg_pub}")" \
      "$(printf '[Interface]\nPrivateKey = %s\nAddress = 10.66.0.2/32\nDNS = 10.64.0.1:53\n[Peer]\nPublicKey = %s\nEndpoint = 198.51.100.5:51820\nAllowedIPs = 0.0.0.0/0\n' "${wg_priv}" "${wg_pub}")" \
      "$(printf '[Interface]\nPrivateKey = %s\nAddress = 10.66.0.2/32\nDNS = ::/0\n[Peer]\nPublicKey = %s\nEndpoint = 198.51.100.5:51820\nAllowedIPs = 0.0.0.0/0\n' "${wg_priv}" "${wg_pub}")" \
      "$(printf '[Interface]\nPrivateKey = %s\nAddress = 10.66.0.2/32, 10.0.0.3:24\n[Peer]\nPublicKey = %s\nEndpoint = 198.51.100.5:51820\nAllowedIPs = 0.0.0.0/0\n' "${wg_priv}" "${wg_pub}")" \
      "$(printf '[Interface]\nPrivateKey = %s\nAddress = 10.66.0.2/32\n[Peer]\nPublicKey = %s\nEndpoint = 198.51.100.5:51820\nAllowedIPs = 10.0.0.0/8\n' "${wg_priv}" "${wg_pub}")" \
      "$(printf '[Interface]\nPrivateKey = %s\nAddress = 172.18.0.5/32\n[Peer]\nPublicKey = %s\nEndpoint = 198.51.100.5:51820\nAllowedIPs = 0.0.0.0/0\n' "${wg_priv}" "${wg_pub}")" \
      "$(printf '[Interface]\nPrivateKey = %s\nAddress = 10.66.0.2/32\n[Peer]\nPublicKey = DERIVEDPUBKEY12345678901234567890123456789A=\nEndpoint = 198.51.100.5:51820\nAllowedIPs = 0.0.0.0/0\n' "${wg_priv}")" \
      "$(printf '[Interface]\nPrivateKey = %s\nAddress = 10.66.0.2/32\n[Peer]\nPublicKey = %s\nEndpoint = 10.66.0.2:51820\nAllowedIPs = 0.0.0.0/0\n' "${wg_priv}" "${wg_pub}")" \
      "$(printf '[Interface]\nPrivateKey = %s\nAddress = 10.66.0.2/32\n[Peer]\nPublicKey = %s\nEndpoint = 198.51.100.5:51820\nAllowedIPs = 0.0.0.0/1\n[Peer]\nPublicKey = %s\nEndpoint = 198.51.100.6:51820\nAllowedIPs = 128.0.0.0/1\n' "${wg_priv}" "${wg_pub}" "${wg_pub}")" \
      "$(printf '[Interface]\nPrivateKey = %s\nAddress = 10.66.0.2/32\n[Peer]\nPublicKey = %s\nEndpoint = 198.51.100.5:51820\nAllowedIPs = 0.0.0.0/0\n[Peer]\nPublicKey = %s\nEndpoint = 198.51.100.6:51820\nAllowedIPs = 0.0.0.0/0\n' "${wg_priv}" "${wg_pub}" "${wg_psk}")"; do
      bad_idx=$((bad_idx + 1))
      printf '%s\n' "${bad_body}" >"${cfg}.bad${bad_idx}"
      if DOCKER_SUBNETS=$'172.17.0.0/16\n172.18.0.0/16' compile_wireguard "${cfg}.bad${bad_idx}" 2>/dev/null; then return 1; fi
    done

    # Container start.sh load_wg(), guard(), and connect_wg() runtime checks
    # shellcheck source=/dev/null
    source "${wg_start}"
    STATUS="${tmp_dir}/wg.status"
    CONFIG="${compiled}" load_wg
    [[ "${HAS_DOMAIN_ENDPOINT}" -eq 0 && "${DNS_SERVERS[0]}" == "9.9.9.9" && "${PEER_PUBS[0]}" == "${wg_pub}" && -z "${PEER_PSKS[0]}" && "${PEER_EPS[0]}" == "198.51.100.5:51820" && "${PEER_ALLOWEDS[0]}" == "0.0.0.0/1, 128.0.0.0/1" && "${PEER_KAS[0]}" == "25" ]]
    : >"${GW_LOG}"
    ALLOW_TCP="61234" ALLOW_UDP="61234" HOST_MTU="1460" guard
    grep -Fq 'input { type filter hook input priority 0; policy drop; }' "${GW_NFT}"
    grep -Fq 'input iifname "lo" accept' "${GW_NFT}"
    grep -Fq 'input iifname != { lo, wg0 } ct mark 0x1 accept' "${GW_NFT}"
    grep -Fq 'fib daddr . iif type local' "${GW_NFT}"
    grep -Fq 'postrouting { type filter hook postrouting priority 0; policy drop; }' "${GW_NFT}"
    grep -Fq 'ct state invalid,untracked drop' "${GW_NFT}"
    grep -Fq 'ip rule add iif lo from 172.17.0.2/32 lookup main priority 32050' "${GW_LOG}"
    grep -Fq 'ip route replace blackhole default metric 1000 table 51820' "${GW_LOG}"
    grep -Fq 'ip rule add not fwmark 0xe1f1 lookup 51820 priority 32500' "${GW_LOG}"
    if grep -q 'uidrange' "${GW_LOG}"; then return 1; fi

    CONFIG="${compiled_psk}" load_wg
    [[ "${NETS[0]}" == "10.66.0.0/24" && "${PEER_PSKS[0]}" == "${wg_psk}" && "${PEER_KAS[0]}" == "0" && "${#DNS_SERVERS[@]}" -eq 0 ]]

    CONFIG="${compiled_dom}" load_wg
    [[ "${HAS_DOMAIN_ENDPOINT}" -eq 1 ]]
    : >"${GW_LOG}"
    RESOLVE_UID=999 ALLOW_TCP="61234" ALLOW_UDP="" guard
    grep -Fq 'uidrange 999-999 to 1.1.1.1/32 lookup main priority 32100' "${GW_LOG}"
    grep -Fq 'meta skuid 999 ip daddr { 1.1.1.1, 8.8.8.8 } udp dport 53' "${GW_NFT}"

    # Runtime overlap & self-key guards in connect_wg()
    local cw_out=""
    CONFIG="${compiled}" load_wg
    : >"${GW_LOG}"
    if cw_out="$(MOCK_OVERLAP=1 connect_wg 2>&1)"; then return 1; fi
    grep -Fq 'overlaps container subnet' <<<"${cw_out}"
    grep -q '^connecting ' "${STATUS}"
    if grep -q 'ip link add' "${GW_LOG}"; then return 1; fi
    PEER_PUBS=("DERIVEDPUBKEY12345678901234567890123456789A=")
    : >"${GW_LOG}"
    if cw_out="$(connect_wg 2>&1)"; then return 1; fi
    grep -Fq 'Peer PublicKey matches PrivateKey' <<<"${cw_out}"
    if grep -q 'ip link add' "${GW_LOG}"; then return 1; fi
  }
  ( run_wg_test )
  ok "compile_wireguard() and Custom VPN start.sh load_wg(), guard(), and connect_wg()"

  # 4. Dry-run installer E2E (NordVPN, 1.0 migration, Custom VPN, switch, failure guards)
  local st="${tmp_dir}/st"
  mkdir -p -- "${st}"
  printf '#!/usr/bin/env bash\n[[ "$*" != *"route get"* ]] || echo "1.1.1.1 via 192.0.2.1 dev eth0 src 203.0.113.10 uid 0"\n' >"${st}/ip"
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
    local rc=0 wd="${5:-${tmp_dir}}"
    ( cd "${wd}" && env PATH="${st}:${orig_path}" VPN_ROOT="${1}" VPN_SYSTEMD="${2}" VPN_SKIP_ROOT_CHECK=1 \
      VPN_LOCK_FILE="${1}.lock" E2E_LOG="${3}" bash "${SCRIPT_DIR}/install.sh" <<<"${4}" >"${3}.out" 2>&1 ) || rc=$?
    return "${rc}"
  }

  local r1="${tmp_dir}/r1" s1="${tmp_dir}/s1" l1="${tmp_dir}/l1"
  mkdir -p -- "${s1}"
  run_inst "${r1}" "${s1}" "${l1}" "Nvpn.example.com"$'\n'"YY1"$'\n'"8443"$'\n'"YY1"$'\n'"Y1"$'\n'"https://example.org/ok"$'\n'"1"$'\n'"tok12345"$'\n'"YUnited States"$'\n' || { cat "${l1}.out" >&2; exit 1; }
  eq "E2E A: domain" "$(cat "${r1}/settings/public")" "vpn.example.com"
  eq "E2E A: vpn=nordvpn" "$(cat "${r1}/settings/vpn")" "nordvpn"
  has_s "E2E A: SS replay reject" "$(cat "${r1}/data/shadowsocks-ss.json")" "policy: reject"
  has_s "E2E A: WS persist: false" "$(cat "${r1}/data/shadowsocks-ws.json")" "persist: false"
  has_s "E2E A: WS redirect" "$(cat "${r1}/data/shadowsocks-ws.json")" "https://example.org/ok"
  has_s "E2E A: WS Nginx header" "$(cat "${r1}/data/shadowsocks-ws.json")" "nginx/1.27.4"
  has_s "E2E A: gateway caps" "$(cat "${s1}/vpn-gateway.service")" "--cap-drop ALL --cap-add NET_ADMIN --cap-add NET_RAW --cap-add SETGID"
  has_s "E2E A: nordvpn CHOWN" "$(cat "${s1}/vpn-gateway.service")" "--cap-add CHOWN"
  has_s "E2E A: gateway GROUP" "$(cat "${s1}/vpn-gateway.service")" '--env "GROUP=United States"'
  has_s "E2E A: WS --read-only" "$(cat "${s1}/vpn-gateway-shadowsocks-ws.service")" "--read-only"
  has_s "E2E A: WS non-root user" "$(cat "${s1}/vpn-gateway-shadowsocks-ws.service")" "--user 65534:65534"
  has_s "E2E A: WS volume chown" "$(cat "${l1}")" "--entrypoint chown ghcr.io/give-me/outlinecaddy:latest -hR 65534:65534 /data"
  if ! grep -q NET_BIND_SERVICE "${s1}/vpn-gateway-shadowsocks-ws.service"; then ok "E2E A: WS no NET_BIND_SERVICE"; else bad "E2E A: WS no NET_BIND_SERVICE"; fi
  if ! grep -q tok12345 "${l1}" "${r1}/bin/uninstall.sh"; then ok "E2E A: token off docker CLI & uninstall"; else bad "E2E A: token off docker CLI & uninstall"; fi
  if ! grep -q -- "--revoke-token" "${r1}/bin/uninstall.sh" &&
    grep -q "image inspect localhost/vpn-gateway/nordvpn" "${r1}/bin/uninstall.sh" &&
    grep -q "volume inspect gateway" "${r1}/bin/uninstall.sh" &&
    grep -q 'elif \[ -f ' "${r1}/bin/uninstall.sh" &&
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
  eq "E2E A: perms (root/nv/ss/ws/guide/reinstall/uninstall)" \
    "$(mode_of "${r1}")/$(mode_of "${r1}/settings/nordvpn")/$(mode_of "${r1}/data/shadowsocks-ss.json")/$(mode_of "${r1}/data/shadowsocks-ws.json")/$(mode_of "${r1}/guide.txt")/$(mode_of "${r1}/bin/reinstall.sh")/$(mode_of "${r1}/bin/uninstall.sh")" \
    "700/600/400/400/600/700/700"

  # Scenario B: 1.0 live upgrade (settings/gateway -> settings/nordvpn + settings/vpn, 0644 -> 0600, preserve SS, drop WS)
  mv -- "${r1}/settings/nordvpn" "${r1}/settings/gateway"
  rm --force -- "${r1}/settings/vpn"
  chmod -- 644 "${r1}/settings/shadowsocks-ss" "${r1}/settings/shadowsocks-ws" "${r1}/settings/gateway"
  local orig_sec l1b="${tmp_dir}/l1b"
  orig_sec="$(grep '^secret=' "${r1}/settings/shadowsocks-ss")"
  : >"${l1b}.logged_in"
  run_inst "${r1}" "${s1}" "${l1b}" "YYNYN" || { cat "${l1b}.out" >&2; exit 1; }
  eq "E2E B: 1.0 migrated vpn=nordvpn" "$(cat "${r1}/settings/vpn")" "nordvpn"
  chk "E2E B: 1.0 migrated gateway->nordvpn" test -f "${r1}/settings/nordvpn" -a ! -e "${r1}/settings/gateway"
  eq "E2E B: tightened SS mode" "$(mode_of "${r1}/settings/shadowsocks-ss")" "600"
  eq "E2E B: preserved SS secret" "$(grep '^secret=' "${r1}/settings/shadowsocks-ss")" "${orig_sec}"
  chk "E2E B: removed disabled WS" test ! -e "${r1}/settings/shadowsocks-ws" -a ! -e "${r1}/data/shadowsocks-ws.json" -a ! -e "${s1}/vpn-gateway-shadowsocks-ws.service"

  # Scenarios C, D, E: 0-channel fail, busy 443 skip, corrupted legacy gateway settings non-destructive abort
  mkdir -p -- "${tmp_dir}/s2" "${tmp_dir}/s3" "${tmp_dir}/r4/settings" "${tmp_dir}/r4/data" "${tmp_dir}/s4"
  if run_inst "${tmp_dir}/r2" "${tmp_dir}/s2" "${tmp_dir}/l2" "Nvpn.example.com"$'\n'"NN"; then bad "E2E C"
  else has_s "E2E C: 0 channels fail fast" "$(cat "${tmp_dir}/l2.out")" "At least one channel must be enabled"; fi

  MOCK_BUSY_PORT=443 run_inst "${tmp_dir}/r3" "${tmp_dir}/s3" "${tmp_dir}/l3" "Nvpn.example.com"$'\n'"YN1"$'\n'"tok99999"$'\n'"N" || { cat "${tmp_dir}/l3.out" >&2; exit 1; }
  chk "E2E D: busy 443 skips WS" test -f "${tmp_dir}/r3/data/shadowsocks-ss.json" -a ! -e "${tmp_dir}/r3/data/shadowsocks-ws.json"

  # Default WS fallback 404 when custom status code is declined
  mkdir -p -- "${tmp_dir}/s3w"
  run_inst "${tmp_dir}/r3w" "${tmp_dir}/s3w" "${tmp_dir}/l3w" "Nvpn.example.com"$'\n'"NYNN1"$'\n'"tok88888"$'\n'"N" || { cat "${tmp_dir}/l3w.out" >&2; exit 1; }
  has_s "E2E D2: WS default 404 fallback" "$(cat "${tmp_dir}/r3w/data/shadowsocks-ws.json")" "status_code: 404"

  printf 'vpn.example.com\n' >"${tmp_dir}/r4/settings/public"
  printf 'bad_key=oops\n' >"${tmp_dir}/r4/settings/gateway"
  printf '{"keep":true}\n' >"${tmp_dir}/r4/data/shadowsocks-ws.json"
  if run_inst "${tmp_dir}/r4" "${tmp_dir}/s4" "${tmp_dir}/l4" "YYNNY"; then bad "E2E E"
  else
    if [[ -f "${tmp_dir}/r4/data/shadowsocks-ws.json" && ! -e "${tmp_dir}/r4/settings/shadowsocks-ss" ]] &&
      ! grep -q "systemctl stop" "${tmp_dir}/l4" && grep -Fq "Unexpected key 'bad_key'" "${tmp_dir}/l4.out"; then
      ok "E2E E: abort preserves live WS and skips stop"
    else
      bad "E2E E: abort preserves live WS and skips stop"
    fi
  fi

  # Scenario F: Custom VPN (bad local conf fallback, BOM/CRLF strip, delete-original prompt, switch custom -> nordvpn)
  local r5="${tmp_dir}/r5" s5="${tmp_dir}/s5" l5="${tmp_dir}/l5" wd5="${tmp_dir}/wd5"
  mkdir -p -- "${s5}" "${wd5}"
  printf '[Interface]\nPrivateKey = %s\nAddress = 10.66.0.2/32\nJc = 4\n[Peer]\nPublicKey = %s\nEndpoint = 198.51.100.5:51820\nAllowedIPs = 0.0.0.0/0\n' \
    "${wg_priv}" "${wg_pub}" >"${wd5}/bad.conf"
  printf '\xEF\xBB\xBF[Interface]\r\nPrivateKey = %s\r\nAddress = 10.66.0.2/32\r\n[Peer]\r\nPublicKey = %s\r\nEndpoint = 198.51.100.5:51820\r\nAllowedIPs = 0.0.0.0/0\r\n' \
    "${wg_priv}" "${wg_pub}" >"${tmp_dir}/good.conf"
  run_inst "${r5}" "${s5}" "${l5}" "YYN2"$'\n'"Y${tmp_dir}/good.conf"$'\n'"Y" "${wd5}" || { cat "${l5}.out" >&2; exit 1; }
  eq "E2E F: vpn=custom" "$(cat "${r5}/settings/vpn")" "custom"
  eq "E2E F: custom conf & data modes" "$(mode_of "${r5}/settings/custom")/$(mode_of "${r5}/data/custom")" "600/600"
  chk "E2E F: removed original conf on Y" test ! -e "${tmp_dir}/good.conf"
  if ! grep -q "No custom VPN config files" "${l5}.out" && [[ "$(head -n 1 "${r5}/settings/custom")" == "[Interface]" ]]; then
    ok "E2E F: bad conf fallback & BOM/CRLF cleanup"
  else
    bad "E2E F: bad conf fallback & BOM/CRLF cleanup"
  fi
  has_s "E2E F: custom unit mounts data/custom" "$(cat "${s5}/vpn-gateway.service")" "source=${r5}/data/custom,destination=/config,readonly"
  has_s "E2E F: custom unit shared caps" "$(cat "${s5}/vpn-gateway.service")" "--cap-drop ALL --cap-add NET_ADMIN --cap-add NET_RAW --cap-add SETGID"
  has_s "E2E F: custom unit SETUID" "$(cat "${s5}/vpn-gateway.service")" "--cap-add SETUID"
  has_s "E2E F: custom unit rp_filter" "$(cat "${s5}/vpn-gateway.service")" "rp_filter=2"
  sh -n "${r5}/bin/uninstall.sh"
  if command -v shellcheck >/dev/null 2>&1; then shellcheck --shell=sh --severity=style "${r5}/bin/uninstall.sh"; fi
  ok "E2E F: custom uninstall.sh syntax and shellcheck"
  local orig_cv_hash
  orig_cv_hash="$(cksum "${r5}/settings/custom")"
  run_inst "${r5}" "${s5}" "${tmp_dir}/l5r" "YYYY" || { cat "${tmp_dir}/l5r.out" >&2; exit 1; }
  eq "E2E F: reuse custom preserves settings/custom" "$(cksum "${r5}/settings/custom")" "${orig_cv_hash}"
  run_inst "${r5}" "${s5}" "${tmp_dir}/l5b" "YYN1"$'\n'"tok_sw"$'\n'"N" || { cat "${tmp_dir}/l5b.out" >&2; exit 1; }
  eq "E2E F: switch custom->nordvpn" "$(cat "${r5}/settings/vpn")" "nordvpn"
  chk "E2E F: switch cleaned custom conf & data" test -f "${r5}/settings/nordvpn" -a ! -e "${r5}/settings/custom" -a ! -e "${r5}/data/custom"
  mkdir -p -- "${tmp_dir}/wd5b"
  printf '[Interface]\nPrivateKey = %s\nAddress = 10.66.0.2/32\n[Peer]\nPublicKey = %s\nEndpoint = 198.51.100.5:51820\nAllowedIPs = 0.0.0.0/0\n' \
    "${wg_priv}" "${wg_pub}" >"${tmp_dir}/wd5b/a.conf"
  cp -- "${tmp_dir}/wd5b/a.conf" "${tmp_dir}/wd5b/b.conf"
  run_inst "${r5}" "${s5}" "${tmp_dir}/l5c" "YYN2"$'\n'"1"$'\n'"N" "${tmp_dir}/wd5b" || { cat "${tmp_dir}/l5c.out" >&2; exit 1; }
  eq "E2E F: switch nordvpn->custom" "$(cat "${r5}/settings/vpn")" "custom"
  chk "E2E F: switch cleaned nordvpn & kept conf on N" test ! -e "${r5}/settings/nordvpn" -a -f "${r5}/settings/custom" -a -f "${r5}/data/custom" -a -f "${tmp_dir}/wd5b/a.conf"

  printf '\nSummary: %d passed, %d failed\n' "${pass}" "${fail}"
  (( fail == 0 ))
}

if [[ "${MODE}" == "unit" ]]; then
  run_unit
  exit 0
fi

#-------------
# Live VM test
#-------------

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

VM="${VM-}" TOKEN="${TOKEN-}" CUSTOM_CONF="${CUSTOM_CONF-}" DOMAIN="${DOMAIN-}"
setting VM "Virtual machine as user@host"
if [[ "${VPN}" == "nordvpn" ]]; then
  setting TOKEN "NordVPN token" 1
else
  setting CUSTOM_CONF "Path to custom VPN config file"
  [[ -f "${CUSTOM_CONF}" ]] || { echo "FAIL: custom VPN config not found: ${CUSTOM_CONF}" >&2; exit 1; }
fi
if [[ "${CHANNELS}" == *" ws "* ]]; then
  setting DOMAIN "Domain of the virtual machine"
  DOMAIN="${DOMAIN%.}"
  [[ "${DOMAIN}" == *.* && ! "${DOMAIN}" =~ ^[0-9.]+$ && "${DOMAIN}" =~ ^[A-Za-z0-9.-]+$ ]] || {
    echo "FAIL: invalid DOMAIN: ${DOMAIN}" >&2; exit 1
  }
fi

SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ServerAliveInterval=15 -o ServerAliveCountMax=3)
SSH=(ssh "${SSH_OPTS[@]}" "${VM}")
SSH_N=(ssh -n "${SSH_OPTS[@]}" "${VM}")
SSH_CLEANUP=(ssh -n -o StrictHostKeyChecking=accept-new -o BatchMode=yes -o ConnectTimeout=5 "${VM}")
REMOTE_STAGE=""
cleanup_remote() {
  [[ -z "${REMOTE_STAGE}" ]] || "${SSH_CLEANUP[@]}" \
    "sudo --non-interactive rm --recursive --force -- $(printf '%q' "${REMOTE_STAGE}")" >/dev/null 2>&1 || :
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
if [[ "${VPN}" == "nordvpn" ]]; then answers+="1"$'\n'"${TOKEN}"$'\n'"N"
else answers+="2"$'\n'"YY"; fi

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

# Stage install.sh (and custom.conf) into a 0700 temp directory and run via bash -c
REMOTE_STAGE="$("${SSH_N[@]}" 'sudo --non-interactive bash -c "umask 077 && mktemp -d /tmp/vpn-gateway-test.XXXXXX"')"
if [[ ! "${REMOTE_STAGE}" =~ ^/tmp/vpn-gateway-test\.[A-Za-z0-9]+$ ]]; then
  echo "FAIL: invalid remote stage path: ${REMOTE_STAGE}" >&2; REMOTE_STAGE=""; exit 1
fi
"${SSH[@]}" "sudo --non-interactive tee $(printf '%q' "${REMOTE_STAGE}/install.sh") >/dev/null && sudo --non-interactive chmod 600 $(printf '%q' "${REMOTE_STAGE}/install.sh")" <"${SCRIPT_DIR}/install.sh"
if [[ "${VPN}" == "custom" ]]; then
  "${SSH[@]}" "sudo --non-interactive tee $(printf '%q' "${REMOTE_STAGE}/custom.conf") >/dev/null && sudo --non-interactive chmod 600 $(printf '%q' "${REMOTE_STAGE}/custom.conf")" <"${CUSTOM_CONF}"
fi
"${SSH[@]}" "sudo --non-interactive env TERM=xterm REMOTE_STAGE=$(printf '%q' "${REMOTE_STAGE}") bash -c 'set -o errexit; cd -- \"\${REMOTE_STAGE}\"; script=\"\$(cat -- install.sh)\"; rm --force -- install.sh; bash -c \"\${script}\"'" <<<"${answers}"

re_answers="Y"
if [[ "${CHANNELS}" == *" ss "* ]]; then re_answers+="Y"; else re_answers+="N"; fi
if [[ "${CHANNELS}" == *" ws "* ]]; then re_answers+="YNN"; fi
if [[ "${VPN}" == "nordvpn" ]]; then re_answers+="YN"; else re_answers+="YY"; fi

"${SSH[@]}" "sudo --non-interactive env \
  VPN=$(kv_quote "${VPN}") \
  CHANNELS=$(kv_quote "${CHANNELS}") \
  DOMAIN=$(kv_quote "${DOMAIN}") \
  ROOT=$(kv_quote "${ROOT}") \
  RE_ANSWERS=$(kv_quote "${re_answers}") \
  TEST_LOCAL_WG=$(kv_quote "${TEST_LOCAL_WG:-0}") \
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
  local url host_ip gw_ip ss_ip answer="" listening=0
  host_ip="$(curl -4 -fsS -m 15 https://api.ipify.org 2>/dev/null || :)"
  gw_ip="$(docker exec gateway sh -c 'curl -4 -fsS -m 15 https://api.ipify.org 2>/dev/null || curl -4 -fsS -m 15 https://ifconfig.me 2>/dev/null' || :)"
  url="$(grep -m 1 -o 'ss://[^ ]*' "${ROOT}/guide.txt" | sed 's|@[^:]*:|@127.0.0.1:|; s|/?prefix=[^#]*||')"
  docker rm --force sslocal >/dev/null 2>&1 || :
  docker run --rm --detach --name sslocal --net host ghcr.io/shadowsocks/sslocal-rust:latest \
    sslocal -U --server-url "${url}" --local-addr 127.0.0.1:1080 >/dev/null
  for _ in $(seq 1 15); do
    if [[ -n "$(ss -H -tln 'sport = :1080' 2>/dev/null || :)" ]]; then listening=1; break; fi
    sleep 1
  done
  (( listening )) || { echo "FAIL: sslocal did not listen"; docker logs sslocal || :; exit 1; }
  if [[ "${VPN}" == "nordvpn" ]]; then
    answer="$(curl -4 -s -m 15 --socks5-hostname 127.0.0.1:1080 https://api.nordvpn.com/v1/helpers/ips/insights || :)"
  fi
  ss_ip="$(curl -4 -fsS -m 15 --socks5-hostname 127.0.0.1:1080 https://api.ipify.org 2>/dev/null || curl -4 -fsS -m 15 --socks5-hostname 127.0.0.1:1080 https://ifconfig.me 2>/dev/null || :)"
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
  if [[ -n "${host_ip}" && -n "${ss_ip}" && "${ss_ip}" == "${gw_ip}" ]] &&
    { [[ "${ss_ip}" != "${host_ip}" ]] || [[ "${VPN}" == "custom" && "${TEST_LOCAL_WG}" == "1" ]]; } &&
    { [[ "${VPN}" != "nordvpn" ]] || grep --quiet '"protected":true' <<<"${answer}"; }; then
    echo "OK: ss TCP+UDP (host=${host_ip}, tunnel=${ss_ip})"
  else
    echo "FAIL: ss (host=${host_ip}, gw=${gw_ip}, tunnel=${ss_ip}, insights=${answer})"; exit 1
  fi
}

check_ws() {
  local key_path tcp_path udp_path body path code codes=()
  key_path="$(load_setting "${ROOT}/settings/shadowsocks-ws" key_path)"
  tcp_path="$(load_setting "${ROOT}/settings/shadowsocks-ws" tcp_path)"
  udp_path="$(load_setting "${ROOT}/settings/shadowsocks-ws" udp_path)"
  grep --quiet "ssconf://${DOMAIN}/${key_path}" "${ROOT}/guide.txt" || { echo "FAIL: missing ssconf URL"; exit 1; }
  for _ in $(seq 1 12); do
    body="$(curl -4 -fsS -m 15 --resolve "${DOMAIN}:443:127.0.0.1" "https://${DOMAIN}/${key_path}" 2>/dev/null || :)"
    if grep --quiet '^transport:' <<<"${body}"; then
      codes=()
      for path in "${tcp_path}" "${udp_path}"; do
        code="$(curl -4 -sS -o /dev/null -w '%{http_code}' --http1.1 -m 5 --resolve "${DOMAIN}:443:127.0.0.1" \
          -H "Connection: Upgrade" -H "Upgrade: websocket" -H "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==" -H "Sec-WebSocket-Version: 13" \
          "https://${DOMAIN}/${path}" 2>/dev/null || :)"
        codes+=("${code}")
      done
      if [[ "${codes[0]-}" == "101" && "${codes[1]-}" == "101" ]]; then
        code="$(curl -4 -sS -o /dev/null -w '%{http_code}' -m 5 --resolve "${DOMAIN}:443:127.0.0.1" "https://${DOMAIN}/not-found-probe" 2>/dev/null || :)"
        [[ "${code}" == "404" ]] || { echo "FAIL: ws fallback status=${code:-none} (want 404)"; exit 1; }
        echo "OK: ws (tcp=101, udp=101, fallback=404)"; return 0
      fi
    fi
    sleep 10
  done
  echo "FAIL: ws (tcp=${codes[0]:-none}, udp=${codes[1]:-none})"; docker logs --tail 20 shadowsocks-ws || :; exit 1
}

check_channels() {
  check_containers
  if [[ "${CHANNELS}" == *" ss "* ]]; then check_ss; fi
  if [[ "${CHANNELS}" == *" ws "* ]]; then check_ws; fi
}

check_channels
vpn_conf="${ROOT}/settings/nordvpn"
if [[ "${VPN}" == "custom" ]]; then vpn_conf="${ROOT}/settings/custom"; fi
[[ "$(cat "${ROOT}/settings/vpn")" == "${VPN}" && "$(stat -c '%a' "${ROOT}")" == "700" && "$(stat -c '%a' "${vpn_conf}")" == "600" && "$(stat -c '%a' "${ROOT}/guide.txt")" == "600" ]] || { echo "FAIL: permissions"; exit 1; }
if [[ "${VPN}" == "custom" ]]; then [[ "$(stat -c '%a' "${ROOT}/data/custom")" == "600" ]] || { echo "FAIL: data/custom permissions"; exit 1; }; fi
if [[ "${CHANNELS}" == *" ss "* ]]; then [[ "$(stat -c '%a' "${ROOT}/data/shadowsocks-ss.json")" == "400" && "$(docker exec shadowsocks-ss id -u)" == "65534" ]] || { echo "FAIL: ss perms/uid"; exit 1; }; fi
if [[ "${CHANNELS}" == *" ws "* ]]; then [[ "$(stat -c '%a' "${ROOT}/data/shadowsocks-ws.json")" == "400" && "$(docker exec shadowsocks-ws id -u)" == "65534" ]] || { echo "FAIL: ws perms/uid"; exit 1; }; fi
bash -n "${ROOT}/bin/reinstall.sh"
sh -n "${ROOT}/bin/uninstall.sh"
docker exec gateway nft list table inet gateway >/dev/null 2>&1 || docker exec gateway nft list table ip gateway >/dev/null
echo "OK: permissions and leak guard"

if [[ "${VPN}" == "custom" ]]; then
  resolv="$(docker exec gateway cat /etc/resolv.conf 2>/dev/null || :)"
  grep --quiet '^options timeout:1 attempts:2$' <<<"${resolv}" || { echo "FAIL: custom resolv.conf options"; exit 1; }
  docker exec gateway ip link set wg0 down
  if docker exec gateway curl -4 -fsS -m 5 -o /dev/null https://1.1.1.1 2>/dev/null; then
    echo "FAIL: traffic leaked while wg0 was down"; exit 1
  fi
  recovered=0
  for _ in $(seq 1 12); do
    if [[ -n "$(docker exec gateway ip link show dev wg0 up 2>/dev/null)" ]] &&
      docker exec gateway curl -4 -fsS -m 5 -o /dev/null https://1.1.1.1 2>/dev/null; then
      recovered=1; break
    fi
    sleep 5
  done
  (( recovered )) || { echo "FAIL: WireGuard watchdog did not restore wg0"; docker logs --tail 20 gateway; exit 1; }
  echo "OK: WireGuard kill switch and watchdog recovery"
  check_channels
fi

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
