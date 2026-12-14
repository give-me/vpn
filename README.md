# VPN Gateway

VPN Gateway turns a Linux server into a gateway where a [NordVPN](https://nordvpn.com/) tunnel or a custom
[WireGuard](https://www.wireguard.com/) VPN sits behind [Shadowsocks](https://shadowsocks.org/) and/or
Shadowsocks-over-WebSockets. It is useful when you cannot access your VPN directly or lack a stable connection, while
still wanting to route traffic through it behind a resilient proxy channel.

## Installation

Two channels can be used individually or together to access the gateway from your devices:

| Channel                                 | Difficulty | Access control | Public access to a server    | Requirements                                                                                                                                               |
|-----------------------------------------|------------|----------------|------------------------------|------------------------------------------------------------------------------------------------------------------------------------------------------------|
| Shadowsocks (traffic masking available) | Low        | Shared key     | Required by domain or IPv4   | Install [Outline Client App](https://getoutline.org/get-started/); if using a domain, point it to the server via an IPv4 `A` record only (no `AAAA`)      |
| Shadowsocks-over-WebSockets             | Normal     | Shared key     | Required by domain only      | Install [Outline Client App](https://getoutline.org/get-started/), point the domain via an IPv4 `A` record only (no `AAAA`), and keep TCP port `443` free |

1. Prepare:
   1. Prepare an outbound VPN:
      - a [NordVPN](https://nordvpn.com/) subscription, **or**
      - a standard [WireGuard](https://www.wireguard.com/) client config (`*.conf`) — place it in the directory where
        you run the installer or enter its path interactively (with Tab completion).
   2. Fulfill the requirements for the channel(s) you plan to enable from the table above.
   3. Provision a fresh **Ubuntu 24.04 LTS** server with at least **1 GiB RAM** (e.g. on
      [DigitalOcean](https://digitalocean.com/) or similar).

2. Connect over SSH and switch to `root`:

   ```bash
   sudo --login
   ```

3. Update the system:

   ```bash
   apt update && apt upgrade -y
   ```

4. Run the installer and follow the prompts:

   ```bash
   bash -c "$(curl -fsSL https://github.com/give-me/vpn/raw/master/install.sh)"
   ```

## Under the hood

Everything runs in Docker containers (Docker is installed from [get.docker.com](https://get.docker.com) if absent).
Host routing is left untouched, and public ports are published by Docker on IPv4 (`0.0.0.0`) — note that Docker
publishes ports directly via netfilter, bypassing host firewalls such as UFW:

- `gateway` holds the outbound VPN tunnel and a fail-closed `nftables` leak guard, with all unused Linux capabilities
  dropped so host SSH is never blocked:
  - **NordVPN:** runs the NordVPN client (NordLynx) with its kill switch and an `nftables` guard (dropping IPv6,
    unsolicited `nordlynx` ingress, `invalid`/`untracked` and private-range egress, and outbound-initiated traffic on
    allowlisted ports). A monitor loop checks connectivity every 15 seconds, re-authenticates only when logged out,
    reconnects when needed, and exits for `systemd` restart as a last resort.
  - **Custom VPN (WireGuard):** validates the WireGuard config on the host before building (ignoring IPv6 and config
    hooks; rejecting AmneziaWG and subnet overlaps), compiles runtime data to `/opt/vpn-gateway/data/custom`, applies a
    fail-closed `nftables` + blackhole policy-routing kill switch before channels start, isolates domain-endpoint DNS
    resolution to an unprivileged `vpnresolve` user (resolved outside the tunnel via `1.1.1.1`/`8.8.8.8`), and
    monitors/recovers `wg0` every 15 seconds.
- Enabled channels (`shadowsocks-ss`, `shadowsocks-ws`) run read-only as unprivileged user `65534` with all Linux
  capabilities dropped inside the `gateway` container's network namespace, so their outbound traffic can reach the
  Internet through the tunnel only. `shadowsocks-ss` enables replay-attack rejection; `shadowsocks-ws` uses TLS-ALPN-01
  on TCP `443` (port `80` is not required) and defaults to HTTP `404` on unknown paths.
- Named Docker volumes store persistent state (`gateway` for NordVPN client state, `shadowsocks-ws` for Caddy TLS
  certificates).
- `systemd` manages `vpn-gateway.service` and a bound unit for each enabled channel
  (`vpn-gateway-shadowsocks-ss.service`, `vpn-gateway-shadowsocks-ws.service`), starting channels only after the leak
  guard is active and re-attaching them automatically on restarts, crashes, or reboots.

File structure created during installation:

```text
/
├── etc/
│   └── systemd/
│       └── system/
│           └── vpn-gateway*.service  (systemd units for the gateway and enabled channels)
└── opt/
    └── vpn-gateway/
        ├── settings/                 (VPN and channel settings/credentials, dir 0700 / files 0600)
        ├── data/                     (generated channel and custom VPN configs, mode 0400/0600)
        ├── bin/
        │   ├── reinstall.sh          (reconfigure without updating this tool)
        │   └── uninstall.sh          (remove services, containers, volumes, images, and files)
        └── guide.txt                 (connection instructions, mode 0600)
```

Traffic flow between your device and the Internet:

```mermaid
flowchart LR
    Y --Shadowsocks-->                 SS --Decrypted traffic--> GW
    Y --Shadowsocks-over-WebSockets--> WS --Decrypted traffic--> GW
    GW --VPN tunnel-->                 VN ---> I

    Y[Your device]
    VN[NordVPN / WireGuard]
    I[Internet]

    subgraph Your server
        subgraph Network of the gateway container
            SS[Shadowsocks container]
            WS[Caddy container]
            GW[Gateway container]
        end
    end
```

## Maintenance

Run these commands as `root` (`/opt/vpn-gateway` is `0700`). Retrieve connection instructions anytime with
`cat /opt/vpn-gateway/guide.txt`. Useful commands:

- `systemctl status 'vpn-gateway*'` — status of the gateway and channel services;
- `systemctl restart vpn-gateway` — restart the gateway and re-attach channels;
- `journalctl -u 'vpn-gateway*' -n 50` — recent service events;
- `docker ps` — container status and tunnel health;
- `docker exec gateway nordvpn status` (NordVPN) or `docker exec gateway wg show` (WireGuard) — tunnel status;
- `docker logs gateway` — tunnel and reconnection logs (`docker logs shadowsocks-ss` / `docker logs shadowsocks-ws` for channels).

To reconfigure (including switching between NordVPN and Custom VPN) *without* updating this tool, run
`/opt/vpn-gateway/bin/reinstall.sh` as `root`. To reconfigure *and* update to the latest version, repeat steps 2 and 4
above. Both paths preserve existing channel secrets/ports (delete a file under `/opt/vpn-gateway/settings/` before
re-running to rotate its key) and update container images.

## Uninstallation

Run `/opt/vpn-gateway/bin/uninstall.sh` as `root` while Docker is running. It removes all systemd units, containers,
volumes, images, and `/opt/vpn-gateway` (and revokes the NordVPN token via `nordvpn logout` when NordVPN is active).
Docker itself is left installed.
