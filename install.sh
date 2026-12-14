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
GUIDE="" PUBLIC="" DEV="" IP="" DOCKER="" MODPROBE="" PROBE_DEV=""
CV_ENDPOINT="" CV_COMPILED="" CV_CLEAN="" CLEANUP_IMAGE="" PREV_GW_IMAGE=""
HOST_MTU=1500 SYSTEMD_VER=0 HAS_COLOR=0 NV_VOL_CLEANUP=0
IPV6_SYSCTLS=() DISABLED_CHANNELS=() SERVICES=()
PUBLISH=() ALLOW_TCP=() ALLOW_UDP=() USED_PORTS=() CLEANUP_PATHS=()
CIPHER="chacha20-ietf-poly1305"
YQ_IMAGE="mikefarah/yq:4" # specified for stability
SS_IMAGE="ghcr.io/shadowsocks/ssserver-rust:latest"
WS_IMAGE="ghcr.io/give-me/outlinecaddy:latest"
NV_IMAGE="localhost/${TITLE}/nordvpn"
CV_IMAGE="localhost/${TITLE}/custom"
SS_ID="shadowsocks-ss"
WS_ID="shadowsocks-ws"
GW_ID="gateway"
NV_CONF="${ROOT}/settings/nordvpn"
CV_CONF="${ROOT}/settings/custom"
CV_DATA="${ROOT}/data/custom"
LEGACY_NV_CONF="${ROOT}/settings/gateway"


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
  IFS= read -r "$@" REPLY || eof=1
  REPLY="${REPLY#"${REPLY%%[! $'\t\r']*}"}"
  REPLY="${REPLY%"${REPLY##*[! $'\t\r']}"}"
  if [[ -z "${REPLY}" ]]; then (( ! eof )) || error "There is no input"; return 1; fi
}

prompt() {
  local path_mode=0 c="" r=""
  if [[ "${1-}" == "--path" ]]; then path_mode=1; shift; fi
  while :; do
    if (( path_mode )) && [[ -t 0 && -t 2 ]]; then
      if (( HAS_COLOR )); then c=$'\001'"$(tput setaf 6)"$'\002'; r=$'\001'"$(tput sgr0)"$'\002'; fi
      ! read_line -e -p "${c}${1} [and press Enter]: ${r}" || return 0
    else
      ask "${1} [and press Enter]:"
      ! read_line || return 0
    fi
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
  [[ -z "${PROBE_DEV}" ]] || ip link del "${PROBE_DEV}" 2>/dev/null || :
  if (( NV_VOL_CLEANUP )) && [[ -n "${DOCKER}" ]] && "${DOCKER}" volume inspect "${GW_ID}" >/dev/null 2>&1; then
    nordvpn logout --persist-token >/dev/null 2>&1 || :
    "${DOCKER}" volume rm --force "${GW_ID}" >/dev/null 2>&1 || :
  fi
  if [[ -n "${CLEANUP_IMAGE}" && -n "${DOCKER}" ]]; then
    "${DOCKER}" image rm "${CLEANUP_IMAGE}" >/dev/null 2>&1 || :
  fi
}

