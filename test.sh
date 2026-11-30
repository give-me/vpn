#!/bin/bash

set -o errexit
set -o pipefail
set -o nounset

# Usage: ./test.sh ss|ws|all
test $# -eq 1 && [[ "${1}" =~ ^(ss|ws|all)$ ]] || { echo "Usage: ${0} ss|ws|all"; exit 1; }
CHANNELS=" ${1} " && test "${1}" != all || CHANNELS=" ss ws "
ROOT="/opt/vpn-gateway"
ENV="$(dirname "$0")/test.env"
LOG="$(dirname "$0")/test.log"
touch "${ENV}" "${LOG}" && chmod 600 "${ENV}" "${LOG}"
exec > >(tee "${LOG}") 2>&1

#---------
# Settings
#---------

# Ask for missing settings once and keep them
function setting() {
  test -e "${ENV}" && source "${ENV}"
  test -n "${!1-}" && return 0
  read -r -p "${2}: " "${1}" && test -n "${!1}" || { echo "${2} is not specified"; exit 1; }
  echo "${1}='${!1}'" >>"${ENV}"
}
setting VM    "Virtual machine as user@host"
setting TOKEN "NordVPN token"
[[ "${CHANNELS}" != *" ws "* ]] || setting DOMAIN "Domain of the virtual machine"
SSH=(ssh -o StrictHostKeyChecking=accept-new "${VM}")

#-------------
# Installation
#-------------

# Answer the questions of the installer (Y/N are keys, the rest are lines)
[[ "${CHANNELS}" == *" ws "* ]] && answers="N${DOMAIN}"$'\n' || answers="Y"
[[ "${CHANNELS}" == *" ss "* ]] && answers+="YN" || answers+="N"
[[ "${CHANNELS}" != *" ws "* ]] || answers+="YNN"
answers+="${TOKEN}"$'\n'"N"
# Install this tool from scratch
scp -o StrictHostKeyChecking=accept-new "$(dirname "$0")/install.sh" "${VM}:/tmp/install.sh"
"${SSH[@]}" sudo bash -s <<EOL
  timeout 120s docker exec gateway nordvpn logout >/dev/null 2>&1
  systemctl disable --now vpn-gateway.service >/dev/null 2>&1
  systemctl stop vpn-gateway-shadowsocks-ss.service vpn-gateway-shadowsocks-ws.service >/dev/null 2>&1
  rm --force /etc/systemd/system/vpn-gateway*.service
  systemctl daemon-reload >/dev/null 2>&1
  systemctl reset-failed vpn-gateway.service vpn-gateway-shadowsocks-ss.service vpn-gateway-shadowsocks-ws.service >/dev/null 2>&1
  docker rm --force gateway shadowsocks-ss shadowsocks-ws >/dev/null 2>&1
  docker volume rm --force gateway >/dev/null 2>&1
  rm --recursive --force ${ROOT}/settings ${ROOT}/guide.txt
EOL
"${SSH[@]}" 'trap "rm -f /tmp/install.sh" EXIT; sudo env TERM=xterm bash -c "$(cat /tmp/install.sh)"' <<<"${answers}"

#-------
# Checks
#-------

"${SSH[@]}" sudo env "CHANNELS='${CHANNELS}'" "DOMAIN='${DOMAIN:-}'" "ROOT='${ROOT}'" bash -s <<'EOL'
set -o errexit
set -o pipefail
set -o nounset

trap 'docker rm --force sslocal >/dev/null 2>&1 || :; [[ "${CHANNELS}" != *" ss "* ]] || docker image rm --force ghcr.io/shadowsocks/sslocal-rust:latest >/dev/null 2>&1 || :' EXIT

CONTAINERS=(gateway)
SERVICES=(vpn-gateway.service)
[[ "${CHANNELS}" != *" ss "* ]] || { CONTAINERS+=(shadowsocks-ss); SERVICES+=(vpn-gateway-shadowsocks-ss.service); }
[[ "${CHANNELS}" != *" ws "* ]] || { CONTAINERS+=(shadowsocks-ws); SERVICES+=(vpn-gateway-shadowsocks-ws.service); }

