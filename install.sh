#!/bin/bash

set -o errexit
set -o pipefail
set -o nounset

TITLE="vpn-gateway"
ROOT="/opt/${TITLE}"
SYSTEMD="/etc/systemd/system"
TASK_TO_REINSTALL="${ROOT}/bin/reinstall.sh"
TASK_TO_UNINSTALL="${ROOT}/bin/uninstall.sh"
declare GUIDE
declare PUBLIC
DISABLED_CHANNELS=()
PUBLISH=()
ALLOW_TCP=()
ALLOW_UDP=()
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

function style() {
  local msg && msg="$(tput setaf "${1}")${2}"
  test -z "${3-}" || msg+=" $(tput bold)${3}"
  echo -e -n "${msg}$(tput sgr0)"
}

function ask() {
  style 6 "${1} "
}

function info() {
  style 2 "${1}" "${2-}"
}

function error() {
  style 1 "${1}" "${2-}"
  exit 1
}

function prompt() {
  while :; do
    ask "${1} [and press Enter]:"
    read -r REPLY || error "There is no input\n"
    test -z "${REPLY}" || return 0
  done
}

function confirm() {
  while :; do
    ask "${1} [Y/N]"
    read -r -s -n 1 || error "There is no input\n"
    [[ "${REPLY}" =~ ^[yY]$ ]] && echo "Y" && sleep 1 && return 0
    [[ "${REPLY}" =~ ^[nN]$ ]] && echo "N" && sleep 1 && return 1
    style 1 "${REPLY} is a wrong answer\n"
  done
}