has()  { command -v "${1}" >/dev/null 2>&1; }
trim() { local s="${1}"; s="${s#"${s%%[![:space:]]*}"}"; s="${s%"${s##*[![:space:]]}"}"; printf '%s' "${s}"; }

write_atomic() {
  local dst="${1}" mode="${2}" owner="${3-}" tmp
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
  local file="${1}" line key val allowed k
  shift
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line%$'\r'}"
    [[ -n "${line}" && "${line}" != \#* ]] || continue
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

is_ipv4_cidr() {
  local ip="${1%/*}" m="${1#*/}"
  if [[ "${ip}" == "${1}" ]]; then is_ipv4 "${ip}"
  else is_ipv4 "${ip}" && [[ "${m}" =~ ^(0|[1-9][0-9]?)$ ]] && (( m <= 32 )); fi
}

is_ipv6_addr() {
  local raw="${1}" left="" right="" side seg part groups=0 idx
  local -a parts=()
  [[ "${raw}" != *$'\n'* && "${raw#*:}" == *:* && "${raw}" != *:::* && "${raw}" != *::*::* && "${raw}" != *.*:* ]] || return 1
  if [[ "${raw}" == *::* ]]; then left="${raw%%::*}" right="${raw#*::}"; else left="${raw}"; fi
  for side in L R; do
    seg="${left}"; [[ "${side}" == "L" ]] || seg="${right}"
    [[ -n "${seg}" ]] || continue
    [[ "${seg}" != :* && "${seg}" != *: ]] || return 1
    IFS=':' read -ra parts <<<"${seg}"
    idx=0
    for part in ${parts[@]+"${parts[@]}"}; do
      idx=$((idx + 1))
      if [[ "${part}" == *.* ]]; then
        if [[ "${side}" == "L" && -n "${right}" ]] || (( idx != ${#parts[@]} )) || ! is_ipv4 "${part}"; then return 1; fi
        groups=$((groups + 2))
      elif [[ "${part}" =~ ^[0-9A-Fa-f]{1,4}$ ]]; then groups=$((groups + 1))
      else return 1; fi
    done
  done
  if [[ "${raw}" == *::* ]]; then (( groups <= 7 )); else (( groups == 8 )); fi
}

is_ipv6_token() {
  local mode="${1}" tok="${2}" addr mask zone
  if [[ "${mode}" == "dns" ]]; then
    [[ "${tok}" != */* ]] || return 1
    addr="${tok%%%*}"
    if [[ "${addr}" != "${tok}" ]]; then zone="${tok#*%}"; [[ "${zone}" =~ ^[A-Za-z0-9._-]+$ ]] || return 1; fi
  else
    [[ "${tok}" != *%* ]] || return 1
    addr="${tok%/*}"
    if [[ "${addr}" != "${tok}" ]]; then
      mask="${tok#*/}"
      if [[ ! "${mask}" =~ ^(0|[1-9][0-9]{0,2})$ ]] || (( mask > 128 )) || { [[ "${mode}" == "addr" ]] && (( mask < 1 )); }; then return 1; fi
    fi
  fi
  is_ipv6_addr "${addr}"
}

is_hostname() {
  local LC_ALL=C h="${1%.}"
  (( ${#h} >= 1 && ${#h} <= 253 )) &&
    [[ "${h}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$ ]] &&
    [[ ! "${h##*.}" =~ ^[0-9]+$ ]]
}

is_port()          { [[ "${1}" =~ ^[1-9][0-9]{0,4}$ ]] && (( 1 <= 10#${1} && 10#${1} <= 65535 )); }
is_nordvpn_group() { local LC_ALL=C; [[ "${1}" =~ ^[A-Za-z0-9][A-Za-z0-9_\ -]{0,63}$ ]]; }
is_ws_path()       { local LC_ALL=C; [[ "${1}" != "." && "${1}" != ".." && "${1}" =~ ^[A-Za-z0-9._-]+$ ]]; }
is_wg_key()        { [[ "${1}" =~ ^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw048]=$ && "${1}" != "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=" ]]; }
is_awg_key()       { case "${1}" in jc|jmin|jmax|s1|s2|s3|s4|h1|h2|h3|h4|i1|i2|i3|i4|i5) return 0 ;; *) return 1 ;; esac; }

is_redirect_url() {
  local LC_ALL=C p=""
  [[ "${1}" =~ ^https?://([A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?|\[[0-9A-Fa-f:]+\])(:([1-9][0-9]{0,4}))?([/?#][!-~]*)?$ ]] || return 1
  [[ "${1}" != *[\'\"\\]* ]] || return 1
  p="${BASH_REMATCH[4]-}"
  [[ -z "${p}" ]] || (( 10#${p} <= 65535 ))
}

ipv4_to_int() {
  local a b c d
  IFS='.' read -r a b c d <<<"${1}"
  printf '%s' $(( (10#${a} << 24) | (10#${b} << 16) | (10#${c} << 8) | 10#${d} ))
}

net_cidr() {
  local ip="${1%/*}" m="${1#*/}" mask ip_int n
  [[ "${ip}" != "${1}" ]] || m=32
  m=$((10#${m}))
  if (( m == 0 )); then printf '0.0.0.0/0'; return 0; fi
  mask=$(( (0xFFFFFFFF << (32 - m)) & 0xFFFFFFFF ))
  ip_int="$(ipv4_to_int "${ip}")"
  n=$(( ip_int & mask ))
  printf '%d.%d.%d.%d/%d' $(( (n >> 24) & 255 )) $(( (n >> 16) & 255 )) $(( (n >> 8) & 255 )) $(( n & 255 )) "${m}"
}

cidrs_overlap() {
  is_ipv4_cidr "${1}" && is_ipv4_cidr "${2}" || return 1
  local ip1="${1%/*}" m1="${1#*/}" ip2="${2%/*}" m2="${2#*/}" min_m mask n1 n2
  [[ "${ip1}" != "${1}" ]] || m1=32
  [[ "${ip2}" != "${2}" ]] || m2=32
  m1=$((10#${m1})) m2=$((10#${m2}))
  min_m=$((m1 < m2 ? m1 : m2))
  (( min_m > 0 )) || return 0
  mask=$(( (0xFFFFFFFF << (32 - min_m)) & 0xFFFFFFFF ))
  n1="$(ipv4_to_int "${ip1}")" n2="$(ipv4_to_int "${ip2}")"
  (( (n1 & mask) == (n2 & mask) ))
}

# Validate raw WireGuard config on host and compile canonical pipe-separated runtime data
compile_wireguard() {
  local LC_ALL=C file="${1}" line sec="" next_sec key val item host port mask net canon derived_pub=""
  local priv="" mtu="" has_if=0 has_priv=0 has_mtu=0 has_dom=0 has_def=0 has_lo=0 has_hi=0
  local peer_n=0 p_pub="" p_psk="" p_ep="" p_ka="" p_allow="" has_pub=0 has_psk=0 has_ep=0 has_ka=0
  local -a items=() addrs=() nets=() dns=() p_pref=() p_pubs=() p_psks=() p_eps=() p_allows=() p_kas=() seen_pref=() docker_nets=()
  CV_ENDPOINT="" CV_COMPILED="" CV_CLEAN=""
  [[ -f "${file}" && -r "${file}" ]] || { warn "Custom VPN config is not readable: ${file}"; return 1; }
  CV_CLEAN="$(tr -d '\r' <"${file}")"
  CV_CLEAN="${CV_CLEAN#$'\xEF\xBB\xBF'}"

  store_peer() {
    local existing pref ep_host
    [[ -n "${p_pub}" ]]   || { warn "Invalid WireGuard config: [Peer] #${peer_n} is missing PublicKey"; return 1; }
    [[ -n "${p_ep}" ]]    || { warn "Invalid WireGuard config: [Peer] #${peer_n} is missing Endpoint"; return 1; }
    [[ -n "${p_allow}" ]] || { warn "Invalid WireGuard config: [Peer] #${peer_n} has no IPv4 AllowedIPs"; return 1; }
    for existing in ${p_pubs[@]+"${p_pubs[@]}"}; do
      [[ "${existing}" != "${p_pub}" ]] || { warn "Invalid WireGuard config: duplicate PublicKey in [Peer] #${peer_n}"; return 1; }
    done
    for pref in ${p_pref[@]+"${p_pref[@]}"}; do
      if [[ " ${seen_pref[*]-} " == *" ${pref} "* ]]; then
        warn "Invalid WireGuard config: conflicting AllowedIPs prefix in [Peer] #${peer_n}"; return 1
      fi
    done
    seen_pref+=(${p_pref[@]+"${p_pref[@]}"})
    ep_host="${p_ep%:*}"
    is_ipv4 "${ep_host}" || has_dom=1
    p_pubs+=("${p_pub}") p_psks+=("${p_psk}") p_eps+=("${p_ep}") p_allows+=("${p_allow}") p_kas+=("${p_ka:-25}")
  }

  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line%%[#;]*}"; line="$(trim "${line}")"
    [[ -n "${line}" ]] || continue
    if [[ "${line}" =~ ^\[([^][]+)\]$ ]]; then
      next_sec="$(trim "${BASH_REMATCH[1]}")"
      [[ -n "${next_sec}" ]] || { warn "Invalid WireGuard config: empty section header"; return 1; }
      if [[ "${sec}" == "peer" ]]; then store_peer || return 1; fi
      sec="${next_sec,,}"
      if [[ "${sec}" == "interface" ]]; then
        (( ! has_if )) || { warn "Invalid WireGuard config: multiple [Interface] sections"; return 1; }
        has_if=1
      elif [[ "${sec}" == "peer" ]]; then
        peer_n=$((peer_n + 1))
        p_pub="" p_psk="" p_ep="" p_ka="" p_allow="" has_pub=0 has_psk=0 has_ep=0 has_ka=0
        p_pref=()
      else
        warn "Invalid WireGuard config: unknown section '[${next_sec}]'"; return 1
      fi
      continue
    fi
    [[ "${line}" != \[* && "${line}" == *=* && -n "${sec}" ]] || { warn "Invalid WireGuard config: malformed line"; return 1; }
    key="$(trim "${line%%=*}")"; key="${key,,}"; val="$(trim "${line#*=}")"
    [[ "${key}" =~ ^[a-z][a-z0-9_-]*$ ]] || { warn "Invalid WireGuard config: malformed key in [${sec}]"; return 1; }
    if is_awg_key "${key}"; then
      warn "Unsupported custom VPN config: AmneziaWG obfuscation ('${key}') is not supported (standard WireGuard only)"; return 1
    fi
    case "${sec}:${key}" in
      interface:privatekey)
        if (( has_priv )) || ! is_wg_key "${val}"; then warn "Invalid WireGuard config: invalid or duplicate PrivateKey"; return 1; fi
        priv="${val}" has_priv=1 ;;
      interface:address)
        [[ -n "${val}" ]] || { warn "Invalid WireGuard config: empty Address"; return 1; }
        IFS=$', \t' read -ra items <<<"${val}"
        for item in ${items[@]+"${items[@]}"}; do
          item="$(trim "${item}")"; [[ -n "${item}" ]] || continue
          if is_ipv6_token addr "${item}"; then continue; fi
          if ! is_ipv4_cidr "${item}" || ! is_ipv4_usable "${item%/*}"; then
            warn "Invalid WireGuard config: invalid IPv4 Address '${item}'"; return 1
          fi
          if [[ "${item}" == */* ]]; then
            mask="${item#*/}"; (( mask >= 1 )) || { warn "Invalid WireGuard config: invalid Address prefix '${item}'"; return 1; }
          else item+="/32"; fi
          if [[ " ${addrs[*]-} " != *" ${item} "* ]]; then addrs+=("${item}"); nets+=("$(net_cidr "${item}")"); fi
        done ;;
      interface:dns)
        IFS=$', \t' read -ra items <<<"${val}"
        for item in ${items[@]+"${items[@]}"}; do
          item="$(trim "${item}")"; [[ -n "${item}" ]] || continue
          if is_ipv6_token dns "${item}"; then continue; fi
          if is_ipv4 "${item}"; then
            is_ipv4_usable "${item}" || { warn "Invalid WireGuard config: invalid IPv4 DNS '${item}'"; return 1; }
            [[ " ${dns[*]-} " == *" ${item} "* ]] || dns+=("${item}")
          elif ! is_hostname "${item}"; then
            warn "Invalid WireGuard config: invalid DNS '${item}'"; return 1
          fi
        done ;;
      interface:mtu)
        if (( has_mtu )) || [[ ! "${val}" =~ ^[1-9][0-9]{2,4}$ ]] || (( val < 576 || val > 65535 )); then
          warn "Invalid WireGuard config: invalid or duplicate MTU '${val}'"; return 1
        fi
        mtu="${val}" has_mtu=1 ;;
      interface:listenport|interface:fwmark|interface:table|interface:saveconfig|interface:preup|interface:postup|interface:predown|interface:postdown) ;;
      peer:publickey)
        if (( has_pub )) || ! is_wg_key "${val}"; then warn "Invalid WireGuard config: invalid or duplicate PublicKey"; return 1; fi
        p_pub="${val}" has_pub=1 ;;
      peer:presharedkey)
        if (( has_psk )) || ! is_wg_key "${val}"; then warn "Invalid WireGuard config: invalid or duplicate PresharedKey"; return 1; fi
        p_psk="${val}" has_psk=1 ;;
      peer:endpoint)
        (( ! has_ep )) || { warn "Invalid WireGuard config: duplicate Endpoint in [Peer] #${peer_n}"; return 1; }
        if [[ "${val}" == \[*\]:* || "${val#*:}" == *:* ]]; then
          warn "Invalid WireGuard config: IPv6-only Endpoint '${val}' is not supported (use IPv4 or domain)"; return 1
        fi
        host="${val%:*}" port="${val##*:}"
        if [[ "${val}" != *:* ]] || ! is_port "${port}" ||
          ! { is_ipv4_usable "${host}" || { is_hostname "${host}" && [[ "${host%.}" == *.* ]]; }; }; then
          warn "Invalid WireGuard config: invalid Endpoint '${val}'"; return 1
        fi
        p_ep="${val}" has_ep=1 ;;
      peer:allowedips)
        [[ -n "${val}" ]] || { warn "Invalid WireGuard config: empty AllowedIPs in [Peer] #${peer_n}"; return 1; }
        IFS=',' read -ra items <<<"${val}"
        for item in ${items[@]+"${items[@]}"}; do
          item="$(trim "${item}")"; [[ -n "${item}" ]] || continue
          if is_ipv6_token cidr "${item}"; then continue; fi
          is_ipv4_cidr "${item}" || { warn "Invalid WireGuard config: invalid IPv4 AllowedIPs '${item}'"; return 1; }
          canon="$(net_cidr "${item}")"
          if [[ " ${p_pref[*]-} " != *" ${canon} "* ]]; then p_pref+=("${canon}"); p_allow+="${p_allow:+, }${item}"; fi
          [[ "${canon}" != "0.0.0.0/0" ]]   || has_def=1
          [[ "${canon}" != "0.0.0.0/1" ]]   || has_lo=1
          [[ "${canon}" != "128.0.0.0/1" ]] || has_hi=1
        done ;;
      peer:persistentkeepalive)
        (( ! has_ka )) || { warn "Invalid WireGuard config: duplicate PersistentKeepalive"; return 1; }
        if [[ "${val,,}" == "off" ]]; then p_ka="0"
        elif [[ "${val}" =~ ^(0|[1-9][0-9]{0,4})$ ]] && (( 10#${val} <= 65535 )); then p_ka="${val}"
        else warn "Invalid WireGuard config: invalid PersistentKeepalive '${val}'"; return 1; fi
        has_ka=1 ;;
      *) warn "Invalid WireGuard config: unsupported key '${key}' in [${sec}]"; return 1 ;;
    esac
  done <<<"${CV_CLEAN}"

  if [[ "${sec}" == "peer" ]]; then store_peer || return 1; fi
  [[ -n "${priv}" ]]        || { warn "Invalid WireGuard config: missing PrivateKey"; return 1; }
  (( ${#addrs[@]} > 0 ))    || { warn "Invalid WireGuard config: no IPv4 Address"; return 1; }
  (( ${#p_pubs[@]} > 0 ))   || { warn "Invalid WireGuard config: no [Peer] section"; return 1; }
  if has wg; then
    derived_pub="$(printf '%s\n' "${priv}" | wg pubkey 2>/dev/null || :)"
    for item in "${p_pubs[@]}"; do
      [[ -z "${derived_pub}" || "${item}" != "${derived_pub}" ]] || { warn "Invalid WireGuard config: [Peer] PublicKey matches PrivateKey"; return 1; }
    done
  fi
  if (( ! has_def && ! (has_lo && has_hi) )); then
    warn "Invalid WireGuard config: AllowedIPs must cover all IPv4 traffic (0.0.0.0/0)"; return 1
  fi
  local subnets="${DOCKER_SUBNETS-}"
  if [[ -z "${subnets}" && -n "${DOCKER}" ]]; then
    subnets="$("${DOCKER}" network inspect bridge --format '{{range .IPAM.Config}}{{println .Subnet}}{{end}}' 2>/dev/null | grep --extended-regexp '^[0-9]+\.' | tr '\n' ' ' || :)"
    [[ -n "${subnets}" ]] || subnets="$(ip -4 -oneline route show dev docker0 proto kernel scope link 2>/dev/null | awk '{print $1}' | tr '\n' ' ' || :)"
  fi
  IFS=$' \t' read -ra docker_nets <<<"${subnets//$'\n'/ }"
  for item in "${addrs[@]}"; do
    for net in ${docker_nets[@]+"${docker_nets[@]}"}; do
      if cidrs_overlap "${item}" "${net}"; then
        warn "Invalid WireGuard config: Address '${item}' overlaps Docker subnet '${net}'"; return 1
      fi
    done
    for host in "${p_eps[@]}"; do
      host="${host%:*}"
      if is_ipv4 "${host}" && [[ "${host}" == "${item%/*}" ]]; then
        warn "Invalid WireGuard config: Endpoint '${host}' matches Address '${item}'"; return 1
      fi
    done
  done

  CV_ENDPOINT="${p_eps[*]}"
  printf -v CV_COMPILED 'priv|%s\nmtu|%s\naddr|%s\nnet|%s\ndns|%s\ndom|%s' \
    "${priv}" "${mtu}" "${addrs[*]}" "${nets[*]}" "${dns[*]-}" "${has_dom}"
  local i peer_line
  for i in "${!p_pubs[@]}"; do
    printf -v peer_line 'peer|%s|%s|%s|%s|%s' "${p_pubs[i]}" "${p_psks[i]}" "${p_eps[i]}" "${p_allows[i]}" "${p_kas[i]}"
    CV_COMPILED+=$'\n'"${peer_line}"
  done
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
  ports="$("${DOCKER}" port "${GW_ID}" 2>/dev/null || :)"
  if grep --quiet --extended-regexp "/${proto} -> .*:${port}$" <<<"${ports}"; then return 1; fi
  ss_out="$(ss -H -"${ss_opts}" "sport = :${port}")"
  if [[ -n "${ss_out}" ]]; then return 0; fi
  while IFS= read -r name; do
    [[ -n "${name}" && "${name}" != "${GW_ID}" ]] || continue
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
    --volume "${GW_ID}:/var/lib/nordvpn" ${extra[@]+"${extra[@]}"} "${NV_IMAGE}" "$@"
}

probe_wireguard() {
  [[ -z "${VPN_SKIP_ROOT_CHECK-}" ]] || return 0
  "${MODPROBE}" -- wireguard 2>/dev/null || :
  PROBE_DEV="wgp-$$"
  if ip link add dev "${PROBE_DEV}" type wireguard 2>/dev/null; then
    ip link del "${PROBE_DEV}" 2>/dev/null || :
    PROBE_DEV=""
  else
    PROBE_DEV=""
    error "Host kernel does not support WireGuard (cannot create WireGuard interface)"
  fi
}

stop_services() {
  systemctl stop "${TITLE}.service" "${TITLE}-${SS_ID}.service" "${TITLE}-${WS_ID}.service" >/dev/null 2>&1 || :
  "${DOCKER}" rm --force --volumes "${GW_ID}" "${SS_ID}" "${WS_ID}" >/dev/null 2>&1 || :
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
Description=VPN Gateway (${label})
BindsTo=${TITLE}.service
After=${TITLE}.service
StartLimitIntervalSec=0

[Service]
ExecStartPre=-${DOCKER} rm --force --volumes ${id}
ExecStart=${DOCKER} run --rm --pull=never --name ${id} --network container:${GW_ID} \\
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
  local mode="${1}" dst="${2}"
  cat >"${dst}" <<'EOL'
#!/bin/bash
set -o nounset
STATUS="/run/vpn.status" SLEEP_PID="" DEV="" DEV_MTU=1500 UPLINK_MTU=1500
NFT_FAMILY="inet" NFT_V6_IN="" NFT_V6_POST=""
ALLOW_TCP_LIST=() ALLOW_UDP_LIST=()

log()    { echo "$(date '+%Y-%m-%d %H:%M:%S') ${1}"; }
pause()  { sleep "${1}" & SLEEP_PID=$!; wait "${SLEEP_PID}" 2>/dev/null || :; SLEEP_PID=""; }
status() { printf '%s %s\n' "${1}" "$(date +%s)" >"${STATUS}.tmp" && mv --force -- "${STATUS}.tmp" "${STATUS}"; }

detect_uplink() {
  DEV="$(ip -4 route show default 2>/dev/null | awk 'NR==1 {for (i=1; i<=NF; i++) if ($i=="dev") {print $(i+1); exit}}')"
  DEV="${DEV:-eth0}"
  DEV_MTU="$(cat "/sys/class/net/${DEV}/mtu" 2>/dev/null || echo 1500)"
  UPLINK_MTU="${HOST_MTU:-1500}"
  if [[ ! "${DEV_MTU}" =~ ^[1-9][0-9]{2,4}$ ]] || (( DEV_MTU < 576 || DEV_MTU > 65535 )); then DEV_MTU=1500; fi
  if [[ ! "${UPLINK_MTU}" =~ ^[1-9][0-9]{2,4}$ ]] || (( UPLINK_MTU < 576 || UPLINK_MTU > 65535 )); then UPLINK_MTU=1500; fi
}

guard_base() {
  local eth0_ip port
  IFS=$' \t' read -ra ALLOW_TCP_LIST <<<"${ALLOW_TCP:-}"
  IFS=$' \t' read -ra ALLOW_UDP_LIST <<<"${ALLOW_UDP:-}"
  detect_uplink
  if (( UPLINK_MTU < DEV_MTU )); then ip link set dev "${DEV}" mtu "${UPLINK_MTU}" || return 1; fi
  # Route allowlisted TCP/UDP replies and eth0-bound PMTUD lookups via main
  for port in ${ALLOW_TCP_LIST[@]+"${ALLOW_TCP_LIST[@]}"}; do
    ip rule del iif lo ipproto 6 sport "${port}" lookup main priority 32000 2>/dev/null || :
    ip rule add iif lo ipproto 6 sport "${port}" lookup main priority 32000 || return 1
  done
  for port in ${ALLOW_UDP_LIST[@]+"${ALLOW_UDP_LIST[@]}"}; do
    ip rule del iif lo ipproto 17 sport "${port}" lookup main priority 32000 2>/dev/null || :
    ip rule add iif lo ipproto 17 sport "${port}" lookup main priority 32000 || return 1
  done
  while IFS= read -r eth0_ip; do
    [[ "${eth0_ip}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || continue
    ip rule del iif lo from "${eth0_ip}/32" lookup main priority 32050 2>/dev/null || :
    ip rule add iif lo from "${eth0_ip}/32" lookup main priority 32050 || return 1
  done < <(ip -4 -o addr show dev "${DEV}" scope global 2>/dev/null | awk '{sub(/\/.*/, "", $4); print $4}')
  if [[ -d /proc/sys/net/ipv6 ]]; then
    NFT_FAMILY="inet"
    NFT_V6_IN='add rule inet gateway input iifname != lo meta nfproto ipv6 drop'
    NFT_V6_POST='add rule inet gateway postrouting oifname != lo meta nfproto ipv6 drop'
  else
    NFT_FAMILY="ip" NFT_V6_IN="" NFT_V6_POST=""
  fi
}

probe_net() {
  { ping -q -c 1 -W 5 1.1.1.1 || ping -q -c 1 -W 5 8.8.8.8 ||
    curl -4 -fsS -m 5 -o /dev/null https://1.1.1.1 || curl -4 -fsS -m 5 -o /dev/null https://8.8.8.8; } >/dev/null 2>&1
}

run_monitor() {
  local failures=0 healthy=0 was_healthy
  while :; do
    vpn_tick
    if vpn_check || { pause 5 && vpn_check; }; then
      was_healthy=${healthy} healthy=1 failures=0
      status healthy || vpn_cleanup 1
      if (( ! was_healthy )); then log "The tunnel is up: $(vpn_up_msg)"; fi
      pause 15
      continue
    fi
    healthy=0 failures=$((failures + 1))
    status unhealthy || vpn_cleanup 1
    if (( failures > 4 )) || ! vpn_alive; then
      log "Recovery failed, exit to let systemd restart the service"
      vpn_cleanup 1
    fi
    log "The tunnel is down (recovery attempt ${failures})"
    vpn_recover "${failures}"
  done
}
EOL
  if [[ "${mode}" == "nordvpn" ]]; then
    cat >>"${dst}" <<'EOL'

SETTINGS="/settings"

vpn_cleanup() {
  trap - TERM INT
  local rc="${1:-0}"
  [[ -z "${SLEEP_PID}" ]] || kill "${SLEEP_PID}" 2>/dev/null || :
  timeout --foreground --kill-after=5s 10s /etc/init.d/nordvpn stop >/dev/null 2>&1 || :
  exit "${rc}"
}
trap 'vpn_cleanup 143' TERM
trap 'vpn_cleanup 130' INT

nordvpn() { timeout --foreground --signal=INT --kill-after=5s "${TIMEOUT:-60}s" /usr/bin/nordvpn "$@" </dev/null; }
apply()   { local out; out="$(nordvpn "$@" 2>&1)" || grep --quiet --ignore-case "already" <<<"${out}" || { log "Cannot apply '$*': ${out}"; return 1; }; }
verify()  { grep --quiet --ignore-case -- "${2}" <<<"${1}" || { log "Cannot verify '${2}'"; vpn_cleanup 1; }; }

read_token() {
  local line val=""
  [[ -r "${SETTINGS}" ]] || return 1
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line%$'\r'}"
    [[ "${line}" == token=* ]] || continue
    val="${line#token=}"
    if [[ "${val}" == \'*\' ]]; then val="${val#\'}"; val="${val%\'}"; val=${val//\'\\\'\'/\'}; fi
    break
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
  local port
  guard_base || return 1
  timeout --foreground --kill-after=5s 30s nft -f - <<EOF
add table ${NFT_FAMILY} gateway
flush table ${NFT_FAMILY} gateway
add chain ${NFT_FAMILY} gateway input { type filter hook input priority 0; policy accept; }
${NFT_V6_IN}
add rule ${NFT_FAMILY} gateway input iifname "nordlynx" ct state established,related accept
add rule ${NFT_FAMILY} gateway input iifname "nordlynx" drop
add chain ${NFT_FAMILY} gateway postrouting { type filter hook postrouting priority 0; policy accept; }
${NFT_V6_POST}
add rule ${NFT_FAMILY} gateway postrouting oifname != { lo, nordlynx } meta mark != 0xe1f1 drop
add rule ${NFT_FAMILY} gateway postrouting oifname != { lo, nordlynx } ct state invalid,untracked drop
add rule ${NFT_FAMILY} gateway postrouting oifname != { lo, nordlynx } ct direction original ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16 } drop
$(for port in ${ALLOW_TCP_LIST[@]+"${ALLOW_TCP_LIST[@]}"}; do
  echo "add rule ${NFT_FAMILY} gateway postrouting oifname != { lo, nordlynx } ct direction original tcp dport ${port} drop"
  echo "add rule ${NFT_FAMILY} gateway postrouting oifname != { lo, nordlynx } ct direction original tcp sport ${port} drop"
done)
$(for port in ${ALLOW_UDP_LIST[@]+"${ALLOW_UDP_LIST[@]}"}; do
  echo "add rule ${NFT_FAMILY} gateway postrouting oifname != { lo, nordlynx } ct direction original udp dport ${port} drop"
  echo "add rule ${NFT_FAMILY} gateway postrouting oifname != { lo, nordlynx } ct direction original udp sport ${port} drop"
done)
EOF
}

configure() {
  local port settings
  IFS=$' \t' read -ra ALLOW_TCP_LIST <<<"${ALLOW_TCP:-}"
  IFS=$' \t' read -ra ALLOW_UDP_LIST <<<"${ALLOW_UDP:-}"
  apply set fwmark 0xe1f1 || vpn_cleanup 1
  apply set notify off || vpn_cleanup 1
  apply set lan-discovery off || :
  apply set routing on || :
  apply set meshnet off >/dev/null 2>&1 || :
  apply set protocol nordlynx || vpn_cleanup 1
  apply set firewall on || vpn_cleanup 1
  apply set killswitch on || vpn_cleanup 1
  apply set dns 1.1.1.1 8.8.8.8 || vpn_cleanup 1
  nordvpn allowlist remove all >/dev/null 2>&1 || :
  settings="$(nordvpn settings 2>&1)" || { log "Cannot read settings: ${settings}"; vpn_cleanup 1; }
  ! grep --quiet --ignore-case "^allowlisted" <<<"${settings}" || { log "Cannot clear allowlist"; vpn_cleanup 1; }
  for port in ${ALLOW_TCP_LIST[@]+"${ALLOW_TCP_LIST[@]}"}; do apply allowlist add port "${port}" protocol TCP || vpn_cleanup 1; done
  for port in ${ALLOW_UDP_LIST[@]+"${ALLOW_UDP_LIST[@]}"}; do apply allowlist add port "${port}" protocol UDP || vpn_cleanup 1; done
  settings="$(nordvpn settings 2>&1)" || { log "Cannot read settings: ${settings}"; vpn_cleanup 1; }
  verify "${settings}" "0xe1f1" && verify "${settings}" "nordlynx" &&
    verify "${settings}" "firewall:.*enabled" && verify "${settings}" "kill switch:.*enabled"
  if grep --quiet --ignore-case "^lan discovery:" <<<"${settings}"; then verify "${settings}" "lan discovery:.*disabled"; fi
  if grep --quiet --ignore-case "^routing:" <<<"${settings}"; then verify "${settings}" "routing:.*enabled"; fi
  for port in ${ALLOW_TCP_LIST[@]+"${ALLOW_TCP_LIST[@]}"}; do verify "${settings}" " ${port} .*tcp"; done
  for port in ${ALLOW_UDP_LIST[@]+"${ALLOW_UDP_LIST[@]}"}; do verify "${settings}" " ${port} .*udp"; done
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
    token="$(read_token)" || { log "Cannot read NordVPN token from ${SETTINGS}"; return 1; }
    nordvpn logout --persist-token >/dev/null 2>&1 || :
    if ! answer="$(nordvpn login --token "${token}" 2>&1)"; then
      log "Cannot log in: ${answer}"
      pause 30
      return 1
    fi
  fi
  apply set autoconnect off || return 1
}

connect() {
  status connecting || return 1
  login || return 1
  if [[ -n "${GROUP:-}" && "${GROUP}" != -* ]]; then
    TIMEOUT=120 nordvpn connect "${GROUP}" && return 0
    log "Cannot connect to ${GROUP}, try any server"
  fi
  TIMEOUT=120 nordvpn connect
}

vpn_tick() {
  local f
  for f in /var/log/nordvpn/*.log; do
    if [[ -f "${f}" ]] && (( $(stat -c %b "${f}" 2>/dev/null || echo 0) > 20480 )); then truncate -s 0 "${f}" 2>/dev/null || :; fi
  done
}
vpn_check()   { TIMEOUT=15 nordvpn status 2>/dev/null | tr '\r' '\n' | grep --quiet --ignore-case "^Status: Connected" && probe_net; }
vpn_up_msg()  { TIMEOUT=15 nordvpn status 2>/dev/null | tr '\r' '\n' | grep --extended-regexp '^(Server|IP):' | tr '\n' ' '; }
vpn_alive()   { TIMEOUT=15 nordvpn status >/dev/null 2>&1; }
vpn_recover() { if (( ${1} > 2 )); then TIMEOUT=15 nordvpn disconnect >/dev/null 2>&1 || :; fi; connect || pause 30; }

main_gw() {
  rm --force -- "${STATUS}"
  if ! guard; then log "The guard against leaks does not work"; exit 1; fi
  status starting || { log "Cannot write VPN status"; exit 1; }
  daemon_start || { log "The NordVPN daemon does not start"; vpn_cleanup 1; }
  if [[ "${1:-run}" == "login-file" ]]; then
    local token rc=0
    token="$(read_token)" || { echo "Cannot read NordVPN token from ${SETTINGS}" >&2; vpn_cleanup 1; }
    nordvpn logout --persist-token >/dev/null 2>&1 || :
    TIMEOUT=120 nordvpn login --token "${token}" || rc=$?
    vpn_cleanup "${rc}"
  elif [[ "${1:-run}" != "run" ]]; then
    local rc=0
    TIMEOUT=120 nordvpn "$@" || rc=$?
    vpn_cleanup "${rc}"
  fi
  trap 'vpn_cleanup 0' TERM INT
  configure
  connect || log "Cannot connect, keep trying"
  run_monitor
}

if [[ -z "${BASH_SOURCE[0]-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then main_gw "$@"; fi
EOL
  else
    cat >>"${dst}" <<'EOL'

CONFIG="/config" FWMARK="0xe1f1" RPF_MARK="0xe1f2" TABLE="51820"
PRIV_KEY="" MTU="" HAS_DOMAIN_ENDPOINT=0 RESOLVE_UID="" RESOLVE_GID=""
ADDRESSES=() NETS=() DNS_SERVERS=() PEER_PUBS=() PEER_PSKS=() PEER_EPS=() PEER_ALLOWEDS=() PEER_KAS=()

vpn_cleanup() {
  trap - TERM INT
  local rc="${1:-0}"
  rm --force -- /run/wg0.conf /run/wg0.conf.tmp
  [[ -z "${SLEEP_PID}" ]] || kill "${SLEEP_PID}" 2>/dev/null || :
  ip link del wg0 2>/dev/null || :
  exit "${rc}"
}
trap 'vpn_cleanup 143' TERM
trap 'vpn_cleanup 130' INT

is_ipv4() {
  [[ "${1}" =~ ^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})$ ]] &&
    (( BASH_REMATCH[1] <= 255 && BASH_REMATCH[2] <= 255 && BASH_REMATCH[3] <= 255 && BASH_REMATCH[4] <= 255 ))
}
is_ipv4_usable() { local a="${1%%.*}" rest="${1#*.}"; is_ipv4 "${1}" && (( a >= 1 && a != 127 && a < 224 )) && (( a != 169 || ${rest%%.*} != 254 )); }

load_wg() {
  local kind a b c d e
  PRIV_KEY="" MTU="" HAS_DOMAIN_ENDPOINT=0
  ADDRESSES=() NETS=() DNS_SERVERS=() PEER_PUBS=() PEER_PSKS=() PEER_EPS=() PEER_ALLOWEDS=() PEER_KAS=()
  [[ -f "${CONFIG}" && -r "${CONFIG}" ]] || { log "Custom VPN config is not readable: ${CONFIG}"; return 1; }
  while IFS='|' read -r kind a b c d e || [[ -n "${kind}" ]]; do
    case "${kind}" in
      priv) PRIV_KEY="${a}" ;;
      mtu)  MTU="${a}" ;;
      addr) [[ -z "${a}" ]] || IFS=' ' read -ra ADDRESSES <<<"${a}" ;;
      net)  [[ -z "${a}" ]] || IFS=' ' read -ra NETS <<<"${a}" ;;
      dns)  [[ -z "${a}" ]] || IFS=' ' read -ra DNS_SERVERS <<<"${a}" ;;
      dom)  HAS_DOMAIN_ENDPOINT="${a:-0}" ;;
      peer) PEER_PUBS+=("${a}") PEER_PSKS+=("${b}") PEER_EPS+=("${c}") PEER_ALLOWEDS+=("${d}") PEER_KAS+=("${e}") ;;
    esac
  done <"${CONFIG}"
  [[ -n "${PRIV_KEY}" ]] && (( ${#ADDRESSES[@]} > 0 && ${#PEER_PUBS[@]} > 0 ))
}

resolve_host() {
  local host="${1}" ns ip
  if is_ipv4 "${host}"; then is_ipv4_usable "${host}" && printf '%s' "${host}"; return $?; fi
  for ns in 1.1.1.1 8.8.8.8; do
    while IFS= read -r ip; do
      if is_ipv4_usable "${ip}"; then printf '%s' "${ip}"; return 0; fi
    done < <(setpriv --reuid "${RESOLVE_UID}" --regid "${RESOLVE_GID}" --clear-groups \
      timeout --foreground --kill-after=2s 5s \
      host -4 -W 3 -t A -- "${host}" "${ns}" 2>/dev/null | awk '/ has address / {print $NF}')
  done
  return 1
}

configure_dns() {
  local ip
  local -a dns_list=() src=(1.1.1.1 8.8.8.8)
  if (( ${#DNS_SERVERS[@]} > 0 )); then src=("${DNS_SERVERS[@]}"); fi
  for ip in "${src[@]}"; do
    [[ " ${dns_list[*]-} " != *" ${ip} "* ]] || continue
    dns_list+=("${ip}")
    (( ${#dns_list[@]} < 3 )) || break
  done
  { echo "options timeout:1 attempts:2"; for ip in "${dns_list[@]}"; do echo "nameserver ${ip}"; done; } >/etc/resolv.conf
}

guard() {
  local port ns prerouting_extra="" output_rules=""
  guard_base || return 1
  if (( HAS_DOMAIN_ENDPOINT )); then
    for ns in 1.1.1.1/32 8.8.8.8/32; do
      ip rule del uidrange "${RESOLVE_UID}-${RESOLVE_UID}" to "${ns}" lookup main priority 32100 2>/dev/null || :
      ip rule add uidrange "${RESOLVE_UID}-${RESOLVE_UID}" to "${ns}" lookup main priority 32100 || return 1
    done
    prerouting_extra="add rule ${NFT_FAMILY} gateway prerouting iifname != { lo, wg0 } fib daddr . iif type local ct mark 0x2 ct direction reply meta mark set ${RPF_MARK}"
    output_rules="add chain ${NFT_FAMILY} gateway output { type filter hook output priority 0; policy accept; }"$'\n'
    output_rules+="add rule ${NFT_FAMILY} gateway output meta skuid ${RESOLVE_UID} ip daddr { 1.1.1.1, 8.8.8.8 } udp dport 53 meta mark set ${FWMARK} ct mark set 0x2"$'\n'
    output_rules+="add rule ${NFT_FAMILY} gateway output meta skuid ${RESOLVE_UID} ip daddr { 1.1.1.1, 8.8.8.8 } tcp dport 53 meta mark set ${FWMARK} ct mark set 0x2"
  fi
  ip rule del fwmark "${RPF_MARK}" lookup main priority 32450 2>/dev/null || :
  ip rule add fwmark "${RPF_MARK}" lookup main priority 32450 || return 1
  ip rule del not fwmark "${FWMARK}" lookup "${TABLE}" priority 32500 2>/dev/null || :
  ip rule add not fwmark "${FWMARK}" lookup "${TABLE}" priority 32500 || return 1
  ip route replace blackhole default metric 1000 table "${TABLE}" || return 1
  timeout --foreground --kill-after=5s 30s nft -f - <<NFT
add table ${NFT_FAMILY} gateway
flush table ${NFT_FAMILY} gateway
add chain ${NFT_FAMILY} gateway prerouting { type filter hook prerouting priority -150; policy accept; }
$(for port in ${ALLOW_TCP_LIST[@]+"${ALLOW_TCP_LIST[@]}"}; do
  echo "add rule ${NFT_FAMILY} gateway prerouting iifname != { lo, wg0 } fib daddr . iif type local ct direction original tcp dport ${port} ct mark set 0x1"
done)
$(for port in ${ALLOW_UDP_LIST[@]+"${ALLOW_UDP_LIST[@]}"}; do
  echo "add rule ${NFT_FAMILY} gateway prerouting iifname != { lo, wg0 } fib daddr . iif type local ct direction original udp dport ${port} ct mark set 0x1"
done)
add rule ${NFT_FAMILY} gateway prerouting iifname != { lo, wg0 } fib daddr . iif type local ct mark 0x1 ct direction original meta mark set ${RPF_MARK}
add rule ${NFT_FAMILY} gateway prerouting iifname != { lo, wg0 } fib daddr . iif type local ct mark 0x3 ct direction reply meta mark set ${RPF_MARK}
${prerouting_extra}
add chain ${NFT_FAMILY} gateway input { type filter hook input priority 0; policy drop; }
${NFT_V6_IN}
add rule ${NFT_FAMILY} gateway input iifname "lo" accept
add rule ${NFT_FAMILY} gateway input ct state established,related accept
add rule ${NFT_FAMILY} gateway input iifname != { lo, wg0 } ct mark 0x1 accept
add chain ${NFT_FAMILY} gateway forward { type filter hook forward priority 0; policy drop; }
${output_rules}
add chain ${NFT_FAMILY} gateway postrouting { type filter hook postrouting priority 0; policy drop; }
${NFT_V6_POST}
add rule ${NFT_FAMILY} gateway postrouting oifname { lo, wg0 } accept
add rule ${NFT_FAMILY} gateway postrouting ct state invalid,untracked drop
add rule ${NFT_FAMILY} gateway postrouting oifname != { lo, wg0 } meta mark ${FWMARK} meta l4proto udp ct mark 0x0 ct direction original ct mark set 0x3
add rule ${NFT_FAMILY} gateway postrouting meta mark ${FWMARK} accept
$(for port in ${ALLOW_TCP_LIST[@]+"${ALLOW_TCP_LIST[@]}"}; do
  echo "add rule ${NFT_FAMILY} gateway postrouting ct mark 0x1 ct direction reply tcp sport ${port} accept"
done)
$(for port in ${ALLOW_UDP_LIST[@]+"${ALLOW_UDP_LIST[@]}"}; do
  echo "add rule ${NFT_FAMILY} gateway postrouting ct mark 0x1 ct direction reply udp sport ${port} accept"
done)
NFT
}

connect_wg() {
  local runtime="/run/wg0.conf" addr net i ep_ip derived_pub="" wg_body="" base_mtu max_mtu mtu rc=0
  status connecting || return 1
  ip link del wg0 2>/dev/null || :
  detect_uplink
  for i in "${!ADDRESSES[@]}"; do
    addr="${ADDRESSES[i]}" net="${NETS[i]:-${ADDRESSES[i]}}"
    if [[ -n "$(ip -4 route show dev "${DEV}" proto kernel scope link match "${addr%/*}" 2>/dev/null)" ||
      -n "$(ip -4 route show dev "${DEV}" proto kernel scope link root "${net}" 2>/dev/null)" ]]; then
      log "WireGuard Address ${addr} overlaps container subnet on ${DEV}"; return 1
    fi
  done
  derived_pub="$(printf '%s\n' "${PRIV_KEY}" | wg pubkey 2>/dev/null || :)"
  for i in "${!PEER_PUBS[@]}"; do
    [[ -z "${derived_pub}" || "${PEER_PUBS[i]}" != "${derived_pub}" ]] || { log "Peer PublicKey matches PrivateKey"; return 1; }
    ep_ip="$(resolve_host "${PEER_EPS[i]%:*}")" || { log "Cannot resolve endpoint ${PEER_EPS[i]}"; return 1; }
    wg_body+=$'\n'"[Peer]"$'\n'"PublicKey = ${PEER_PUBS[i]}"$'\n'
    [[ -z "${PEER_PSKS[i]}" ]] || wg_body+="PresharedKey = ${PEER_PSKS[i]}"$'\n'
    wg_body+="Endpoint = ${ep_ip}:${PEER_EPS[i]##*:}"$'\n'"AllowedIPs = ${PEER_ALLOWEDS[i]}"$'\n'"PersistentKeepalive = ${PEER_KAS[i]}"$'\n'
  done
  (umask 077; printf '[Interface]\nPrivateKey = %s\nFwMark = %s\n%s' "${PRIV_KEY}" "${FWMARK}" "${wg_body}" >"${runtime}.tmp" && mv --force -- "${runtime}.tmp" "${runtime}") || { rm --force -- "${runtime}.tmp"; return 1; }
  ip link add dev wg0 type wireguard || { log "Cannot create wg0 interface"; rm --force -- "${runtime}" "${runtime}.tmp"; return 1; }
  wg setconf wg0 "${runtime}" || rc=$?
  rm --force -- "${runtime}" "${runtime}.tmp"
  (( rc == 0 )) || { log "Cannot apply WireGuard config"; ip link del wg0 2>/dev/null || :; return 1; }
  for addr in "${ADDRESSES[@]}"; do
    ip address replace "${addr}" dev wg0 noprefixroute || { log "Cannot assign address ${addr}"; ip link del wg0 2>/dev/null || :; return 1; }
  done
  base_mtu=$((DEV_MTU < UPLINK_MTU ? DEV_MTU : UPLINK_MTU))
  (( base_mtu <= 1500 )) || base_mtu=1500
  max_mtu=$((base_mtu - 80))
  (( max_mtu >= 576 )) || max_mtu=576
  if [[ -z "${MTU}" ]]; then mtu="${max_mtu}"
  elif (( MTU > max_mtu )); then log "Clamping WireGuard MTU from ${MTU} to ${max_mtu}"; mtu="${max_mtu}"
  else mtu="${MTU}"; fi
  if ! ip link set dev wg0 mtu "${mtu}" || ! ip link set dev wg0 up || ! ip route replace default dev wg0 metric 100 table "${TABLE}"; then
    log "Cannot bring wg0 up"; ip link del wg0 2>/dev/null || :; return 1
  fi
}

vpn_tick()    { :; }
vpn_check()   { [[ -n "$(ip link show dev wg0 up 2>/dev/null)" ]] && probe_net; }
vpn_alive()   { return 0; }
vpn_recover() { if connect_wg; then pause 5; else pause 30; fi; }
vpn_up_msg() {
  local ip
  ip="$(curl -4 -fsS -m 5 https://api.ipify.org 2>/dev/null || curl -4 -fsS -m 5 https://ifconfig.me 2>/dev/null || :)"
  is_ipv4 "${ip}" || ip=""
  printf 'Endpoint: %s%s' "${PEER_EPS[*]}" "${ip:+ IP: ${ip}}"
}

main_wg() {
  load_wg || exit 1
  if ! RESOLVE_UID="$(id -u vpnresolve)" || ! RESOLVE_GID="$(id -g vpnresolve)"; then
    log "Cannot find vpnresolve user"; exit 1
  fi
  rm --force -- "${STATUS}"
  if ! guard; then log "The guard against leaks does not work"; exit 1; fi
  configure_dns || { log "Cannot configure DNS"; exit 1; }
  status starting || { log "Cannot write VPN status"; exit 1; }
  trap 'vpn_cleanup 0' TERM INT
  connect_wg || log "Cannot connect, keep trying"
  run_monitor
}

if [[ -z "${BASH_SOURCE[0]-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then main_wg "$@"; fi
EOL
  fi
  chmod -- 755 "${dst}"
}

build_gateway_image() {
  local mode="${1}" image="${2}" build setup_run start_period=60
  if [[ "${mode}" == "nordvpn" ]]; then
    start_period=180
    setup_run='apt-get update && \
    apt-get install -y --no-install-recommends ca-certificates curl iproute2 iputils-ping nftables && \
    curl -fsSL --connect-timeout 15 --max-time 60 https://repo.nordvpn.com/gpg/nordvpn_public.asc -o /usr/share/keyrings/nordvpn.asc && \
    echo "deb [signed-by=/usr/share/keyrings/nordvpn.asc] https://repo.nordvpn.com/deb/nordvpn/debian stable main" \
      >/etc/apt/sources.list.d/nordvpn.list && \
    apt-get update && \
    apt-get install -y --no-install-recommends nordvpn && \
    apt-get clean && rm -rf /var/lib/apt/lists/*'
  else
    setup_run='apt-get update && \
    apt-get install -y --no-install-recommends bind9-host ca-certificates curl iproute2 iputils-ping nftables wireguard-tools && \
    useradd --system --no-create-home --shell /usr/sbin/nologin vpnresolve && \
    apt-get clean && rm -rf /var/lib/apt/lists/*'
  fi
  build="$(mktemp --directory "${ROOT}/.build.XXXXXX")"
  CLEANUP_PATHS+=("${build}")
  write_gateway_start_script "${mode}" "${build}/start.sh"
  cat >"${build}/Dockerfile" <<EOL
FROM ubuntu:24.04
ARG DEBIAN_FRONTEND=noninteractive
RUN ${setup_run}
COPY start.sh /start.sh
HEALTHCHECK --interval=30s --timeout=10s --start-period=${start_period}s \\
  CMD read -r state time </run/vpn.status && test "\$state" = healthy && test \$((\$(date +%s) - time)) -lt 90
ENTRYPOINT ["/start.sh"]
EOL
  PREV_GW_IMAGE="$("${DOCKER}" images --quiet "${image}")"
  "${DOCKER}" build --pull --no-cache --tag "${image}" "${build}"
  rm --recursive --force -- "${build}"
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
  MODPROBE="$(command -v modprobe 2>/dev/null || echo /sbin/modprobe)"
  "${DOCKER}" info >/dev/null 2>&1 || error "Docker is not running, start it first and re-run"
  "${DOCKER}" pull "${YQ_IMAGE}"
  mkdir --parents -- "${ROOT}"/{bin,settings,data}
  chmod -- 700 "${ROOT}" "${ROOT}/bin" "${ROOT}/settings" "${ROOT}/data"
  local f
  for f in "${ROOT}/settings/public" "${ROOT}/settings/vpn" "${ROOT}/settings/${SS_ID}" "${ROOT}/settings/${WS_ID}" "${NV_CONF}" "${CV_CONF}" "${CV_DATA}" "${LEGACY_NV_CONF}"; do
    [[ ! -f "${f}" || -L "${f}" ]] || chmod -- 600 "${f}"
  done

  ############################
  ###   General settings   ###
  ############################

  clear_screen
  local recent
  if [[ -s "${ROOT}/settings/public" ]]; then
    recent="$(head --lines=1 "${ROOT}/settings/public")"
    recent="${recent%$'\r'}"
    if { is_ipv4_usable "${recent}" || is_hostname "${recent}"; } &&
      confirm "Should ${recent%.} be used to access this server (was specified before)?"; then
      PUBLIC="${recent%.}"
    fi
  fi
  if [[ -z "${PUBLIC}" ]] && confirm "Should ${IP} be used to access this server (was found for ${DEV})?"; then
    PUBLIC="${IP}"
  fi
  while [[ -z "${PUBLIC}" ]]; do
    prompt "Specify another domain or IPv4 address to access this server"
    if is_ipv4_usable "${REPLY}" || is_hostname "${REPLY}"; then PUBLIC="${REPLY%.}"
    else warn "${REPLY} is not a valid domain or IPv4 address"; fi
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

  ####################################
  ###   Configuring outbound VPN   ###
  ####################################

  clear_screen
  local recent_vpn="" vpn="" recent_label="" nv_live=0 gw_mounts=""
  if [[ -f "${ROOT}/settings/vpn" && ! -L "${ROOT}/settings/vpn" && -r "${ROOT}/settings/vpn" ]]; then
    recent_vpn="$(head --lines=1 "${ROOT}/settings/vpn")"
    recent_vpn="${recent_vpn%$'\r'}"
    if [[ "${recent_vpn}" != "nordvpn" && "${recent_vpn}" != "custom" ]]; then recent_vpn=""; fi
  fi
  if [[ -z "${recent_vpn}" ]]; then
    if [[ -f "${NV_CONF}" && ! -L "${NV_CONF}" && -r "${NV_CONF}" ]] ||
      [[ -f "${LEGACY_NV_CONF}" && ! -L "${LEGACY_NV_CONF}" && -r "${LEGACY_NV_CONF}" ]]; then
      recent_vpn="nordvpn"
    elif [[ -f "${CV_CONF}" && ! -L "${CV_CONF}" && -r "${CV_CONF}" ]]; then
      recent_vpn="custom"
    fi
  fi
  gw_mounts="$("${DOCKER}" inspect --format '{{range .Mounts}}{{println .Destination}}{{end}}' "${GW_ID}" 2>/dev/null || :)"
  if [[ "${recent_vpn}" == "nordvpn" ]] || grep --quiet '^/var/lib/nordvpn$' <<<"${gw_mounts}"; then nv_live=1; fi
  if [[ -n "${recent_vpn}" ]]; then
    recent_label="NordVPN"
    [[ "${recent_vpn}" != "custom" ]] || recent_label="Custom VPN (WireGuard)"
    if confirm "Should ${recent_label} be used as the VPN (was specified before)?"; then vpn="${recent_vpn}"; fi
  fi
  if [[ -z "${vpn}" ]]; then
    choose "Choose a VPN" "nordvpn" "NordVPN" "custom" "Custom VPN (WireGuard)"
    vpn="${REPLY}"
  fi

  probe_wireguard

  local current="" gw_image="" gw_args="" token="" tmp_token group="" cv_source="" remove_cv_source=0

  if [[ "${vpn}" == "nordvpn" ]]; then
    if [[ -f "${NV_CONF}" && ! -L "${NV_CONF}" ]]; then load_kv "${NV_CONF}" token
    elif [[ -f "${LEGACY_NV_CONF}" && ! -L "${LEGACY_NV_CONF}" ]]; then load_kv "${LEGACY_NV_CONF}" token
    fi
    build_gateway_image nordvpn "${NV_IMAGE}"
    [[ -n "${PREV_GW_IMAGE}" ]] || CLEANUP_IMAGE="${NV_IMAGE}"

    # Stop existing NordVPN container for exclusive volume access; keep Custom VPN running until auth succeeds
    if (( nv_live )); then stop_services; fi

    clear_screen
    local login_tried=0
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
      (( nv_live )) || NV_VOL_CLEANUP=1
      login_tried=1
      if ! nordvpn --token-file "${tmp_token}" login-file; then token=""; login_tried=0; fi
      rm --force -- "${tmp_token}"
    done
    if (( nv_live )); then
      local nv_sync="${NV_CONF}"
      [[ -f "${NV_CONF}" || ! -f "${LEGACY_NV_CONF}" ]] || nv_sync="${LEGACY_NV_CONF}"
      write_atomic "${nv_sync}" 600 <<<"token=$(kv_quote "${token}")"
    fi

    clear_screen
    if confirm "Would you like to force NordVPN to choose a specific country?"; then
      note "Available countries:"; nordvpn countries || :
      note "Available groups:"; nordvpn groups || :
      while prompt "Specify a country or group"; do
        if is_nordvpn_group "${REPLY}"; then group="${REPLY}"; break; fi
        warn "${REPLY} is not a valid country or group"
      done
    fi

    NV_VOL_CLEANUP=0 CLEANUP_IMAGE=""
    stop_services
    write_atomic "${NV_CONF}" 600 <<<"token=$(kv_quote "${token}")"
    rm --force -- "${LEGACY_NV_CONF}" "${CV_CONF}" "${CV_DATA}"
    "${DOCKER}" image rm "${CV_IMAGE}" >/dev/null 2>&1 || :
    gw_image="${NV_IMAGE}"
    gw_args="  --tmpfs /var/log/nordvpn:rw,noexec,nosuid,nodev,size=32m \\"$'\n'
    gw_args+="  --cap-add CHOWN --env \"GROUP=${group}\" \\"$'\n'
    gw_args+="  --volume ${GW_ID}:/var/lib/nordvpn \\"$'\n'
    gw_args+="  --mount type=bind,source=${NV_CONF},destination=/settings,readonly \\"
    GUIDE+="$(info "NordVPN has been configured:")"$'\n'"$(info "- prior country or group:" "${group:-none}")"$'\n\n'
  else
    clear_screen
    if [[ -f "${CV_CONF}" && ! -L "${CV_CONF}" && -r "${CV_CONF}" ]] &&
      confirm "Should the existing custom VPN config be used (was configured before)?" &&
      compile_wireguard "${CV_CONF}"; then
      cv_source="${CV_CONF}"
    fi
    local -a confs=() conf_args=()
    local conf_file candidate="" warned_empty=0 tilde='~'
    for conf_file in "${PWD}"/*.conf; do
      if [[ -f "${conf_file}" && ! -L "${conf_file}" && -r "${conf_file}" && ! "${conf_file}" -ef "${CV_CONF}" ]]; then
        confs+=("${conf_file}")
      fi
    done
    (( ${#confs[@]} == 0 )) || warned_empty=1
    while [[ -z "${cv_source}" ]]; do
      candidate=""
      if (( ${#confs[@]} == 1 )); then
        if confirm "Should $(basename -- "${confs[0]}") from ${PWD} be used as the custom VPN config?"; then candidate="${confs[0]}"; fi
        confs=()
      elif (( ${#confs[@]} > 1 )); then
        conf_args=()
        for conf_file in "${confs[@]}"; do conf_args+=("${conf_file}" "$(basename -- "${conf_file}")"); done
        conf_args+=("" "Specify another path")
        choose "Choose a custom VPN config file from ${PWD}" "${conf_args[@]}"
        candidate="${REPLY}"
      elif (( ! warned_empty )); then
        note "No custom VPN config files (*.conf) were found in ${PWD}."
        warned_empty=1
      fi
      if [[ -z "${candidate}" ]]; then
        prompt --path "Specify a path to the custom VPN config file"
        candidate="${REPLY}"
      fi
      if [[ "${candidate}" == "${tilde}/"* && -n "${HOME-}" ]]; then candidate="${HOME}/${candidate#"${tilde}/"}"; fi
      if [[ ! -e "${candidate}" && ! -L "${candidate}" && "${candidate}" == *\\* ]]; then
        local unescaped=""
        # shellcheck disable=SC2162
        IFS= read unescaped <<<"${candidate}" || :
        if [[ -n "${unescaped}" && ( -e "${unescaped}" || -L "${unescaped}" ) ]]; then candidate="${unescaped}"; fi
      fi
      if [[ -L "${candidate}" ]]; then warn "Symlinks are not allowed for custom VPN config: ${candidate}"; continue
      elif [[ ! -f "${candidate}" || ! -r "${candidate}" ]]; then warn "File not found or not readable: ${candidate}"; continue
      fi
      if compile_wireguard "${candidate}"; then cv_source="${candidate}"; fi
    done
    if [[ ! "${cv_source}" -ef "${CV_CONF}" ]] && confirm "Remove the original config file ${cv_source}?"; then
      remove_cv_source=1
    fi

    build_gateway_image custom "${CV_IMAGE}"
    stop_services
    if "${DOCKER}" image inspect "${NV_IMAGE}" >/dev/null 2>&1; then
      if "${DOCKER}" volume inspect "${GW_ID}" >/dev/null 2>&1; then nordvpn logout --persist-token >/dev/null 2>&1 || :; fi
      "${DOCKER}" image rm "${NV_IMAGE}" >/dev/null 2>&1 || :
    fi
    "${DOCKER}" volume rm --force "${GW_ID}" >/dev/null 2>&1 || :
    rm --force -- "${NV_CONF}" "${LEGACY_NV_CONF}"
    if [[ ! "${cv_source}" -ef "${CV_CONF}" ]]; then
      write_atomic "${CV_CONF}" 600 <<<"${CV_CLEAN}"
      if (( remove_cv_source )); then rm --force -- "${cv_source}" || warn "Could not remove ${cv_source}"; fi
    else
      chmod -- 600 "${CV_CONF}"
    fi
    write_atomic "${CV_DATA}" 600 <<<"${CV_COMPILED}"
    gw_image="${CV_IMAGE}"
    gw_args="  --cap-add SETUID \\"$'\n'
    gw_args+="  --sysctl net.ipv4.conf.all.rp_filter=2 --sysctl net.ipv4.conf.default.rp_filter=2 \\"$'\n'
    gw_args+="  --mount type=bind,source=${CV_DATA},destination=/config,readonly \\"
    GUIDE+="$(info "Custom VPN has been configured:")"$'\n'"$(info "- protocol:" "WireGuard")"$'\n'
    [[ -z "${CV_ENDPOINT}" ]] || GUIDE+="$(info "- endpoint:" "${CV_ENDPOINT}")"$'\n'
    GUIDE+=$'\n'
  fi

  # Prune replaced gateway image and commit staged settings and channel configs
  current="$("${DOCKER}" images --quiet "${gw_image}")"
  if [[ -n "${PREV_GW_IMAGE}" && "${PREV_GW_IMAGE}" != "${current}" ]]; then
    "${DOCKER}" image rm --force "${PREV_GW_IMAGE}" >/dev/null 2>&1 || :
  fi
  write_atomic "${ROOT}/settings/vpn" 600 <<<"${vpn}"
  if [[ "${PUBLIC}" == "${IP}" ]]; then rm --force -- "${ROOT}/settings/public"
  else write_atomic "${ROOT}/settings/public" 600 <<<"${PUBLIC}"; fi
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
  "\${DOCKER}" rm --force --volumes ${GW_ID} ${SS_ID} ${WS_ID} >/dev/null 2>&1
  if "\${DOCKER}" image inspect ${NV_IMAGE} >/dev/null 2>&1 && "\${DOCKER}" volume inspect ${GW_ID} >/dev/null 2>&1; then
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
      --volume ${GW_ID}:/var/lib/nordvpn ${NV_IMAGE} logout >/dev/null 2>&1 ||
      echo "Warning: could not revoke NordVPN token, revoke it manually at https://my.nordaccount.com/dashboard/nordvpn/access-tokens/" >&2
  elif [ -f "${NV_CONF}" ] || [ -f "${LEGACY_NV_CONF}" ] || "\${DOCKER}" image inspect ${NV_IMAGE} >/dev/null 2>&1 || "\${DOCKER}" volume inspect ${GW_ID} >/dev/null 2>&1; then
    echo "Warning: could not revoke NordVPN token, revoke it manually at https://my.nordaccount.com/dashboard/nordvpn/access-tokens/" >&2
  fi
  "\${DOCKER}" volume rm --force ${GW_ID} ${WS_ID} >/dev/null 2>&1
  "\${DOCKER}" image rm ${NV_IMAGE} ${CV_IMAGE} ${SS_IMAGE} ${WS_IMAGE} ${YQ_IMAGE} ubuntu:24.04 >/dev/null 2>&1
else
  echo "Warning: Docker is not installed; skipped container cleanup (revoke any NordVPN token manually if used)" >&2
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
Description=VPN Gateway
Requires=docker.service
Wants=${unit_wants}
After=docker.service network-online.target
StartLimitIntervalSec=0${unit_upholds}

[Service]
ExecStartPre=-${MODPROBE} -- wireguard
ExecStartPre=-${DOCKER} rm --force --volumes ${GW_ID}
ExecStart=/bin/sh -c 'ipv6=""; [ -d /proc/sys/net/ipv6 ] && ipv6="--sysctl net.ipv6.conf.all.disable_ipv6=1 --sysctl net.ipv6.conf.default.disable_ipv6=1"; \\
  mtu=${HOST_MTU}; [ -r "/sys/class/net/${DEV}/mtu" ] && mtu=\$\$(cat "/sys/class/net/${DEV}/mtu"); \\
  exec ${DOCKER} run --rm --pull=never --name ${GW_ID} --init \\
  --tmpfs /run:rw,noexec,nosuid,nodev,mode=0755,size=16m \\
  --env TINI_KILL_PROCESS_GROUP=1 --security-opt no-new-privileges:true \\
  --cap-drop ALL --cap-add NET_ADMIN --cap-add NET_RAW --cap-add SETGID \\
  --sysctl net.ipv4.conf.all.src_valid_mark=1 \\
  \$\$ipv6 --dns 1.1.1.1 --dns 8.8.8.8 \\
  --log-opt max-size=10m --log-opt max-file=3 \\
  --env "HOST_MTU=\$\$mtu" \\
  --env "ALLOW_TCP=${ALLOW_TCP[*]-}" --env "ALLOW_UDP=${ALLOW_UDP[*]-}" \\
${gw_args}
  ${publish:+${publish# } }${gw_image}'
ExecStartPost=/bin/sh -c 'for i in \$\$(seq 1 30); do kill -0 "\$\$MAINPID" 2>/dev/null || exit 1; timeout 5s ${DOCKER} exec ${GW_ID} test -e /run/vpn.status 2>/dev/null && exit 0; sleep 1; done; exit 1'
ExecStop=-${DOCKER} stop --time 15 ${GW_ID}
ExecStopPost=-${DOCKER} rm --force --volumes ${GW_ID}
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
  GUIDE="$(info "VPN Gateway")"$'\n\n'"${GUIDE}"
  guide_plain="$(printf '%s\n' "${GUIDE}" | LC_ALL=C sed 's/\x1B\[[0-?]*[ -/]*[@-~]//g; s/\x1B(B//g; s/\x0F//g')"
  write_atomic "${ROOT}/guide.txt" 600 <<<"${guide_plain}"
  clear_screen
  printf '%s\n' "${GUIDE}"

  # Wait for the tunnel
  note ""
  note "Wait for the tunnel..."
  for _ in $(seq 1 36); do
    [[ "$("${DOCKER}" inspect --format '{{.State.Health.Status}}' "${GW_ID}" 2>/dev/null || :)" == "healthy" ]] && break
    sleep 5
  done
  "${DOCKER}" logs --tail 3 "${GW_ID}" 2>/dev/null || :
  [[ "$("${DOCKER}" inspect --format '{{.State.Health.Status}}' "${GW_ID}" 2>/dev/null || :)" == "healthy" ]] ||
    error "The tunnel is not up yet, the containers keep trying, see 'docker logs ${GW_ID}'"
}

if [[ -z "${BASH_SOURCE[0]-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then main "$@"; fi