# The services and containers are up and healthy
function check_containers() {
  ready() {
    test "$(docker inspect --format '{{.State.Health.Status}}' gateway 2>/dev/null)" = "healthy" || return 1
    for unit in "${SERVICES[@]}"; do systemctl is-active --quiet "${unit}" || return 1; done
    for id in "${CONTAINERS[@]}"; do test "$(docker inspect --format '{{.State.Running}}' "${id}" 2>/dev/null)" = "true" || return 1; done
  }
  local i unit id
  for i in $(seq 1 18); do
    ready && break
    sleep 10
  done
  systemctl status 'vpn-gateway*' --no-pager --lines=0 || :
  docker ps --all --format 'table {{.Names}}\t{{.Status}}'
  for unit in "${SERVICES[@]}"; do
    systemctl is-active --quiet "${unit}" ||
      { echo "FAIL: ${unit} is not active"; systemctl status "${unit}" --no-pager; exit 1; }
  done
  for id in "${CONTAINERS[@]}"; do
    test "$(docker inspect --format '{{.State.Running}}' "${id}" 2>/dev/null)" = "true" ||
      { echo "FAIL: ${id} is down"; docker logs --tail 20 "${id}"; exit 1; }
  done
  test "$(docker inspect --format '{{.State.Health.Status}}' gateway)" = "healthy" ||
    { echo "FAIL: the tunnel is not healthy"; docker logs --tail 20 gateway; exit 1; }
  docker logs --tail 3 gateway
  echo "OK: containers"
}

function container_ids() {
  local id
  for id in "${CONTAINERS[@]}"; do
    echo "${id}=$(docker inspect --format '{{.Id}}' "${id}" 2>/dev/null || :)"
  done
}

function assert_new_containers() {
  local before="${1}" after && after=$(container_ids)
  local name old new
  for name in "${CONTAINERS[@]}"; do
    old=$(grep "^${name}=" <<<"${before}" | cut -d= -f2)
    new=$(grep "^${name}=" <<<"${after}" | cut -d= -f2)
    test -n "${new}" && test "${new}" != "${old}" ||
      { echo "FAIL: ${name} did not get a new container (${old} -> ${new})"; exit 1; }
  done
  echo "OK: recreated ${CONTAINERS[*]}"
}

# Shadowsocks leads to Internet through the tunnel
function check_ss() {
  local url answer
  url=$(grep -m 1 -o 'ss://[^ ]*' "${ROOT}/guide.txt" | sed 's|@[^:]*:|@127.0.0.1:|; s|/?prefix=[^#]*||')
  docker rm --force sslocal >/dev/null 2>&1 || :
  docker run --rm --detach --name sslocal --net host ghcr.io/shadowsocks/sslocal-rust:latest \
    sslocal --server-url "${url}" --local-addr 127.0.0.1:1080 >/dev/null
  sleep 3
  answer=$(curl -4 -s -m 15 --socks5-hostname 127.0.0.1:1080 https://api.nordvpn.com/v1/helpers/ips/insights || :)
  docker rm --force sslocal >/dev/null 2>&1 || :
  echo "${answer}" | grep --quiet '"protected":true' && echo "OK: ss" ||
    { echo "FAIL: ss ${answer}"; exit 1; }
}

# Shadowsocks-over-WebSockets serves the key over HTTPS and upgrades WebSocket connections
function check_ws() {
  local i key_path tcp_path body ws
  source "${ROOT}/settings/shadowsocks-ws"
  for i in $(seq 1 12); do
    body=$(curl -4 -fsS -m 15 --resolve "${DOMAIN}:443:127.0.0.1" "https://${DOMAIN}/${key_path}" 2>/dev/null || :)
    if grep --quiet '^transport:' <<<"${body}"; then
      ws=$(curl -4 -sS -i --http1.1 -m 5 --resolve "${DOMAIN}:443:127.0.0.1" \
        -H "Connection: Upgrade" -H "Upgrade: websocket" \
        -H "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==" -H "Sec-WebSocket-Version: 13" \
        "https://${DOMAIN}/${tcp_path}" 2>/dev/null | head -n 1 || :)
      grep --quiet ' 101 ' <<<"${ws}" && { echo "OK: ws"; return 0; }
      echo "FAIL: ws upgrade (${ws})" && docker logs --tail 20 shadowsocks-ws && exit 1
    fi
    sleep 10
  done
  echo "FAIL: ws" && docker logs --tail 20 shadowsocks-ws && exit 1
}

function check_channels() {
  check_containers
  [[ "${CHANNELS}" != *" ss "* ]] || check_ss
  [[ "${CHANNELS}" != *" ws "* ]] || check_ws
}

check_channels

# The channels survive a restart of the service
before=$(container_ids)
systemctl restart vpn-gateway
check_channels
assert_new_containers "${before}"

# The service and channels auto-recover after a crash of the gateway container
before=$(container_ids)
old=$(docker inspect --format '{{.Id}}' gateway)
docker kill gateway >/dev/null
id=""
for i in $(seq 1 30); do
  id=$(docker inspect --format '{{.Id}}' gateway 2>/dev/null || :)
  test -n "${id}" && test "${id}" != "${old}" && break
  sleep 1
done
test -n "${id}" && test "${id}" != "${old}" || { echo "FAIL: gateway was not restarted by systemd"; exit 1; }
check_channels
assert_new_containers "${before}"

echo "OK: all"
EOL
