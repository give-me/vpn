#!/bin/bash

set -o errexit
set -o pipefail
set -o nounset
umask 077

TITLE="vpn-gateway"
ROOT="${VPN_ROOT:-/opt/${TITLE}}"
SYSTEMD="${VPN_SYSTEMD:-/etc/systemd/system}"
TASK_TO_REINSTALL="${ROOT}/bin/reinstall.sh"
TASK_TO_UNINSTALL="${ROOT}/bin/uninstall.sh"
GUIDE="" PUBLIC="" DEV="" IP="" DOCKER=""
HOST_MTU=1500 SYSTEMD_VER=0 HAS_COLOR=0
IPV6_SYSCTLS=() DISABLED_CHANNELS=() SERVICES=()
PUBLISH=() ALLOW_TCP=() ALLOW_UDP=() USED_PORTS=() CLEANUP_PATHS=()
CIPHER="chacha20-ietf-poly1305"
YQ_IMAGE="mikefarah/yq:4" # specified for stability
SS_IMAGE="ghcr.io/shadowsocks/ssserver-rust:latest"
WS_IMAGE="ghcr.io/give-me/outlinecaddy:latest"
NV_IMAGE="localhost/${TITLE}/nordvpn"
SS_ID="shadowsocks-ss"
WS_ID="shadowsocks-ws"
NV_ID="gateway"


#############################
###   Helping functions   ###
#############################

#---------------------
# Messages and dialogs
#---------------------

init_color() {
  HAS_COLOR=0
  [[ -t 2 ]] && has tput || return 0
  export TERM="${TERM:-xterm}"
  if tput setaf 1 >/dev/null 2>&1 && tput setaf 2 >/dev/null 2>&1 &&
    tput setaf 6 >/dev/null 2>&1 && tput bold >/dev/null 2>&1 && tput sgr0 >/dev/null 2>&1; then
    HAS_COLOR=1
  fi
}

style() {
  local c="" b="" r=""
  if (( HAS_COLOR )); then c="$(tput setaf "${1}")"; b="$(tput bold)"; r="$(tput sgr0)"; fi
  printf '%s%s%s%s' "${c}" "${2}" "${3:+ ${b}${3}}" "${r}"
}

ask()  { style 6 "${1} " >&2; }
info() { style 2 "${1}" "${2-}"; }
note() { style 2 "${1}" "${2-}" >&2; printf '\n' >&2; }
warn() { style 1 "${1}" "${2-}" >&2; printf '\n' >&2; }
error() { warn "${1}" "${2-}"; exit 1; }
clear_screen() { [[ ! -t 2 ]] || printf '\033[H\033[2J' >&2; }