function choose() {
  style 6 "${1} [and press Enter]:\n" && shift 1
  # Find choices and notes
  local i=0 && local choices=() && local notes=() && while [[ $# -gt 0 ]]; do
    choices[i]="${1}" && notes[i]="${2}" && i=$((i+1)) && shift 2
  done
  # Create a temporary associative array for mapping
  local -A mapping=() && for i in "${!notes[@]}"; do
    mapping["${notes[i]}"]="${choices[i]}"
  done
  # Ask for a choice
  local note="" && select note in "${notes[@]}"; do
    test -n "${note}" && REPLY="${mapping[$note]}" && break
    style 1 "${REPLY} is a wrong answer\n"
  done
  test -n "${note}" || error "There is no input\n"
}

#----------------
# Other functions
#----------------

function has() {
  command -v "${1}" >/dev/null 2>&1
}

function install_docker() {
  if ! has docker; then
    info "Install Docker\n"
    local script
    script=$(curl -fsSL --connect-timeout 15 --max-time 60 https://get.docker.com)
    sh -c "${script}"
  fi
}

function latest_version() {
  curl -fsSL --max-time 15 "https://hub.docker.com/v2/repositories/library/${1}/tags/?page_size=100&ordering=last_updated" 2>/dev/null | \
    yq --unwrapScalar=true '.results[] | select(.name | test("^[0-9]+\\.[0-9]+(\\.[0-9]+)?$")) | .name' 2>/dev/null | \
    sort --version-sort | tail --lines=1
}

function port_in_use() {
  local flag="t" ports
  test "${2:-tcp}" != "udp" || flag="u"
  ports=$(docker port "${NV_ID}" 2>/dev/null || :)
  ! grep --quiet --extended-regexp "/${2:-tcp} -> .*:${1}$" <<<"${ports}" &&
    test -n "$(ss -H -"${flag}ln" "sport = :${1}")"
}

function generate_port() {
  local port && while port=$((1024 + RANDOM % 31744)) &&
    { grep -qs "=${port}$" "${ROOT}"/settings/* || [[ " $* " == *" ${port} "* ]] || port_in_use "${port}" tcp || port_in_use "${port}" udp; }; do :; done
  echo "${port}"
}

function generate_rand() {
  local length=50
  openssl rand -base64 ${length} | tr -dc 'A-Za-z0-9' | head -c ${length}
}

function nordvpn() {
  docker run --rm --pull=never --init --env TINI_KILL_PROCESS_GROUP=1 \
    --cap-add NET_ADMIN \
    --sysctl net.ipv6.conf.all.disable_ipv6=1 \
    --volume "${NV_ID}:/var/lib/nordvpn" \
    "${NV_IMAGE}" "$@"
}

function remove_channel() {
  systemctl stop "${TITLE}-${1}.service" >/dev/null 2>&1 || :
  rm --force "${SYSTEMD}/${TITLE}-${1}.service"
  docker rm --force "${1}" >/dev/null 2>&1 || :
  docker volume rm --force "${1}" >/dev/null 2>&1 || :
  rm --force "${ROOT}/settings/${1}" "${ROOT}/data/${1}.json"
}

function write_channel_unit() {
  local id="${1}" label="${2}" && shift 2
  SERVICES+=("${TITLE}-${id}.service")
  cat >"${SYSTEMD}/${TITLE}-${id}.service" <<EOL
[Unit]
Description=NordVPN Gateway (${label})
BindsTo=${TITLE}.service
After=${TITLE}.service
StartLimitIntervalSec=0

[Service]
ExecStartPre=-/usr/bin/docker rm --force ${id}
ExecStart=/usr/bin/docker run --rm --pull=never --name ${id} --network container:${NV_ID} \\
  --cap-drop ALL --security-opt no-new-privileges:true \\
  --log-opt max-size=10m --log-opt max-file=3 \\
  $*
ExecStop=-/usr/bin/docker stop -t 5 ${id}
ExecStopPost=-/usr/bin/docker rm --force ${id}
SuccessExitStatus=143
Restart=always
RestartSec=5
RestartSteps=4
RestartMaxDelaySec=60s
EOL
}

################################
###   Setting up this tool   ###
################################

#--------------------
# Checks and analysis
#--------------------

# Check permissions and a terminal
export TERM="${TERM:-xterm}" && tput setaf 1 >/dev/null 2>&1 || export TERM=xterm
test $EUID -eq 0 || error "This tool should be executed by root only\n"
# Get details of a main interface
route=$(ip -oneline route get '1.1.1.1')
DEV=$(awk '{for (i=1; i<=NF; i++) if ($i=="dev") {print $(i+1); break}}' <<<"${route}")
IP=$(awk '{for (i=1; i<=NF; i++) if ($i=="src") {print $(i+1); break}}' <<<"${route}")
# Extend the guide
GUIDE+="$(info "Interface ${DEV} was detected as default with IP:" "${IP}")\n\n"

#------------------------
# Installing dependencies
#------------------------

install_docker
docker pull "${YQ_IMAGE}"

function yq() {
  docker run --rm --interactive --network none "${YQ_IMAGE}" "$@"
}

#----------------------
# Preparing file system
#----------------------

mkdir --parents ${ROOT}/{bin,settings,data}
chmod 700 "${ROOT}"

############################
###   General settings   ###
############################

#---------------------------
# Public IP or a domain name
#---------------------------

clear -x
test -e "${ROOT}/settings/public" && recent="$(cat "${ROOT}/settings/public")" &&
  confirm "Should ${recent} be used to access this server (was specified before)" &&
  PUBLIC="${recent}" || rm --force "${ROOT}/settings/public"
test -z "${PUBLIC-}" &&
  confirm "Should ${IP} be used to access this server (was found for ${DEV})" &&
  PUBLIC="${IP}"
while test -z "${PUBLIC-}"; do
  prompt "Specify another domain or IP to access this server" &&
    PUBLIC="${REPLY}" && echo "${PUBLIC}" >"${ROOT}/settings/public" || :
done

######################################
###   Configuring input channels   ###
######################################

#----------------------------------------
# Shadowsocks (traffic masking available)
#----------------------------------------

clear -x
if confirm "Should this server be accessible via Shadowsocks?"; then
  docker pull "${SS_IMAGE}"
  # Generate missing settings and load the settings
  if test ! -e "${ROOT}/settings/${SS_ID}"; then
    settings="secret='$(generate_rand)'\n"
    if confirm "Would you like to make the connection look like an allowed protocol?"; then
      choose "Choose an allowed protocol to emulate" \
        "POST%20"                  "HTTP request (80 – http)" \
        "HTTP%2F1.1%20"            "HTTP response (80 – http)" \
        "%05%C3%9C_%C3%A0%01%20"   "DNS-over-TCP request (53 – dns)" \
        "SSH-2.0%0D%0A"            "SSH (22 – ssh, 830 – netconf-ssh, 4334 – netconf-ch-ssh, 5162 – snmpssh-trap)" \
        "%16%03%01%00%C2%A8%01%01" "TLS ClientHello (443 – https, 465 – smtps, 563 – nntps, 636 – ldaps, 989 – ftps-data, 990 – ftps, 993 – imaps, 995 – pop3s, 5223 – Apple APN, 5228 – Play Store, 5349 – turns)" \
        "%16%03%03%40%00%02"       "TLS ServerHello (443 – https, 465 – smtps, 563 – nntps, 636 – ldaps, 989 – ftps-data, 990 – ftps, 993 – imaps, 995 – pop3s, 5223 – Apple APN, 5228 – Play Store, 5349 – turns)" \
        "%17%03%03%3F"             "TLS Application Data (443 – https, 465 – smtps, 563 – nntps, 636 – ldaps, 989 – ftps-data, 990 – ftps, 993 – imaps, 995 – pop3s, 5223 – Apple APN, 5228 – Play Store, 5349 – turns)"
      settings+="prefix='${REPLY}'\n"
      while prompt "Specify a port"; do
        if ! { [[ "${REPLY}" =~ ^[1-9][0-9]{0,4}$ ]] && test "${REPLY}" -ge 1 -a "${REPLY}" -le 65535; }; then
          style 1 "${REPLY} is a wrong port\n"
        elif port_in_use "${REPLY}" tcp || port_in_use "${REPLY}" udp; then
          style 1 "${REPLY} is already in use\n"
        else
          break
        fi
      done
      settings+="port=${REPLY}\n"
    else
      settings+="port=$(generate_port)\n"
    fi
    settings+="server_port=$(generate_port)"
    echo -e "${settings}" >"${ROOT}/settings/${SS_ID}"
  fi
  source "${ROOT}/settings/${SS_ID}"
  # Create a config
  config="server: 0.0.0.0\n"
  config+="server_port: ${server_port}\n"
  config+="password: ${secret}\n"
  config+="method: ${CIPHER}\n"
  config+="mode: tcp_and_udp"
  echo -e "${config}" | yq --output-format json >"${ROOT}/data/${SS_ID}.json"
  chmod 644 "${ROOT}/data/${SS_ID}.json"
  # Add ports to publish and allow
  PUBLISH+=("${port}:${server_port}/tcp" "${port}:${server_port}/udp")
  ALLOW_TCP+=("${server_port}")
  ALLOW_UDP+=("${server_port}")
  # Extend the guide
  userinfo="${CIPHER}:${secret}"
  userinfo="$(echo -n "${userinfo}" | base64 --wrap=0 | tr -d '=')"
  url="ss://${userinfo}@${PUBLIC}:${port}"
  test -n "${prefix+x}" && url+="/?prefix=${prefix}"
  url+="#${TITLE}"
  GUIDE+="$(info "In order to access via Shadowsocks, do the following:")\n"
  GUIDE+="$(info "1) Ensure that the port is open:" "${port} (TCP and UDP)")\n"
  GUIDE+="$(info "2) Configure Outline Client with the following URL:" "${url}")\n\n"
else DISABLED_CHANNELS+=("${SS_ID}"); fi

#----------------------------
# Shadowsocks-over-WebSockets
#----------------------------

clear -x
ws_skip=""
if [[ "${PUBLIC}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || [[ "${PUBLIC}" == *:* ]]; then
  ws_skip="a domain name is required"
elif test "${port-}" = 443 || port_in_use 443 tcp; then
  ws_skip="port 443/TCP is already in use"
fi
if test -n "${ws_skip}"; then
  info "Shadowsocks-over-WebSockets is unavailable (${ws_skip})\n"
  sleep 2
  DISABLED_CHANNELS+=("${WS_ID}")
elif confirm "Should this server be accessible via Shadowsocks-over-WebSockets?"; then
  docker pull "${WS_IMAGE}"
  # Generate missing settings and load the settings
  if test ! -e "${ROOT}/settings/${WS_ID}"; then
    settings="key_path='$(generate_rand)'\n"
    settings+="tcp_path='$(generate_rand)'\n"
    settings+="udp_path='$(generate_rand)'\n"
    settings+="secret='$(generate_rand)'\n"
    settings+="https_port=$(generate_port)"
    echo -e "${settings}" >"${ROOT}/settings/${WS_ID}"
  fi
  source "${ROOT}/settings/${WS_ID}"
  # Create a key for Outline Client
  key="transport:\n"
  key+="  \$type: tcpudp\n"
  key+="  tcp:\n"
  key+="    \$type: shadowsocks\n"
  key+="    endpoint:\n"
  key+="      \$type: websocket\n"
  key+="      url: wss://${PUBLIC}/${tcp_path}\n"
  key+="    cipher: ${CIPHER}\n"
  key+="    secret: ${secret}\n"
  key+="  udp:\n"
  key+="    \$type: shadowsocks\n"
  key+="    endpoint:\n"
  key+="      \$type: websocket\n"
  key+="      url: wss://${PUBLIC}/${udp_path}\n"
  key+="    cipher: ${CIPHER}\n"
  key+="    secret: ${secret}"
  # Create a config for Caddy with outline
  config="admin:\n"
  config+="  disabled: true\n"
  config+="apps:\n"
  config+="  outline:\n"
  config+="    shadowsocks:\n"
  config+="      replay_history: 10000\n"
  config+="    connection_handlers:\n"
  config+="    - name: ss\n"
  config+="      handle:\n"
  config+="        handler: shadowsocks\n"
  config+="        keys:\n"
  config+="        - id: key\n"
  config+="          cipher: ${CIPHER}\n"
  config+="          secret: ${secret}\n"
  config+="  tls:\n"
  config+="    automation:\n"
  config+="      policies:\n"
  config+="      - issuers:\n"
  config+="        - module: acme\n"
  config+="          challenges:\n"
  config+="            http:\n"
  config+="              disabled: true\n"
  config+="            tls-alpn:\n"
  config+="              alternate_port: ${https_port}\n"
  config+="  http:\n"
  config+="    https_port: ${https_port}\n"
  config+="    grace_period: 3s\n"
  config+="    servers:\n"
  config+="      server:\n"
  config+="        listen: [':${https_port}']\n"
  config+="        protocols: ['h1', 'h2']\n"
  config+="        automatic_https:\n"
  config+="          disable_redirects: true\n"
  config+="        routes:\n"
  config+="        - match:\n"
  config+="          - host: ['${PUBLIC}']\n"
  config+="            path: ['/${tcp_path}']\n"
  config+="          handle:\n"
  config+="          - handler: websocket2layer4\n"
  config+="            connection_handler: ss\n"
  config+="            type: stream\n"
  config+="        - match:\n"
  config+="          - host: ['${PUBLIC}']\n"
  config+="            path: ['/${udp_path}']\n"
  config+="          handle:\n"
  config+="          - handler: websocket2layer4\n"
  config+="            connection_handler: ss\n"
  config+="            type: packet\n"
  # Add the key to the config
  config+="        - match:\n"
  config+="          - host: ['${PUBLIC}']\n"
  config+="            path: ['/${key_path}']\n"
  config+="          handle:\n"
  config+="          - handler: static_response\n"
  config+="            body: |\n"
  spaces=$(echo -e "${config}" | tail -n 2 | grep -o '^ *')
  config+="$(echo -e "${key}" | sed "s/^/${spaces}  /")\n"
  # Offer optional behavior of Caddy
  declare handle
  # – offer emulation of another web server
  if confirm "Would you like to handle bad paths at ${PUBLIC} with emulation of another web server?"; then
    # Actual trends are published here — https://w3techs.com/technologies/history_overview/web_server
    choose "Choose another web server to emulate" \
      "nginx" "Nginx" \
      "httpd" "Apache" \
      "node"  "Node.js" \
      "ls"    "LiteSpeed"
    case ${REPLY} in
      nginx)
        ver=$(latest_version "nginx" || :)
        server="nginx${ver:+/${ver}}"
        ;;
      httpd)
        platforms=("FreeBSD" "Unix" "Linux" "Debian" "Ubuntu" "CentOS" "Fedora" "Red Hat")
        platform=${platforms[$((RANDOM % ${#platforms[@]}))]}
        ver=$(latest_version "httpd" || :)
        server="Apache${ver:+/${ver}} (${platform})"
        ;;
      node)
        ver=$(latest_version "node" || :)
        server="Node.js${ver:+/${ver}}"
        ;;
      ls)
        server="LiteSpeed"
        ;;
    esac
    handle+="          - handler: headers\n"
    handle+="            response:\n"
    handle+="              set:\n"
    handle+="                Server: ['${server}']\n"
  fi
  # – offer a custom HTTP status code
  if confirm "Would you like to handle bad paths at ${PUBLIC} with a custom HTTP status code?"; then
    choose "Choose a custom HTTP status code" \
      301 "301 – Permanent Redirect" \
      302 "302 – Temporary Redirect" \
      401 "401 – Unauthorized" \
      403 "403 – Forbidden" \
      404 "404 – Not Found" \
      500 "500 – Server Error"
    handle+="          - handler: static_response\n"
    handle+="            status_code: ${REPLY}\n"
    if [ "${REPLY}" = 301 ] || [ "${REPLY}" = 302 ]; then
      prompt "Specify a URL to redirect to (e.g. https://example.com)"
      handle+="            headers:\n"
      handle+="              Location: ['${REPLY}']\n"
    fi
  fi
  # – add optional handlers to the config
  if test -n "${handle-}"; then
    config+="        - handle:\n"
    config+="${handle}"
  fi
  echo -e "${config}" | yq --output-format json >"${ROOT}/data/${WS_ID}.json"
  # Add ports to publish and allow
  PUBLISH+=("443:${https_port}/tcp")
  ALLOW_TCP+=("${https_port}")
  # Extend the guide
  url="ssconf://${PUBLIC}/${key_path}#${TITLE}"
  GUIDE+="$(info "In order to access via Shadowsocks-over-WebSockets, do the following:")\n"
  GUIDE+="$(info "1) Ensure that the port is open:" "443 (TCP)")\n"
  GUIDE+="$(info "2) Configure Outline Client with the following URL:" "${url}")\n\n"
else DISABLED_CHANNELS+=("${WS_ID}"); fi
test ${#PUBLISH[@]} -gt 0 || error "At least one channel must be enabled\n"

#######################################
###   Configuring output channels   ###
#######################################

#--------
# NordVPN
#--------

# Build an image with NordVPN and the embedded start script
build=$(mktemp -d)
trap 'rm --recursive --force "${build-}"' EXIT
cat >"${build}/start.sh" <<'EOL'
#!/bin/bash
set -o nounset
STATUS="/run/vpn.status"
SETTINGS="/settings"

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') ${1}"; }
pause() { sleep "${1}" & wait $!; }
status() { echo "${1} $(date +%s)" >"${STATUS}.tmp" && mv "${STATUS}.tmp" "${STATUS}"; }
nordvpn() { timeout --foreground --signal=INT --kill-after=5s "${TIMEOUT:-60}s" /usr/bin/nordvpn "$@" </dev/null; }
apply() {
  local out
  out=$(nordvpn "$@" 2>&1) || echo "${out}" | grep --quiet --ignore-case "already" ||
    { log "Cannot apply '$*': ${out}"; return 1; }
}
verify() { grep --quiet --ignore-case -- "${1}" <<<"${settings}" || { log "Cannot verify '${1}'"; exit 1; }; }

daemon_start() {
  rm --recursive --force /run/nordvpn && install --directory --mode 750 --group nordvpn /run/nordvpn
  timeout --foreground --kill-after=5s 30s /etc/init.d/nordvpn start >/dev/null 2>&1 || :
  local i && for i in $(seq 1 60); do
    pause 1 && TIMEOUT=5 nordvpn version >/dev/null 2>&1 || continue
    # Answer the consent question, otherwise login waits for it
    nordvpn set analytics off >/dev/null 2>&1 || :
    return 0
  done
  return 1
}

guard() {
  # Route allowlisted UDP replies via main so they keep eth0's source IP and match conntrack reply
  local port
  for port in ${ALLOW_UDP:-}; do
    ip rule del iif lo ipproto 17 sport "${port}" lookup main priority 32000 2>/dev/null || :
    ip rule add iif lo ipproto 17 sport "${port}" lookup main priority 32000 || return 1
  done
  # Let out of the tunnel only the traffic marked by NordVPN and no new connections on the allowed ports
  timeout --foreground --kill-after=5s 30s nft -f - <<EOF
add table inet gateway
add chain inet gateway postrouting { type filter hook postrouting priority 0; policy accept; }
add rule inet gateway postrouting oifname != { lo, nordlynx } meta mark != 0xe1f1 drop
$(for port in ${ALLOW_TCP:-}; do
  echo "add rule inet gateway postrouting oifname != { lo, nordlynx } ct direction original tcp dport ${port} drop"
  echo "add rule inet gateway postrouting oifname != { lo, nordlynx } ct direction original tcp sport ${port} drop"
done)
$(for port in ${ALLOW_UDP:-}; do
  echo "add rule inet gateway postrouting oifname != { lo, nordlynx } ct direction original udp dport ${port} drop"
  echo "add rule inet gateway postrouting oifname != { lo, nordlynx } ct direction original udp sport ${port} drop"
done)
EOF
}

configure() {
  local port settings
  apply set fwmark 0xe1f1 || exit 1
  apply set notify off || exit 1
  apply set protocol nordlynx || exit 1
  apply set firewall on || exit 1
  apply set killswitch on || exit 1
  apply set dns 1.1.1.1 8.8.8.8 || exit 1
  nordvpn allowlist remove all >/dev/null 2>&1 || :
  settings=$(nordvpn settings 2>&1) || { log "Cannot read settings: ${settings}"; exit 1; }
  ! grep --quiet --ignore-case "^allowlisted" <<<"${settings}" || { log "Cannot clear allowlist"; exit 1; }
  for port in ${ALLOW_TCP:-}; do apply allowlist add port "${port}" protocol TCP || exit 1; done
  for port in ${ALLOW_UDP:-}; do apply allowlist add port "${port}" protocol UDP || exit 1; done
  # Verify the settings which the guard and the channels rely on
  settings=$(nordvpn settings 2>&1) || { log "Cannot read settings: ${settings}"; exit 1; }
  verify "0xe1f1" && verify "nordlynx" && verify "firewall:.*enabled" && verify "kill switch:.*enabled"
  for port in ${ALLOW_TCP:-}; do verify " ${port} .*tcp"; done
  for port in ${ALLOW_UDP:-}; do verify " ${port} .*udp"; done
}

login() {
  if ! nordvpn account >/dev/null 2>&1; then
    log "Log in again"
    local token answer && source "${SETTINGS}" 2>/dev/null
    nordvpn logout >/dev/null 2>&1 || :
    answer=$(nordvpn login --token "${token:-}" 2>&1) ||
      { log "Cannot log in: ${answer}"; pause 60; return 1; }
  fi
  apply set autoconnect off || return 1
}

connect() {
  status connecting
  login || return 1
  if test -n "${GROUP:-}"; then
    TIMEOUT=120 nordvpn connect "${GROUP}" && return 0
    log "Cannot connect to ${GROUP}, try any server"
  fi
  TIMEOUT=120 nordvpn connect
}

check() {
  TIMEOUT=15 nordvpn status 2>/dev/null | tr '\r' '\n' | grep --quiet --ignore-case "^Status: Connected" || return 1
  { ping -q -c 1 -W 5 1.1.1.1 || ping -q -c 1 -W 5 8.8.8.8 ||
    curl -4 -fsS -m 5 -o /dev/null https://1.1.1.1 || curl -4 -fsS -m 5 -o /dev/null https://8.8.8.8; } >/dev/null 2>&1
}

rm --force "${STATUS}" && guard || { log "The guard against leaks does not work"; exit 1; }
status starting
daemon_start || { log "The NordVPN daemon does not start"; exit 1; }
# One-off commands
test "${1:-run}" = "run" || exec timeout --foreground --kill-after=5s 120s /usr/bin/nordvpn "$@"
# The service
trap 'exit 0' TERM INT
configure
connect || log "Cannot connect, keep trying"
failures=0 && healthy=0
while :; do
  test "$(stat -c %s /var/log/nordvpn/daemon.log 2>/dev/null || echo 0)" -le 10485760 || truncate -s 0 /var/log/nordvpn/daemon.log
  if check || { pause 5 && check; }; then
    test ${healthy} -eq 1 || log "The tunnel is up: $(nordvpn status | tr '\r' '\n' | grep -E '^(Server|IP):' | tr '\n' ' ')"
    healthy=1 && failures=0 && status healthy
    pause 15 && continue
  fi
  healthy=0 && failures=$((failures + 1)) && status unhealthy
  log "The tunnel is down (recovery attempt ${failures})"
  test ${failures} -le 4 && TIMEOUT=15 nordvpn version >/dev/null 2>&1 ||
    { log "Recovery failed, exit to let systemd restart the service"; exit 1; }
  test ${failures} -le 2 || nordvpn disconnect >/dev/null 2>&1
  connect || pause 30
done
EOL
chmod +x "${build}/start.sh"
cat >"${build}/Dockerfile" <<'EOL'
FROM ubuntu:24.04
ARG DEBIAN_FRONTEND=noninteractive
RUN apt-get update && \
    apt-get install -y --no-install-recommends ca-certificates curl iputils-ping nftables && \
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
previous=$(docker images --quiet "${NV_IMAGE}")
docker build --pull --no-cache --tag "${NV_IMAGE}" "${build}"
rm --recursive --force "${build}"
# Stop existing services before removing disabled channels and updating the gateway
systemctl stop "${TITLE}.service" "${TITLE}-${SS_ID}.service" "${TITLE}-${WS_ID}.service" >/dev/null 2>&1 || :
for id in ${DISABLED_CHANNELS[@]+"${DISABLED_CHANNELS[@]}"}; do remove_channel "${id}"; done
docker rm --force "${NV_ID}" "${SS_ID}" "${WS_ID}" >/dev/null 2>&1 || :
test -z "${previous}" || docker image rm --force "${previous}" >/dev/null 2>&1 || :
# Log in to NordVPN and keep the token to log in again when logged out
unset token && test ! -e "${ROOT}/settings/${NV_ID}" || source "${ROOT}/settings/${NV_ID}"
clear -x
while test -z "${token-}" || ! nordvpn account >/dev/null 2>&1; do
  test -n "${token-}" || {
    info "Please, do the following:\n"
    info "1) Log you in at https://my.nordaccount.com/dashboard/nordvpn/access-tokens/\n"
    info "2) Generate new token and past the token below (non-expirable token is better)\n"
    prompt "Specify the token" && token="${REPLY}"
  }
  nordvpn logout >/dev/null 2>&1 || :
  nordvpn login --token "${token}" || unset token
done
echo "token='${token}'" >"${ROOT}/settings/${NV_ID}"
chmod 600 "${ROOT}/settings/${NV_ID}"
# Let choose a country or group as prior
clear -x
if confirm "Would you like to force NordVPN to choose a specific country?"; then
  info "Available countries:\n" && { nordvpn countries || :; }
  info "Available groups:\n" && { nordvpn groups || :; }
  prompt "Specify a country or group" && group="${REPLY}"
fi
# Extend the guide
GUIDE+="$(info "NordVPN has been configured:")\n"
GUIDE+="$(info "- prior country or group:" "${group:-none}")\n\n"

############################
###   Internal scripts   ###
############################

# Create a task to reinstall this tool
if test -f "${BASH_SOURCE[0]-}"; then
  test "${BASH_SOURCE[0]}" -ef "${TASK_TO_REINSTALL}" || cp "${BASH_SOURCE[0]}" "${TASK_TO_REINSTALL}"
elif [[ "${BASH_EXECUTION_STRING-}" == '#!/bin/bash'* ]]; then
  printf '%s\n' "${BASH_EXECUTION_STRING}" >"${TASK_TO_REINSTALL}"
fi

# Create a task to uninstall this tool
cat >"${TASK_TO_UNINSTALL}" <<EOL
#!/bin/sh
export PATH="${PATH}"
has() { command -v "\$1" >/dev/null 2>&1; }
if has docker && ! docker info >/dev/null 2>&1; then
  echo "Docker is not running, start it first and re-run ${TASK_TO_UNINSTALL}" >&2
  exit 1
fi
echo "Remove components"
systemctl disable --now ${TITLE}.service >/dev/null 2>&1
systemctl stop ${TITLE}-${SS_ID}.service ${TITLE}-${WS_ID}.service >/dev/null 2>&1
rm --force ${SYSTEMD}/${TITLE}.service ${SYSTEMD}/${TITLE}-${SS_ID}.service ${SYSTEMD}/${TITLE}-${WS_ID}.service
systemctl daemon-reload >/dev/null 2>&1
systemctl reset-failed ${TITLE}.service ${TITLE}-${SS_ID}.service ${TITLE}-${WS_ID}.service >/dev/null 2>&1
if has docker; then
  docker rm --force ${NV_ID} ${SS_ID} ${WS_ID} >/dev/null 2>&1
  docker run --rm --pull=never --init --env TINI_KILL_PROCESS_GROUP=1 --cap-add NET_ADMIN --sysctl net.ipv6.conf.all.disable_ipv6=1 \\
    --volume ${NV_ID}:/var/lib/nordvpn ${NV_IMAGE} logout --revoke-token >/dev/null 2>&1 ||
    echo "Warning: could not revoke NordVPN token, revoke it manually at https://my.nordaccount.com/dashboard/nordvpn/access-tokens/" >&2
  docker volume rm --force ${NV_ID} ${WS_ID} >/dev/null 2>&1
  docker image rm --force ${NV_IMAGE} ${SS_IMAGE} ${WS_IMAGE} ${YQ_IMAGE} >/dev/null 2>&1
else
  echo "Warning: Docker is not installed; skipped container cleanup and NordVPN token revocation" >&2
fi
echo "Remove all the files"
rm --recursive --force "${ROOT}"
EOL

# Make all the tasks executable
chmod +x "${ROOT}/bin/"*

##############################
###   Configuring services   ###
##############################

# Create systemd units for enabled channels
SERVICES=()
if test -e "${ROOT}/data/${SS_ID}.json"; then
  write_channel_unit "${SS_ID}" "Shadowsocks" \
    "--user 65534:65534" \
    "--volume ${ROOT}/data/${SS_ID}.json:/etc/shadowsocks-rust/config.json:ro" \
    "${SS_IMAGE} ssserver --log-without-time -c /etc/shadowsocks-rust/config.json"
fi
if test -e "${ROOT}/data/${WS_ID}.json"; then
  write_channel_unit "${WS_ID}" "Shadowsocks-over-WebSockets" \
    "--cap-add NET_BIND_SERVICE" \
    "--volume ${WS_ID}:/data" \
    "--volume ${ROOT}/data/${WS_ID}.json:/config/caddy/config.json:ro" \
    "${WS_IMAGE} caddy run --config /config/caddy/config.json"
fi

# Create the main systemd unit for NordVPN
publish=""
for port in ${PUBLISH[@]+"${PUBLISH[@]}"}; do publish+=" --publish 0.0.0.0:${port}"; done
unit_channels=""
if test ${#SERVICES[@]} -gt 0; then
  unit_channels=$'\n'"Wants=${SERVICES[*]}"$'\n'"Upholds=${SERVICES[*]}"
fi
cat >"${SYSTEMD}/${TITLE}.service" <<EOL
[Unit]
Description=NordVPN Gateway
Requires=docker.service
After=docker.service
StartLimitIntervalSec=0${unit_channels}

[Service]
ExecStartPre=-/usr/bin/docker rm --force ${NV_ID}
ExecStart=/usr/bin/docker run --rm --pull=never --name ${NV_ID} --init --tmpfs /run \\
  --env TINI_KILL_PROCESS_GROUP=1 \\
  --cap-add NET_ADMIN \\
  --sysctl net.ipv4.conf.all.src_valid_mark=1 \\
  --sysctl net.ipv6.conf.all.disable_ipv6=1 \\
  --sysctl net.ipv6.conf.default.disable_ipv6=1 \\
  --dns 1.1.1.1 --dns 8.8.8.8 \\
  --log-opt max-size=10m --log-opt max-file=3 \\
  --env "GROUP=${group-}" \\
  --env "ALLOW_TCP=${ALLOW_TCP[*]-}" \\
  --env "ALLOW_UDP=${ALLOW_UDP[*]-}" \\
  --volume ${NV_ID}:/var/lib/nordvpn \\
  --volume ${ROOT}/settings/${NV_ID}:/settings:ro \\
  ${publish:+${publish# } }${NV_IMAGE}
ExecStartPost=:/bin/sh -c 'for i in \$(seq 1 30); do /usr/bin/docker exec ${NV_ID} test -e /run/vpn.status 2>/dev/null && exit 0; kill -0 "\$MAINPID" 2>/dev/null || exit 1; sleep 1; done; exit 1'
ExecStop=-/usr/bin/docker stop -t 5 ${NV_ID}
ExecStopPost=-/usr/bin/docker rm --force ${NV_ID}
SuccessExitStatus=143
Restart=always
RestartSec=5
RestartSteps=4
RestartMaxDelaySec=60s

[Install]
WantedBy=multi-user.target docker.service
EOL

# Start and enable the services
systemctl daemon-reload
systemctl reset-failed "${TITLE}.service" "${TITLE}-${SS_ID}.service" "${TITLE}-${WS_ID}.service" >/dev/null 2>&1 || :
systemctl restart "${TITLE}.service" ||
  { systemctl stop "${TITLE}.service" >/dev/null 2>&1 || :; error "The guard against leaks does not start, see 'journalctl -u ${TITLE}.service'\n"; }
systemctl reenable "${TITLE}.service"

# Save and show the guide
clear -x || :
GUIDE="$(info "NordVPN Gateway")\n\n${GUIDE}"
echo -e "${GUIDE}" | sed 's/\x1B\[[0-9;]*[JKmsu]//g; s/\x1B(B//g' >"${ROOT}/guide.txt"
echo -e "${GUIDE}"
# Wait for the tunnel
info "\nWait for the tunnel...\n"
for i in $(seq 1 36); do
  test "$(docker inspect --format '{{.State.Health.Status}}' "${NV_ID}" 2>/dev/null)" = "healthy" && break
  sleep 5
done
docker logs --tail 3 "${NV_ID}" 2>/dev/null || :
test "$(docker inspect --format '{{.State.Health.Status}}' "${NV_ID}" 2>/dev/null)" = "healthy" ||
  error "The tunnel is not up yet, the containers keep trying, see 'docker logs ${NV_ID}'\n"