read_line() {
  local eof=0
  IFS= read -r REPLY || eof=1
  REPLY="${REPLY#"${REPLY%%[! $'\t\r']*}"}"
  REPLY="${REPLY%"${REPLY##*[! $'\t\r']}"}"
  if [[ -z "${REPLY}" ]]; then (( ! eof )) || error "There is no input"; return 1; fi
}

prompt() {
  while :; do
    ask "${1} [and press Enter]:"
    ! read_line || return 0
  done
}

confirm() {
  while :; do
    ask "${1} [Y/N]"
    read -r -s -n 1 || error "There is no input"
    if [[ "${REPLY}" =~ ^[yY]$ ]]; then printf 'Y\n' >&2; return 0; fi
    if [[ "${REPLY}" =~ ^[nN]$ ]]; then printf 'N\n' >&2; return 1; fi
    warn "${REPLY} is a wrong answer"
  done
}

choose() {
  local title="${1}" i=0 idx=""
  local -a choices=()
  shift
  style 6 "${title} [and press Enter]:" >&2
  printf '\n' >&2
  while (( $# >= 2 )); do
    choices[i]="${1}"
    i=$((i + 1))
    printf '%d) %s\n' "${i}" "${2}" >&2
    shift 2
  done
  while :; do
    printf '#? ' >&2
    if read_line; then
      idx="${REPLY#+}"
      if [[ "${idx}" =~ ^0*[1-9][0-9]{0,8}$ ]] && (( 10#${idx} <= ${#choices[@]} )); then
        REPLY="${choices[10#${idx} - 1]}"
        return 0
      fi
    fi
    warn "${REPLY} is a wrong answer"
  done
}

#----------------
# Other functions
#----------------

cleanup() {
  local p
  for p in ${CLEANUP_PATHS[@]+"${CLEANUP_PATHS[@]}"}; do rm --recursive --force -- "${p}" 2>/dev/null || :; done
}

has() { command -v "${1}" >/dev/null 2>&1; }
join_comma() { local s=""; printf -v s ', %s' "$@"; printf '%s' "${s#, }"; }

write_atomic() {
  local dst="${1}" mode="${2}" owner="${3-}" tmp
  [[ ! -L "${dst}" && ( ! -e "${dst}" || -f "${dst}" ) ]] || return 1
  tmp="$(mktemp "$(dirname -- "${dst}")/.${TITLE}.XXXXXX")"
  CLEANUP_PATHS+=("${tmp}")
  if ! cat >"${tmp}" || { [[ -n "${owner}" ]] && ! chown -- "${owner}" "${tmp}"; } ||
    ! chmod -- "${mode}" "${tmp}" || ! mv --force -- "${tmp}" "${dst}"; then
    rm --force -- "${tmp}" 2>/dev/null || :
    return 1
  fi
}

kv_quote()   { local s=${1//\'/\'\\\'\'}; printf "'%s'" "${s}"; }
yaml_quote() { local s=${1//\'/\'\'}; printf "'%s'" "${s}"; }

load_kv() {
  local file="${1}" line trimmed key val allowed k
  shift
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line%$'\r'}"
    trimmed="${line#"${line%%[! $'\t']*}"}"
    [[ -n "${trimmed}" && "${trimmed}" != \#* ]] || continue
    [[ "${line}" == *=* ]] || error "Invalid setting line in ${file}"
    key="${line%%=*}" val="${line#*=}" allowed=0
    for k in "$@"; do if [[ "${key}" == "${k}" ]]; then allowed=1; break; fi; done
    (( allowed )) || error "Unexpected key '${key}' in ${file}"
    if [[ "${val}" == \'*\' ]]; then val="${val#\'}"; val="${val%\'}"; val=${val//\'\\\'\'/\'}; fi
    printf -v "${key}" '%s' "${val}"
  done <"${file}"
}

is_ipv4() {
  [[ "${1}" =~ ^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})$ ]] &&
    (( BASH_REMATCH[1] <= 255 && BASH_REMATCH[2] <= 255 && BASH_REMATCH[3] <= 255 && BASH_REMATCH[4] <= 255 ))
}

is_ipv4_usable() {
  local a="${1%%.*}" rest="${1#*.}"
  is_ipv4 "${1}" && (( a >= 1 && a != 127 && a < 224 )) && (( a != 169 || ${rest%%.*} != 254 ))
}

is_ipv4_public() {
  local a="${1%%.*}" rest="${1#*.}" b
  b="${rest%%.*}"
  is_ipv4_usable "${1}" && (( a != 10 )) && (( a != 100 || b < 64 || b > 127 )) &&
    (( a != 172 || b < 16 || b > 31 )) && (( a != 192 || b != 168 ))
}

is_hostname() {
  local LC_ALL=C h="${1%.}"
  (( ${#h} >= 1 && ${#h} <= 253 )) &&
    [[ "${h}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$ ]] &&
    [[ ! "${h##*.}" =~ ^[0-9]+$ ]]
}

is_port() { [[ "${1}" =~ ^[1-9][0-9]{0,4}$ ]] && (( 1 <= 10#${1} && 10#${1} <= 65535 )); }

is_redirect_url() {
  local LC_ALL=C p=""
  [[ "${1}" =~ ^https?://([A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?|\[[0-9A-Fa-f:]+\])(:([1-9][0-9]{0,4}))?([/?#][!-~]*)?$ ]] || return 1
  [[ "${1}" != *[\'\"\\]* ]] || return 1
  p="${BASH_REMATCH[4]-}"
  [[ -z "${p}" ]] || (( 10#${p} <= 65535 ))
}

is_nordvpn_group() { local LC_ALL=C; [[ "${1}" =~ ^[A-Za-z0-9][A-Za-z0-9_\ -]{0,63}$ ]]; }
is_ws_path()       { local LC_ALL=C; [[ "${1}" != "." && "${1}" != ".." && "${1}" =~ ^[A-Za-z0-9._-]+$ ]]; }

normalize_site_url() {
  local LC_ALL=C raw="${1}" url host="" scheme=""
  if [[ "${raw}" =~ ^[^/?#]*:// ]]; then
    scheme="${raw%%://*}"
    case "${scheme}" in [Hh][Tt][Tt][Pp]) scheme="http" ;; [Hh][Tt][Tt][Pp][Ss]) scheme="https" ;; esac
    url="${scheme}://${raw#*://}"
  else
    url="https://${raw}"
  fi
  [[ "${url}" =~ ^https?://([A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?\.?)(:([1-9][0-9]{0,4}))?([/?#][!-~]*)?$ ]] || return 1
  [[ "${url}" != *[\'\"\\,]* ]] || return 1
  host="${BASH_REMATCH[1]}"
  [[ -z "${BASH_REMATCH[4]-}" ]] || (( 10#${BASH_REMATCH[4]} <= 65535 )) || return 1
  if is_ipv4 "${host}"; then is_ipv4_public "${host}" || return 1
  else
    case "${host%.}" in [Ll][Oo][Cc][Aa][Ll][Hh][Oo][Ss][Tt]|*.[Ll][Oo][Cc][Aa][Ll][Hh][Oo][Ss][Tt]) return 1 ;; esac
    is_hostname "${host}" && [[ "${host%.}" =~ \.[A-Za-z][A-Za-z0-9-]*$ ]] || return 1
  fi
  printf '%s' "${url}"
}

install_docker() {
  if ! has docker; then
    note "Install Docker"
    local script
    script="$(curl -fsSL --connect-timeout 15 --max-time 60 https://get.docker.com)"
    (umask 022 && sh -c "${script}" 9>&-)
  fi
}

yq() {
  "${DOCKER}" run --rm --pull=never --log-driver=none --interactive --network none \
    --read-only --cap-drop ALL --security-opt no-new-privileges:true "${YQ_IMAGE}" "$@"
}

latest_version() {
  curl -fsSL --max-time 15 "https://hub.docker.com/v2/repositories/library/${1}/tags/?page_size=100&ordering=last_updated" 2>/dev/null |
    yq --unwrapScalar=true '.results[] | select(.name | test("^[0-9]+\\.[0-9]+(\\.[0-9]+)?$")) | .name' 2>/dev/null |
    sort --version-sort | tail --lines=1
}

port_in_use() {
  local port="${1}" proto="${2:-tcp}" ss_opts="tln" ports name ss_out
  [[ "${proto}" != "udp" ]] || ss_opts="uan"
  ports="$("${DOCKER}" port "${NV_ID}" 2>/dev/null || :)"
  if grep --quiet --extended-regexp "/${proto} -> .*:${port}$" <<<"${ports}"; then return 1; fi
  ss_out="$(ss -H -"${ss_opts}" "sport = :${port}")"
  if [[ -n "${ss_out}" ]]; then return 0; fi
  while IFS= read -r name; do
    [[ -n "${name}" && "${name}" != "${NV_ID}" ]] || continue
    ports="$("${DOCKER}" port "${name}" 2>/dev/null || :)"
    if grep --quiet --extended-regexp "/${proto} -> .*:${port}$" <<<"${ports}"; then return 0; fi
  done < <("${DOCKER}" ps --format '{{.Names}}' 2>/dev/null || :)
  return 1
}

port_is_recorded() {
  local port="${1}" p f
  for p in ${USED_PORTS[@]+"${USED_PORTS[@]}"}; do [[ "${p}" != "${port}" ]] || return 0; done
  for f in "${ROOT}/settings/${SS_ID}" "${ROOT}/settings/${WS_ID}"; do
    [[ -f "${f}" ]] || continue
    if grep --quiet --extended-regexp "^(port|server_port|https_port)='?${port}'?$" < <(tr -d '\r' <"${f}"); then return 0; fi
  done
  return 1
}

generate_port() {
  local min="${1:-1024}" max="${2:-32767}" span port
  span=$((max - min + 1))
  for _ in $(seq 1 500); do
    port=$((min + RANDOM % span))
    if ! port_is_recorded "${port}" && ! port_in_use "${port}" tcp && ! port_in_use "${port}" udp; then
      printf '%s' "${port}"
      return 0
    fi
  done
  error "Cannot allocate a free port in range ${min}-${max}"
}

generate_rand() {
  local length=50 raw="" chunk
  while (( ${#raw} < length )); do
    chunk="$(openssl rand -base64 "${length}")"
    raw+="${chunk//[^A-Za-z0-9]/}"
  done
  printf '%s' "${raw:0:length}"
}

nordvpn() {
  local -a extra=()
  if [[ "${1-}" == "--token-file" ]]; then
    extra+=(--mount "type=bind,source=${2},destination=/settings,readonly")
    shift 2
  fi
  "${DOCKER}" run --rm --pull=never --log-driver=none --init --env TINI_KILL_PROCESS_GROUP=1 \
    --cap-drop ALL --cap-add NET_ADMIN --cap-add NET_RAW --cap-add CHOWN --cap-add SETGID \
    --security-opt no-new-privileges:true \
    --tmpfs /run:rw,noexec,nosuid,nodev,mode=0755,size=16m \
    --tmpfs /var/log/nordvpn:rw,noexec,nosuid,nodev,size=32m \
    --dns 1.1.1.1 --dns 8.8.8.8 --env "HOST_MTU=${HOST_MTU}" \
    ${IPV6_SYSCTLS[@]+"${IPV6_SYSCTLS[@]}"} \
    --volume "${NV_ID}:/var/lib/nordvpn" ${extra[@]+"${extra[@]}"} "${NV_IMAGE}" "$@"
}

remove_channel() {
  local id="${1}"
  systemctl stop "${TITLE}-${id}.service" >/dev/null 2>&1 || :
  rm --force -- "${SYSTEMD}/${TITLE}-${id}.service" "${ROOT}/settings/${id}" "${ROOT}/data/${id}.json"
  "${DOCKER}" rm --force --volumes "${id}" >/dev/null 2>&1 || :
  "${DOCKER}" volume rm --force "${id}" >/dev/null 2>&1 || :
}

write_channel_unit() {
  local id="${1}" label="${2}"
  shift 2
  SERVICES+=("${TITLE}-${id}.service")
  write_atomic "${SYSTEMD}/${TITLE}-${id}.service" 644 <<EOL
[Unit]
Description=NordVPN Gateway (${label})
BindsTo=${TITLE}.service
After=${TITLE}.service
StartLimitIntervalSec=0

[Service]
ExecStartPre=-${DOCKER} rm --force --volumes ${id}
ExecStart=${DOCKER} run --rm --pull=never --name ${id} --network container:${NV_ID} \\
  --read-only --tmpfs /tmp:rw,noexec,nosuid,nodev,size=16m \\
  --cap-drop ALL --security-opt no-new-privileges:true --user 65534:65534 \\
  --log-opt max-size=10m --log-opt max-file=3 \\
  $*
ExecStop=-${DOCKER} stop --time 5 ${id}
ExecStopPost=-${DOCKER} rm --force --volumes ${id}
SuccessExitStatus=143
Restart=always
RestartSec=10
EOL
}

write_gateway_start_script() {
  {
    cat <<'EOL'
#!/bin/bash
set -o nounset
STATUS="/run/vpn.status" SETTINGS="/settings" SLEEP_PID=""
MAX_SITE_TRIES=10 RATE_LIMITED=0
SITE_UA="Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
SITE_URLS=()

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') ${1}"; }

cleanup_gw() {
  trap - TERM INT
  local rc="${1:-0}"
  [[ -z "${SLEEP_PID}" ]] || kill "${SLEEP_PID}" 2>/dev/null || :
  timeout --foreground --kill-after=5s 10s /etc/init.d/nordvpn stop >/dev/null 2>&1 || :
  exit "${rc}"
}
trap 'cleanup_gw 143' TERM
trap 'cleanup_gw 130' INT

pause()   { sleep "${1}" & SLEEP_PID=$!; wait "${SLEEP_PID}" 2>/dev/null || :; SLEEP_PID=""; }
status()  { printf '%s %s\n' "${1}" "$(date +%s)" >"${STATUS}.tmp" && mv --force -- "${STATUS}.tmp" "${STATUS}"; }
nordvpn() { timeout --foreground --signal=INT --kill-after=5s "${TIMEOUT:-60}s" /usr/bin/nordvpn "$@" </dev/null; }
apply()   { local out; out="$(nordvpn "$@" 2>&1)" || grep --quiet --ignore-case "already" <<<"${out}" || { log "Cannot apply '$*': ${out}"; return 1; }; }
verify()  { grep --quiet --ignore-case -- "${2}" <<<"${1}" || { log "Cannot verify '${2}'"; cleanup_gw 1; }; }

read_setting() {
  local key="${1}" line val=""
  [[ -f "${SETTINGS}" && -r "${SETTINGS}" ]] || return 1
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line%$'\r'}"
    [[ "${line}" == "${key}="* ]] || continue
    val="${line#"${key}="}"
    if [[ "${val}" == \'*\' ]]; then val="${val#\'}"; val="${val%\'}"; val=${val//\'\\\'\'/\'}; fi
  done <"${SETTINGS}"
  [[ -n "${val}" ]] && printf '%s' "${val}"
}

daemon_start() {
  rm --recursive --force -- /run/nordvpn && install --directory --mode 750 --group nordvpn /run/nordvpn || return 1
  timeout --foreground --kill-after=5s 30s /etc/init.d/nordvpn start >/dev/null 2>&1 || :
  for _ in $(seq 1 60); do
    pause 1
    TIMEOUT=5 nordvpn status >/dev/null 2>&1 || continue
    # Answer the consent question, otherwise login waits for it
    nordvpn set analytics off >/dev/null 2>&1 || :
    return 0
  done
  return 1
}

guard() {
  local dev dev_mtu host_mtu eth0_ip port nft_family="inet" nft_v6_in="" nft_v6_post=""
  local -a allow_tcp=() allow_udp=()
  IFS=$' \t' read -ra allow_tcp <<<"${ALLOW_TCP:-}"
  IFS=$' \t' read -ra allow_udp <<<"${ALLOW_UDP:-}"
  dev="$(ip -4 route show default 2>/dev/null | awk 'NR==1 {for (i=1; i<=NF; i++) if ($i=="dev") {print $(i+1); exit}}')"
  dev="${dev:-eth0}"
  dev_mtu="$(cat "/sys/class/net/${dev}/mtu" 2>/dev/null || echo 1500)"
  host_mtu="${HOST_MTU:-1500}"
  if [[ ! "${dev_mtu}" =~ ^[1-9][0-9]{2,4}$ ]] || (( dev_mtu < 576 || dev_mtu > 65535 )); then dev_mtu=1500; fi
  if [[ ! "${host_mtu}" =~ ^[1-9][0-9]{2,4}$ ]] || (( host_mtu < 576 || host_mtu > 65535 )); then host_mtu=1500; fi
  if (( host_mtu < dev_mtu )); then ip link set dev "${dev}" mtu "${host_mtu}" || return 1; fi
  # Route allowlisted TCP/UDP replies and eth0-bound PMTUD lookups via main
  for port in ${allow_tcp[@]+"${allow_tcp[@]}"}; do
    ip rule del iif lo ipproto 6 sport "${port}" lookup main priority 32000 2>/dev/null || :
    ip rule add iif lo ipproto 6 sport "${port}" lookup main priority 32000 || return 1
  done
  for port in ${allow_udp[@]+"${allow_udp[@]}"}; do
    ip rule del iif lo ipproto 17 sport "${port}" lookup main priority 32000 2>/dev/null || :
    ip rule add iif lo ipproto 17 sport "${port}" lookup main priority 32000 || return 1
  done
  while IFS= read -r eth0_ip; do
    [[ "${eth0_ip}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || continue
    ip rule del iif lo from "${eth0_ip}/32" lookup main priority 32050 2>/dev/null || :
    ip rule add iif lo from "${eth0_ip}/32" lookup main priority 32050 || return 1
  done < <(ip -4 -o addr show dev "${dev}" scope global 2>/dev/null | awk '{sub(/\/.*/, "", $4); print $4}')
  # Block IPv6, unsolicited tunnel ingress, invalid/untracked/private leaks, and new outbound flows on allowed ports
  if [[ -d /proc/sys/net/ipv6 ]]; then
    nft_v6_in='add rule inet gateway input iifname != lo meta nfproto ipv6 drop'
    nft_v6_post='add rule inet gateway postrouting oifname != lo meta nfproto ipv6 drop'
  else
    nft_family="ip"
  fi
  timeout --foreground --kill-after=5s 30s nft -f - <<EOF
add table ${nft_family} gateway
flush table ${nft_family} gateway
add chain ${nft_family} gateway input { type filter hook input priority 0; policy accept; }
${nft_v6_in}
add rule ${nft_family} gateway input iifname "nordlynx" ct state established,related accept
add rule ${nft_family} gateway input iifname "nordlynx" drop
add chain ${nft_family} gateway postrouting { type filter hook postrouting priority 0; policy accept; }
${nft_v6_post}
add rule ${nft_family} gateway postrouting oifname != { lo, nordlynx } meta mark != 0xe1f1 drop
add rule ${nft_family} gateway postrouting oifname != { lo, nordlynx } ct state invalid,untracked drop
add rule ${nft_family} gateway postrouting oifname != { lo, nordlynx } ct direction original ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16 } drop
$(for port in ${allow_tcp[@]+"${allow_tcp[@]}"}; do
  echo "add rule ${nft_family} gateway postrouting oifname != { lo, nordlynx } ct direction original tcp dport ${port} drop"
  echo "add rule ${nft_family} gateway postrouting oifname != { lo, nordlynx } ct direction original tcp sport ${port} drop"
done)
$(for port in ${allow_udp[@]+"${allow_udp[@]}"}; do
  echo "add rule ${nft_family} gateway postrouting oifname != { lo, nordlynx } ct direction original udp dport ${port} drop"
  echo "add rule ${nft_family} gateway postrouting oifname != { lo, nordlynx } ct direction original udp sport ${port} drop"
done)
EOF
}

configure() {
  local port settings
  local -a allow_tcp=() allow_udp=()
  IFS=$' \t' read -ra allow_tcp <<<"${ALLOW_TCP:-}"
  IFS=$' \t' read -ra allow_udp <<<"${ALLOW_UDP:-}"
  apply set fwmark 0xe1f1 || cleanup_gw 1
  apply set notify off || cleanup_gw 1
  apply set lan-discovery off || :
  apply set routing on || :
  apply set meshnet off >/dev/null 2>&1 || :
  apply set protocol nordlynx || cleanup_gw 1
  apply set firewall on || cleanup_gw 1
  apply set killswitch on || cleanup_gw 1
  apply set dns 1.1.1.1 8.8.8.8 || cleanup_gw 1
  nordvpn allowlist remove all >/dev/null 2>&1 || :
  settings="$(nordvpn settings 2>&1)" || { log "Cannot read settings: ${settings}"; cleanup_gw 1; }
  ! grep --quiet --ignore-case "^allowlisted" <<<"${settings}" || { log "Cannot clear allowlist"; cleanup_gw 1; }
  for port in ${allow_tcp[@]+"${allow_tcp[@]}"}; do apply allowlist add port "${port}" protocol TCP || cleanup_gw 1; done
  for port in ${allow_udp[@]+"${allow_udp[@]}"}; do apply allowlist add port "${port}" protocol UDP || cleanup_gw 1; done
  settings="$(nordvpn settings 2>&1)" || { log "Cannot read settings: ${settings}"; cleanup_gw 1; }
  verify "${settings}" "0xe1f1" && verify "${settings}" "nordlynx" &&
    verify "${settings}" "firewall:.*enabled" && verify "${settings}" "kill switch:.*enabled"
  if grep --quiet --ignore-case "^lan discovery:" <<<"${settings}"; then verify "${settings}" "lan discovery:.*disabled"; fi
  if grep --quiet --ignore-case "^routing:" <<<"${settings}"; then verify "${settings}" "routing:.*enabled"; fi
  for port in ${allow_tcp[@]+"${allow_tcp[@]}"}; do verify "${settings}" " ${port} .*tcp"; done
  for port in ${allow_udp[@]+"${allow_udp[@]}"}; do verify "${settings}" " ${port} .*udp"; done
}

login() {
  local acct_out token answer
  if ! acct_out="$(nordvpn account 2>&1)"; then
    if ! grep --quiet --ignore-case --extended-regexp \
      "not logged in|please log in|logged out|invalid token|token expired|expired token|session expired|unauthorized|authentication failed|invalid credentials" \
      <<<"${acct_out}"; then
      log "Cannot verify NordVPN account: ${acct_out}"
      return 1
    fi
    log "Log in again"
    token="$(read_setting token)" || { log "Cannot read NordVPN token from ${SETTINGS}"; return 1; }
    nordvpn logout --persist-token >/dev/null 2>&1 || :
    if ! answer="$(nordvpn login --token "${token}" 2>&1)"; then
      log "Cannot log in: ${answer}"
      pause 30
      return 1
    fi
  fi
  apply set autoconnect off || return 1
}

EOL
    declare -f is_ipv4 is_ipv4_usable is_ipv4_public is_hostname normalize_site_url
    cat <<'EOL'

load_sites() {
  local raw tok url
  local -a tokens=()
  SITE_URLS=()
  raw="$(read_setting sites 2>/dev/null || :)"
  IFS=$', \t' read -ra tokens <<<"${raw}"
  for tok in ${tokens[@]+"${tokens[@]}"}; do
    [[ -n "${tok}" ]] || continue
    if url="$(normalize_site_url "${tok}")"; then
      if [[ " ${SITE_URLS[*]-} " != *" ${url} "* ]]; then SITE_URLS+=("${url}"); fi
    else
      log "Ignoring invalid site entry in ${SETTINGS}"
    fi
  done
}

check_sites() {
  local deadline="${1-}" url rest origin code rc attempt
  local -a extra
  for url in ${SITE_URLS[@]+"${SITE_URLS[@]}"}; do
    [[ -z "${deadline}" ]] || (( SECONDS < deadline )) || return 1
    rest="${url#*://}"
    origin="${url%%://*}://${rest%%[/?#]*}"
    extra=()
    for attempt in 1 2; do
      rc=0
      code="$(RES_OPTIONS="timeout:2 attempts:2" curl -4 -g -sS -L --max-redirs 10 \
        --compressed -b "" --max-filesize 262144 --interface if!nordlynx \
        --proto =http,https --proto-redir =http,https --connect-timeout 5 -m 10 \
        -A "${SITE_UA}" ${extra[@]+"${extra[@]}"} -o /dev/null -w '%{http_code}' -- "${url}" 2>/dev/null)" || rc=$?
      code="${code:-000}"
      if { (( rc == 0 )) && [[ "${code}" =~ ^[23][0-9][0-9]$ ]]; } || { (( rc == 63 )) && [[ "${code}" =~ ^2[0-9][0-9]$ ]]; }; then
        break
      fi
      if (( attempt == 1 )) && [[ "${rc}" =~ ^(6|7|16|18|28|35|52|55|56|92)$ ]]; then
        if [[ "${rc}" == "16" || "${rc}" == "92" ]]; then extra=(--http1.1); fi
        pause 2; continue
      fi
      if (( rc != 0 )); then log "Site check failed for ${origin} (curl ${rc}, HTTP ${code})"
      else log "Site check failed for ${origin} (HTTP ${code})"; fi
      return 1
    done
  done
  return 0
}

nv_connect() {
  local out="" clean="" rc=0
  RATE_LIMITED=0
  out="$(TIMEOUT=120 nordvpn connect "$@" 2>&1)" || rc=$?
  clean="$(tr '\r' '\n' <<<"${out}" | LC_ALL=C sed 's/\x1B\[[0-?]*[ -/]*[@-~]//g; s/\x1B(B//g; s/\x0F//g; /^[[:space:]]*$/d')"
  [[ -z "${clean}" ]] || printf '%s\n' "${clean}"
  if (( rc != 0 )) && grep --quiet --ignore-case --extended-regexp \
    "too many (connection )?(attempts|requests|sessions)|rate[- ]?limit|session limit|limit reached|wait a (while|few|moment)|please wait|try again (later|in )" \
    <<<"${clean}"; then
    RATE_LIMITED=1
    log "NordVPN rate-limited connection attempts"
  fi
  return "${rc}"
}

connect_once() {
  local strict="${1:-0}"
  if [[ -n "${GROUP:-}" && "${GROUP}" != -* ]]; then
    nv_connect "${GROUP}" && return 0
    (( ! RATE_LIMITED && ! strict )) || return 1
    log "Cannot connect to ${GROUP}, try any server"
  fi
  nv_connect
}

connect() {
  RATE_LIMITED=0
  status connecting || return 1
  login || return 1
  connect_once || return 1
  (( ${#SITE_URLS[@]} > 0 )) || return 0
  local try=1 deadline=$((SECONDS + 120))
  while :; do
    if check_sites "${deadline}"; then
      (( try == 1 )) || log "Site check passed on attempt ${try}"
      return 0
    fi
    (( try < MAX_SITE_TRIES && SECONDS < deadline )) || break
    log "Reconnecting to another server (attempt $((try + 1))/${MAX_SITE_TRIES})"
    pause 5
    connect_once 1 || break
    try=$((try + 1))
  done
  if check; then
    log "Site check still failed after ${try} attempt(s), keeping current tunnel"
    return 0
  fi
  return 1
}

check() {
  TIMEOUT=15 nordvpn status 2>/dev/null | tr '\r' '\n' | grep --quiet --ignore-case "^Status: Connected" || return 1
  { ping -q -c 1 -W 5 1.1.1.1 || ping -q -c 1 -W 5 8.8.8.8 ||
    curl -4 -fsS -m 5 -o /dev/null https://1.1.1.1 || curl -4 -fsS -m 5 -o /dev/null https://8.8.8.8; } >/dev/null 2>&1
}

main_gw() {
  rm --force -- "${STATUS}"
  if ! guard; then log "The guard against leaks does not work"; exit 1; fi
  status starting || { log "Cannot write VPN status"; exit 1; }
  daemon_start || { log "The NordVPN daemon does not start"; cleanup_gw 1; }
  # One-off commands
  if [[ "${1:-run}" == "login-file" ]]; then
    local token rc=0
    token="$(read_setting token)" || { echo "Cannot read NordVPN token from ${SETTINGS}" >&2; cleanup_gw 1; }
    nordvpn logout --persist-token >/dev/null 2>&1 || :
    TIMEOUT=120 nordvpn login --token "${token}" || rc=$?
    cleanup_gw "${rc}"
  elif [[ "${1:-run}" != "run" ]]; then
    local rc=0
    TIMEOUT=120 nordvpn "$@" || rc=$?
    cleanup_gw "${rc}"
  fi
  # The service
  trap 'cleanup_gw 0' TERM INT
  configure
  load_sites
  connect || { log "Cannot connect, keep trying"; (( ! RATE_LIMITED )) || pause 60; }
  local failures=0 healthy=0 was_healthy log_file
  while :; do
    for log_file in /var/log/nordvpn/*.log; do
      [[ -f "${log_file}" ]] || continue
      if (( $(stat -c %b "${log_file}" 2>/dev/null || echo 0) > 20480 )); then
        truncate -s 0 "${log_file}" 2>/dev/null || :
      fi
    done
    if check || { pause 5 && check; }; then
      was_healthy=${healthy} healthy=1 failures=0
      status healthy || cleanup_gw 1
      if (( ! was_healthy )); then
        log "The tunnel is up: $(TIMEOUT=15 nordvpn status 2>/dev/null | tr '\r' '\n' | grep --extended-regexp '^(Server|IP):' | tr '\n' ' ')"
      fi
      pause 15
      continue
    fi
    healthy=0 failures=$((failures + 1))
    status unhealthy || cleanup_gw 1
    if (( failures > 4 )) || ! TIMEOUT=15 nordvpn status >/dev/null 2>&1; then
      log "Recovery failed, exit to let systemd restart the service"
      cleanup_gw 1
    fi
    log "The tunnel is down (recovery attempt ${failures})"
    if (( failures > 2 )); then TIMEOUT=15 nordvpn disconnect >/dev/null 2>&1 || :; fi
    if ! connect; then
      if (( RATE_LIMITED )); then pause 60; else pause 30; fi
    fi
  done
}

if [[ -z "${BASH_SOURCE[0]-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then main_gw "$@"; fi
EOL
  } >"${1}"
  chmod -- 755 "${1}"
}

main() {
  trap cleanup EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 141' PIPE
  trap 'exit 143' TERM

  ################################
  ###   Setting up this tool   ###
  ################################

  init_color
  if [[ -z "${VPN_SKIP_ROOT_CHECK-}" ]]; then (( EUID == 0 )) || error "This tool should be executed by root only"; fi
  local lock_file="${VPN_LOCK_FILE:-/run/${TITLE}-install.lock}"
  if has flock; then
    exec 9>"${lock_file}"
    flock --nonblock 9 || error "Another instance of ${TITLE} installer is already running"
  fi
  local req
  for req in ip ss openssl curl; do has "${req}" || error "Required command '${req}' is not installed"; done
  # Detect main interface, IP, MTU, systemd version, and IPv6 availability
  local route
  route="$(ip -oneline route get '1.1.1.1' 2>/dev/null || :)"
  DEV="$(awk 'NR==1 {for (i=1; i<=NF; i++) if ($i=="dev") {print $(i+1); exit}}' <<<"${route}")"
  IP="$(awk 'NR==1 {for (i=1; i<=NF; i++) if ($i=="src") {print $(i+1); exit}}' <<<"${route}")"
  [[ -n "${DEV}" && -n "${IP}" ]] || error "Cannot detect default network interface and IP"
  HOST_MTU="$(cat "/sys/class/net/${DEV}/mtu" 2>/dev/null || echo 1500)"
  if [[ ! "${HOST_MTU}" =~ ^[1-9][0-9]{2,4}$ ]] || (( HOST_MTU < 576 || HOST_MTU > 65535 )); then HOST_MTU=1500; fi
  SYSTEMD_VER="$(systemctl --version 2>/dev/null | awk 'NR==1 && $2 ~ /^[0-9]+$/ {print $2}' || :)"
  SYSTEMD_VER="${SYSTEMD_VER:-0}"
  if [[ -d /proc/sys/net/ipv6 ]]; then
    IPV6_SYSCTLS=(--sysctl net.ipv6.conf.all.disable_ipv6=1 --sysctl net.ipv6.conf.default.disable_ipv6=1)
  fi
  GUIDE+="$(info "Interface ${DEV} was detected as default with IP:" "${IP}")"$'\n\n'

  # Dependencies and directories
  install_docker
  DOCKER="$(command -v docker)"
  "${DOCKER}" info >/dev/null 2>&1 || error "Docker is not running, start it first and re-run"
  "${DOCKER}" pull "${YQ_IMAGE}"
  local f
  for f in "${ROOT}" "${ROOT}/bin" "${ROOT}/settings" "${ROOT}/data"; do
    [[ ! -L "${f}" ]] || error "Refusing to follow symlink: ${f}"
  done
  mkdir --parents -- "${ROOT}"/{bin,settings,data}
  chmod -- 700 "${ROOT}" "${ROOT}/bin" "${ROOT}/settings" "${ROOT}/data"
  for f in "${ROOT}/settings/public" "${ROOT}/settings/${SS_ID}" "${ROOT}/settings/${WS_ID}" "${ROOT}/settings/${NV_ID}"; do
    if [[ -L "${f}" || ( -e "${f}" && ! -f "${f}" ) ]]; then
      error "Settings path must be a regular file: ${f}"
    elif [[ -f "${f}" ]]; then
      chmod -- 600 "${f}"
    fi
  done

  ############################
  ###   General settings   ###
  ############################

  clear_screen
  local recent public_action=""
  if [[ -s "${ROOT}/settings/public" ]]; then
    recent="$(head --lines=1 "${ROOT}/settings/public")"
    recent="${recent%$'\r'}"
    if { is_ipv4_usable "${recent}" || is_hostname "${recent}"; } &&
      confirm "Should ${recent%.} be used to access this server (was specified before)?"; then
      PUBLIC="${recent%.}"
    else
      public_action="delete"
    fi
  elif [[ -e "${ROOT}/settings/public" ]]; then
    public_action="delete"
  fi
  if [[ -z "${PUBLIC}" ]] && confirm "Should ${IP} be used to access this server (was found for ${DEV})?"; then
    PUBLIC="${IP}"
  fi
  while [[ -z "${PUBLIC}" ]]; do
    prompt "Specify another domain or IPv4 address to access this server"
    if is_ipv4_usable "${REPLY}" || is_hostname "${REPLY}"; then
      PUBLIC="${REPLY%.}"
      public_action="save"
    else
      warn "${REPLY} is not a valid domain or IPv4 address"
    fi
  done

  ######################################
  ###   Configuring input channels   ###
  ######################################

  # Shadowsocks (traffic masking available)
  local ss_port="" server_port="" secret="" prefix="" ss_settings="" ss_json="" chan_owner="65534:65534"
  [[ -z "${VPN_SKIP_ROOT_CHECK-}" ]] || chan_owner=""
  clear_screen
  if confirm "Should this server be accessible via Shadowsocks?"; then
    "${DOCKER}" pull "${SS_IMAGE}"
    if [[ ! -f "${ROOT}/settings/${SS_ID}" ]]; then
      secret="$(generate_rand)"
      if confirm "Would you like to make the connection look like an allowed protocol?"; then
        choose "Choose an allowed protocol to emulate" \
          "POST%20"                  "HTTP request (80 – http)" \
          "HTTP%2F1.1%20"            "HTTP response (80 – http)" \
          "%05%C3%9C_%C3%A0%01%20"   "DNS-over-TCP request (53 – dns)" \
          "SSH-2.0%0D%0A"            "SSH (22 – ssh, 830 – netconf-ssh, 4334 – netconf-ch-ssh, 5162 – snmpssh-trap)" \
          "%16%03%01%00%C2%A8%01%01" "TLS ClientHello (443 – https, 465 – smtps, 563 – nntps, 636 – ldaps, 989 – ftps-data, 990 – ftps, 993 – imaps, 995 – pop3s, 5223 – Apple APN, 5228 – Play Store, 5349 – turns)" \
          "%16%03%03%40%00%02"       "TLS ServerHello (443 – https, 465 – smtps, 563 – nntps, 636 – ldaps, 989 – ftps-data, 990 – ftps, 993 – imaps, 995 – pop3s, 5223 – Apple APN, 5228 – Play Store, 5349 – turns)" \
          "%17%03%03%3F"             "TLS Application Data (443 – https, 465 – smtps, 563 – nntps, 636 – ldaps, 989 – ftps-data, 990 – ftps, 993 – imaps, 995 – pop3s, 5223 – Apple APN, 5228 – Play Store, 5349 – turns)"
        prefix="${REPLY}"
        while prompt "Specify a port"; do
          if ! is_port "${REPLY}"; then warn "${REPLY} is a wrong port"
          elif port_in_use "${REPLY}" tcp || port_in_use "${REPLY}" udp; then warn "${REPLY} is already in use"
          else break; fi
        done
        ss_port="${REPLY}"
      else
        ss_port="$(generate_port)"
      fi
      USED_PORTS+=("${ss_port}")
      server_port="$(generate_port 61000 65535)"
      USED_PORTS+=("${server_port}")
      ss_settings="secret=$(kv_quote "${secret}")"$'\n'
      [[ -z "${prefix}" ]] || ss_settings+="prefix=$(kv_quote "${prefix}")"$'\n'
      ss_settings+="port=${ss_port}"$'\n'"server_port=${server_port}"
    else
      local port=""
      load_kv "${ROOT}/settings/${SS_ID}" secret prefix port server_port
      ss_port="${port}"
      if ! is_port "${ss_port}" || ! is_port "${server_port}" || [[ -z "${secret}" ]]; then
        error "Corrupted Shadowsocks settings in ${ROOT}/settings/${SS_ID}"
      fi
      if port_in_use "${ss_port}" tcp || port_in_use "${ss_port}" udp; then
        error "Port ${ss_port} configured for Shadowsocks is already in use"
      fi
      USED_PORTS+=("${ss_port}" "${server_port}")
    fi
    ss_json="$(yq --output-format json <<EOL
server: 0.0.0.0
server_port: ${server_port}
password: $(yaml_quote "${secret}")
method: ${CIPHER}
mode: tcp_and_udp
security:
  replay_attack:
    policy: reject
EOL
)"
    [[ -n "${ss_json}" ]] || error "Failed to generate Shadowsocks configuration"
    PUBLISH+=("${ss_port}:${server_port}/tcp" "${ss_port}:${server_port}/udp")
    ALLOW_TCP+=("${server_port}")
    ALLOW_UDP+=("${server_port}")
    local userinfo url
    userinfo="$(printf '%s:%s' "${CIPHER}" "${secret}" | base64 --wrap=0 | tr '+/' '-_' | tr -d '=')"
    url="ss://${userinfo}@${PUBLIC}:${ss_port}${prefix:+/?prefix=${prefix}}#${TITLE}"
    GUIDE+="$(info "In order to access via Shadowsocks, do the following:")"$'\n'
    GUIDE+="$(info "1) Ensure that the port is open:" "${ss_port} (TCP and UDP)")"$'\n'
    GUIDE+="$(info "2) Configure Outline Client with the following URL:" "${url}")"$'\n\n'
  else
    DISABLED_CHANNELS+=("${SS_ID}")
  fi

  # Shadowsocks-over-WebSockets
  clear_screen
  local ws_skip="" ws_settings="" ws_json=""
  if is_ipv4 "${PUBLIC}" || [[ "${PUBLIC}" != *.* ]]; then ws_skip="a domain name is required"
  elif [[ "${ss_port}" == "443" ]] || port_in_use 443 tcp; then ws_skip="port 443/TCP is already in use"
  fi
  if [[ -n "${ws_skip}" ]]; then
    note "Shadowsocks-over-WebSockets is unavailable (${ws_skip})"
    DISABLED_CHANNELS+=("${WS_ID}")
  elif confirm "Should this server be accessible via Shadowsocks-over-WebSockets?"; then
    "${DOCKER}" pull "${WS_IMAGE}"
    local key_path="" tcp_path="" udp_path="" https_port=""
    secret=""
    if [[ ! -f "${ROOT}/settings/${WS_ID}" ]]; then
      key_path="$(generate_rand)" tcp_path="$(generate_rand)" udp_path="$(generate_rand)"
      secret="$(generate_rand)" https_port="$(generate_port 61000 65535)"
      USED_PORTS+=("${https_port}")
      ws_settings="key_path=$(kv_quote "${key_path}")"$'\n'"tcp_path=$(kv_quote "${tcp_path}")"$'\n'
      ws_settings+="udp_path=$(kv_quote "${udp_path}")"$'\n'"secret=$(kv_quote "${secret}")"$'\n'"https_port=${https_port}"
    else
      load_kv "${ROOT}/settings/${WS_ID}" key_path tcp_path udp_path secret https_port
      if ! is_port "${https_port}" || ! is_ws_path "${key_path}" || ! is_ws_path "${tcp_path}" || ! is_ws_path "${udp_path}" || [[ -z "${secret}" ]]; then
        error "Corrupted Shadowsocks-over-WebSockets settings in ${ROOT}/settings/${WS_ID}"
      fi
      USED_PORTS+=("${https_port}")
    fi
    # Fallback handlers for unknown paths (defaults to 404 to avoid Caddy's empty 200 fingerprint)
    local extra_handlers="" status_code="404"
    if confirm "Would you like to handle bad paths at ${PUBLIC} with emulation of another web server?"; then
      choose "Choose another web server to emulate" \
        "nginx" "Nginx" "httpd" "Apache" "node" "Node.js" "ls" "LiteSpeed"
      local ver="" server=""
      local -a platforms=("FreeBSD" "Unix" "Linux" "Debian" "Ubuntu" "CentOS" "Fedora" "Red Hat")
      case "${REPLY}" in
        nginx) ver="$(latest_version "nginx" || :)"; server="nginx${ver:+/${ver}}" ;;
        httpd) ver="$(latest_version "httpd" || :)"; server="Apache${ver:+/${ver}} (${platforms[$((RANDOM % ${#platforms[@]}))]})" ;;
        node)  ver="$(latest_version "node" || :)";  server="Node.js${ver:+/${ver}}" ;;
        ls)    server="LiteSpeed" ;;
      esac
      extra_handlers+="          - handler: headers"$'\n'"            response:"$'\n'"              set:"$'\n'"                Server: [$(yaml_quote "${server}")]"$'\n'
    fi
    if confirm "Would you like to handle bad paths at ${PUBLIC} with a custom HTTP status code (default: 404)?"; then
      choose "Choose a custom HTTP status code" \
        301 "301 – Permanent Redirect" 302 "302 – Temporary Redirect" \
        401 "401 – Unauthorized" 403 "403 – Forbidden" 404 "404 – Not Found" 500 "500 – Server Error"
      status_code="${REPLY}"
    fi
    extra_handlers+="          - handler: static_response"$'\n'"            status_code: ${status_code}"$'\n'
    if [[ "${status_code}" == "301" || "${status_code}" == "302" ]]; then
      while prompt "Specify a URL to redirect to (e.g. https://example.com)"; do
        if is_redirect_url "${REPLY}"; then break; fi
        warn "${REPLY} is not a valid HTTP/HTTPS URL"
      done
      extra_handlers+="            headers:"$'\n'"              Location: [$(yaml_quote "${REPLY}")]"$'\n'
    fi
    ws_json="$(yq --output-format json <<EOL
admin:
  disabled: true
  config:
    persist: false
apps:
  outline:
    shadowsocks:
      replay_history: 10000
    connection_handlers:
    - name: ss
      handle:
        handler: shadowsocks
        keys:
        - id: key
          cipher: ${CIPHER}
          secret: $(yaml_quote "${secret}")
  tls:
    automation:
      policies:
      - issuers:
        - module: acme
          challenges:
            http:
              disabled: true
            tls-alpn:
              alternate_port: ${https_port}
  http:
    https_port: ${https_port}
    grace_period: 3s
    servers:
      server:
        listen: [':${https_port}']
        protocols: ['h1', 'h2']
        automatic_https:
          disable_redirects: true
        routes:
        - match:
          - host: ['${PUBLIC}']
            path: ['/${tcp_path}']
          handle:
          - handler: websocket2layer4
            connection_handler: ss
            type: stream
        - match:
          - host: ['${PUBLIC}']
            path: ['/${udp_path}']
          handle:
          - handler: websocket2layer4
            connection_handler: ss
            type: packet
        - match:
          - host: ['${PUBLIC}']
            path: ['/${key_path}']
          handle:
          - handler: static_response
            body: |
              transport:
                \$type: tcpudp
                tcp:
                  \$type: shadowsocks
                  endpoint:
                    \$type: websocket
                    url: wss://${PUBLIC}/${tcp_path}
                  cipher: ${CIPHER}
                  secret: $(yaml_quote "${secret}")
                udp:
                  \$type: shadowsocks
                  endpoint:
                    \$type: websocket
                    url: wss://${PUBLIC}/${udp_path}
                  cipher: ${CIPHER}
                  secret: $(yaml_quote "${secret}")
        - handle:
${extra_handlers}
EOL
)"
    [[ -n "${ws_json}" ]] || error "Failed to generate Shadowsocks-over-WebSockets configuration"
    PUBLISH+=("443:${https_port}/tcp")
    ALLOW_TCP+=("${https_port}")
    GUIDE+="$(info "In order to access via Shadowsocks-over-WebSockets, do the following:")"$'\n'
    GUIDE+="$(info "1) Ensure that the port is open:" "443 (TCP)")"$'\n'
    GUIDE+="$(info "2) Configure Outline Client with the following URL:" "ssconf://${PUBLIC}/${key_path}#${TITLE}")"$'\n\n'
  else
    DISABLED_CHANNELS+=("${WS_ID}")
  fi
  (( ${#PUBLISH[@]} > 0 )) || error "At least one channel must be enabled"

  #######################################
  ###   Configuring output channels   ###
  #######################################

  # Validate existing gateway settings before stopping services or modifying live state
  local token="" sites="" tmp_token site_tok site_norm
  local -a existing_sites=() site_tokens=()
  if [[ -f "${ROOT}/settings/${NV_ID}" ]]; then
    load_kv "${ROOT}/settings/${NV_ID}" token sites
    IFS=$', \t' read -ra site_tokens <<<"${sites}"
    for site_tok in ${site_tokens[@]+"${site_tokens[@]}"}; do
      [[ -n "${site_tok}" ]] || continue
      site_norm="$(normalize_site_url "${site_tok}")" || error "Corrupted site check settings in ${ROOT}/settings/${NV_ID}"
      if [[ " ${existing_sites[*]-} " != *" ${site_norm} "* ]]; then existing_sites+=("${site_norm}"); fi
    done
  fi

  # Build NordVPN gateway image
  local build previous current
  build="$(mktemp --directory "${ROOT}/.build.XXXXXX")"
  CLEANUP_PATHS+=("${build}")
  write_gateway_start_script "${build}/start.sh"
  cat >"${build}/Dockerfile" <<'EOL'
FROM ubuntu:24.04
ARG DEBIAN_FRONTEND=noninteractive
RUN apt-get update && \
    apt-get install -y --no-install-recommends ca-certificates curl iproute2 iputils-ping nftables && \
    curl -fsSL --connect-timeout 15 --max-time 60 https://repo.nordvpn.com/gpg/nordvpn_public.asc -o /usr/share/keyrings/nordvpn.asc && \
    echo "deb [signed-by=/usr/share/keyrings/nordvpn.asc] https://repo.nordvpn.com/deb/nordvpn/debian stable main" \
      >/etc/apt/sources.list.d/nordvpn.list && \
    apt-get update && \
    apt-get install -y --no-install-recommends nordvpn && \
    apt-get clean && rm -rf /var/lib/apt/lists/*
COPY start.sh /start.sh
HEALTHCHECK --interval=30s --timeout=10s --start-period=180s \
  CMD read -r state time </run/vpn.status && test "$state" = healthy && test $(($(date +%s) - time)) -lt 90
ENTRYPOINT ["/start.sh"]
EOL
  previous="$("${DOCKER}" images --quiet "${NV_IMAGE}")"
  "${DOCKER}" build --pull --no-cache --tag "${NV_IMAGE}" "${build}"
  rm --recursive --force -- "${build}"

  # Stop containers so one-off NordVPN commands have exclusive access to /var/lib/nordvpn
  systemctl stop "${TITLE}.service" "${TITLE}-${SS_ID}.service" "${TITLE}-${WS_ID}.service" >/dev/null 2>&1 || :
  "${DOCKER}" rm --force --volumes "${NV_ID}" "${SS_ID}" "${WS_ID}" >/dev/null 2>&1 || :

  # Authenticate with NordVPN and keep settings/gateway in sync with the volume
  clear_screen
  local login_tried=0 gw_settings
  while [[ -z "${token}" ]] || ! nordvpn account >/dev/null 2>&1; do
    if (( login_tried )) && [[ -n "${token}" ]]; then
      warn "NordVPN account verification still fails after login"
      token=""
    fi
    if [[ -z "${token}" ]]; then
      note "Please, do the following:"
      note "1) Log in at https://my.nordaccount.com/dashboard/nordvpn/access-tokens/"
      note "2) Generate a new token and paste it below (non-expirable token is better)"
      prompt "Specify the token"
      token="${REPLY}"
    fi
    tmp_token="$(mktemp "${ROOT}/settings/.token.XXXXXX")"
    CLEANUP_PATHS+=("${tmp_token}")
    printf 'token=%s\n' "$(kv_quote "${token}")" >"${tmp_token}"
    chmod -- 600 "${tmp_token}"
    login_tried=1
    if nordvpn --token-file "${tmp_token}" login-file; then
      gw_settings="token=$(kv_quote "${token}")"
      if (( ${#existing_sites[@]} > 0 )); then gw_settings+=$'\n'"sites=$(kv_quote "${existing_sites[*]}")"; fi
      write_atomic "${ROOT}/settings/${NV_ID}" 600 <<<"${gw_settings}"
    else
      token=""; login_tried=0
    fi
    rm --force -- "${tmp_token}"
  done

  clear_screen
  local group=""
  if confirm "Would you like to force NordVPN to choose a specific country?"; then
    note "Available countries:"; nordvpn countries || :
    note "Available groups:"; nordvpn groups || :
    while prompt "Specify a country or group"; do
      if is_nordvpn_group "${REPLY}"; then group="${REPLY}"; break; fi
      warn "${REPLY} is not a valid country or group"
    done
  fi

  local site_bad ask_sites=0 sites_summary="none"
  local -a site_list=()
  if (( ${#existing_sites[@]} > 0 )); then
    note "Sites to check (specified before):" "$(join_comma "${existing_sites[@]}")"
    if confirm "Should these sites still be checked on VPN connect?"; then
      site_list=("${existing_sites[@]}")
    elif confirm "Would you like to specify other sites to check on VPN connect?"; then
      ask_sites=1
    fi
  elif confirm "Would you like to check specific sites for accessibility on VPN connect?"; then
    ask_sites=1
  fi
  if (( ask_sites )); then
    while prompt "Specify site URLs or domains (comma or space separated, e.g. example.com https://site.org)"; do
      site_list=() site_bad=""
      IFS=$', \t' read -ra site_tokens <<<"${REPLY}"
      for site_tok in ${site_tokens[@]+"${site_tokens[@]}"}; do
        [[ -n "${site_tok}" ]] || continue
        if ! site_norm="$(normalize_site_url "${site_tok}")"; then site_bad="${site_tok}"; break; fi
        if [[ " ${site_list[*]-} " != *" ${site_norm} "* ]]; then site_list+=("${site_norm}"); fi
      done
      if [[ -n "${site_bad}" ]]; then warn "${site_bad} is not a valid public HTTP/HTTPS URL or domain"
      elif (( ${#site_list[@]} == 0 )); then warn "Specify at least one site"
      else break; fi
    done
  fi
  (( ${#site_list[@]} == 0 )) || sites_summary="$(join_comma "${site_list[@]}")"
  GUIDE+="$(info "NordVPN has been configured:")"$'\n'
  GUIDE+="$(info "- prior country or group:" "${group:-none}")"$'\n'
  GUIDE+="$(info "- sites to check:" "${sites_summary}")"$'\n\n'

  # Commit staged settings, configs, and cleanup after all prompts and auth succeeded
  gw_settings="token=$(kv_quote "${token}")"
  if (( ${#site_list[@]} > 0 )); then gw_settings+=$'\n'"sites=$(kv_quote "${site_list[*]}")"; fi
  write_atomic "${ROOT}/settings/${NV_ID}" 600 <<<"${gw_settings}"
  if [[ "${public_action}" == "save" ]]; then write_atomic "${ROOT}/settings/public" 600 <<<"${PUBLIC}"
  elif [[ "${public_action}" == "delete" ]]; then rm --force -- "${ROOT}/settings/public"
  fi
  local id
  for id in ${DISABLED_CHANNELS[@]+"${DISABLED_CHANNELS[@]}"}; do remove_channel "${id}"; done
  [[ -z "${ss_settings}" ]] || write_atomic "${ROOT}/settings/${SS_ID}" 600 <<<"${ss_settings}"
  [[ -z "${ss_json}" ]]     || write_atomic "${ROOT}/data/${SS_ID}.json" 400 "${chan_owner}" <<<"${ss_json}"
  [[ -z "${ws_settings}" ]] || write_atomic "${ROOT}/settings/${WS_ID}" 600 <<<"${ws_settings}"
  if [[ -n "${ws_json}" ]]; then
    write_atomic "${ROOT}/data/${WS_ID}.json" 400 "${chan_owner}" <<<"${ws_json}"
    "${DOCKER}" run --rm --pull=never --log-driver=none --network none \
      --read-only --cap-drop ALL --cap-add CHOWN --cap-add DAC_OVERRIDE \
      --security-opt no-new-privileges:true \
      --volume "${WS_ID}:/data" --entrypoint chown "${WS_IMAGE}" -hR 65534:65534 /data
  fi
  current="$("${DOCKER}" images --quiet "${NV_IMAGE}")"
  if [[ -n "${previous}" && "${previous}" != "${current}" ]]; then "${DOCKER}" image rm --force "${previous}" >/dev/null 2>&1 || :; fi

  ############################
  ###   Internal scripts   ###
  ############################

  if [[ -f "${BASH_SOURCE[0]-}" ]]; then
    if [[ ! "${BASH_SOURCE[0]}" -ef "${TASK_TO_REINSTALL}" ]]; then
      write_atomic "${TASK_TO_REINSTALL}" 700 <"${BASH_SOURCE[0]}"
    else
      chmod -- 700 "${TASK_TO_REINSTALL}"
    fi
  elif [[ "${BASH_EXECUTION_STRING-}" == '#!'* ]]; then
    write_atomic "${TASK_TO_REINSTALL}" 700 <<<"${BASH_EXECUTION_STRING}"
  else
    rm --force -- "${TASK_TO_REINSTALL}"
    warn "Cannot save ${TASK_TO_REINSTALL} when run from a pipe or process substitution"
  fi

  write_atomic "${TASK_TO_UNINSTALL}" 700 <<EOL
#!/bin/sh
set -u
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
DOCKER="${DOCKER}"
has() { command -v "\$1" >/dev/null 2>&1; }
[ "\$(id -u)" -eq 0 ] || { echo "This script must be run as root" >&2; exit 1; }
if has flock; then
  exec 9>"${lock_file}"
  flock --nonblock 9 || { echo "Another instance of ${TITLE} installer is already running" >&2; exit 1; }
fi
if [ ! -x "\${DOCKER}" ] && has docker; then DOCKER="\$(command -v docker)"; fi
if [ -x "\${DOCKER}" ] && ! "\${DOCKER}" info >/dev/null 2>&1; then
  echo "Docker is not running, start it first and re-run ${TASK_TO_UNINSTALL}" >&2
  exit 1
fi
echo "Remove components"
systemctl disable --now ${TITLE}.service >/dev/null 2>&1
systemctl stop ${TITLE}-${SS_ID}.service ${TITLE}-${WS_ID}.service >/dev/null 2>&1
rm --force -- "${SYSTEMD}/${TITLE}.service" "${SYSTEMD}/${TITLE}-${SS_ID}.service" "${SYSTEMD}/${TITLE}-${WS_ID}.service"
systemctl daemon-reload >/dev/null 2>&1
systemctl reset-failed ${TITLE}.service ${TITLE}-${SS_ID}.service ${TITLE}-${WS_ID}.service >/dev/null 2>&1
if [ -x "\${DOCKER}" ]; then
  "\${DOCKER}" rm --force --volumes ${NV_ID} ${SS_ID} ${WS_ID} >/dev/null 2>&1
  ipv6_sysctls=""
  [ -d /proc/sys/net/ipv6 ] && ipv6_sysctls="--sysctl net.ipv6.conf.all.disable_ipv6=1 --sysctl net.ipv6.conf.default.disable_ipv6=1"
  mtu="${HOST_MTU}"
  [ -r "/sys/class/net/${DEV}/mtu" ] && mtu="\$(cat "/sys/class/net/${DEV}/mtu")"
  # shellcheck disable=SC2086
  "\${DOCKER}" run --rm --pull=never --log-driver=none --init --env TINI_KILL_PROCESS_GROUP=1 \\
    --cap-drop ALL --cap-add NET_ADMIN --cap-add NET_RAW --cap-add CHOWN --cap-add SETGID \\
    --security-opt no-new-privileges:true \\
    --tmpfs /run:rw,noexec,nosuid,nodev,mode=0755,size=16m \\
    --tmpfs /var/log/nordvpn:rw,noexec,nosuid,nodev,size=32m \\
    --env "HOST_MTU=\${mtu}" --dns 1.1.1.1 --dns 8.8.8.8 \$ipv6_sysctls \\
    --volume ${NV_ID}:/var/lib/nordvpn ${NV_IMAGE} logout >/dev/null 2>&1 ||
    echo "Warning: could not revoke NordVPN token, revoke it manually at https://my.nordaccount.com/dashboard/nordvpn/access-tokens/" >&2
  "\${DOCKER}" volume rm --force ${NV_ID} ${WS_ID} >/dev/null 2>&1
  "\${DOCKER}" image rm ${NV_IMAGE} ${SS_IMAGE} ${WS_IMAGE} ${YQ_IMAGE} ubuntu:24.04 >/dev/null 2>&1
else
  echo "Warning: Docker is not installed; skipped container cleanup and NordVPN token revocation" >&2
fi
echo "Remove all the files"
rm --recursive --force -- "${ROOT:?}"
EOL

  ##############################
  ###   Configuring services   ###
  ##############################

  SERVICES=()
  if [[ -f "${ROOT}/data/${SS_ID}.json" ]]; then
    write_channel_unit "${SS_ID}" "Shadowsocks" \
      "--mount type=bind,source=${ROOT}/data/${SS_ID}.json,destination=/etc/shadowsocks-rust/config.json,readonly" \
      "${SS_IMAGE} ssserver --log-without-time -c /etc/shadowsocks-rust/config.json"
  fi
  if [[ -f "${ROOT}/data/${WS_ID}.json" ]]; then
    write_channel_unit "${WS_ID}" "Shadowsocks-over-WebSockets" \
      "--volume ${WS_ID}:/data" \
      "--mount type=bind,source=${ROOT}/data/${WS_ID}.json,destination=/config/caddy/config.json,readonly" \
      "${WS_IMAGE} caddy run --config /config/caddy/config.json"
  fi

  local publish="" p unit_wants="network-online.target" unit_upholds=""
  for p in ${PUBLISH[@]+"${PUBLISH[@]}"}; do publish+=" --publish 0.0.0.0:${p}"; done
  if (( ${#SERVICES[@]} > 0 )); then
    unit_wants+=" ${SERVICES[*]}"
    if (( SYSTEMD_VER >= 249 )); then unit_upholds=$'\n'"Upholds=${SERVICES[*]}"; fi
  fi
  write_atomic "${SYSTEMD}/${TITLE}.service" 644 <<EOL
[Unit]
Description=NordVPN Gateway
Requires=docker.service
Wants=${unit_wants}
After=docker.service network-online.target
StartLimitIntervalSec=0${unit_upholds}

[Service]
ExecStartPre=-${DOCKER} rm --force --volumes ${NV_ID}
ExecStart=/bin/sh -c 'ipv6=""; [ -d /proc/sys/net/ipv6 ] && ipv6="--sysctl net.ipv6.conf.all.disable_ipv6=1 --sysctl net.ipv6.conf.default.disable_ipv6=1"; \\
  mtu=${HOST_MTU}; [ -r "/sys/class/net/${DEV}/mtu" ] && mtu=\$\$(cat "/sys/class/net/${DEV}/mtu"); \\
  exec ${DOCKER} run --rm --pull=never --name ${NV_ID} --init \\
  --tmpfs /run:rw,noexec,nosuid,nodev,mode=0755,size=16m \\
  --tmpfs /var/log/nordvpn:rw,noexec,nosuid,nodev,size=32m \\
  --env TINI_KILL_PROCESS_GROUP=1 --security-opt no-new-privileges:true \\
  --cap-drop ALL --cap-add NET_ADMIN --cap-add NET_RAW --cap-add CHOWN --cap-add SETGID \\
  --sysctl net.ipv4.conf.all.src_valid_mark=1 \\
  \$\$ipv6 --dns 1.1.1.1 --dns 8.8.8.8 \\
  --log-opt max-size=10m --log-opt max-file=3 \\
  --env "HOST_MTU=\$\$mtu" --env "GROUP=${group}" \\
  --env "ALLOW_TCP=${ALLOW_TCP[*]-}" --env "ALLOW_UDP=${ALLOW_UDP[*]-}" \\
  --volume ${NV_ID}:/var/lib/nordvpn \\
  --mount type=bind,source=${ROOT}/settings/${NV_ID},destination=/settings,readonly \\
  ${publish:+${publish# } }${NV_IMAGE}'
ExecStartPost=/bin/sh -c 'for i in \$\$(seq 1 30); do kill -0 "\$\$MAINPID" 2>/dev/null || exit 1; timeout 5s ${DOCKER} exec ${NV_ID} test -e /run/vpn.status 2>/dev/null && exit 0; sleep 1; done; exit 1'
ExecStop=-${DOCKER} stop --time 15 ${NV_ID}
ExecStopPost=-${DOCKER} rm --force --volumes ${NV_ID}
SuccessExitStatus=143
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target docker.service
EOL

  # Start and enable services
  systemctl daemon-reload
  systemctl reset-failed "${TITLE}.service" "${TITLE}-${SS_ID}.service" "${TITLE}-${WS_ID}.service" >/dev/null 2>&1 || :
  systemctl restart "${TITLE}.service" || {
    systemctl stop "${TITLE}.service" >/dev/null 2>&1 || :
    error "The guard against leaks does not start, see 'journalctl -u ${TITLE}.service'"
  }
  systemctl reenable "${TITLE}.service" >/dev/null 2>&1 || warn "Could not enable ${TITLE}.service on boot"

  # Save and show the guide
  local guide_plain
  GUIDE="$(info "NordVPN Gateway")"$'\n\n'"${GUIDE}"
  guide_plain="$(printf '%s\n' "${GUIDE}" | LC_ALL=C sed 's/\x1B\[[0-?]*[ -/]*[@-~]//g; s/\x1B(B//g; s/\x0F//g')"
  write_atomic "${ROOT}/guide.txt" 600 <<<"${guide_plain}"
  clear_screen
  printf '%s\n' "${GUIDE}"

  # Wait for the tunnel
  note ""
  note "Wait for the tunnel..."
  for _ in $(seq 1 36); do
    [[ "$("${DOCKER}" inspect --format '{{.State.Health.Status}}' "${NV_ID}" 2>/dev/null || :)" == "healthy" ]] && break
    sleep 5
  done
  "${DOCKER}" logs --tail 3 "${NV_ID}" 2>/dev/null || :
  [[ "$("${DOCKER}" inspect --format '{{.State.Health.Status}}' "${NV_ID}" 2>/dev/null || :)" == "healthy" ]] ||
    error "The tunnel is not up yet, the containers keep trying, see 'docker logs ${NV_ID}'"
}

if [[ -z "${BASH_SOURCE[0]-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then main "$@"; fi
