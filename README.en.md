<div align="center">

# Flint2 AWG2SUB + Mihomo

**Native AmneziaWG 2.0 server + isolated network namespace + Mihomo (Clash.Meta) for GL.iNet Flint 2 (`GL-MT6000`)**

[![Device](https://img.shields.io/badge/Device-GL.iNet%20Flint%202%20(GL--MT6000)-0078D4?style=flat-square)](https://www.gl-inet.com/products/gl-mt6000/)
[![OpenWrt](https://img.shields.io/badge/OpenWrt-21.02%2B-00B5E2?style=flat-square)](https://openwrt.org/)
[![Protocol](https://img.shields.io/badge/AmneziaWG-2.0-6F42C1?style=flat-square)](https://github.com/amnezia-vpn/amneziawg-go)
[![Core](https://img.shields.io/badge/Core-Mihomo%20(Clash.Meta)-2EA44F?style=flat-square)](https://github.com/MetaCubeX/mihomo)
[![Lint](https://github.com/notmoney-nothoney/Flint2-installer-awg2sub/actions/workflows/lint.yml/badge.svg)](https://github.com/notmoney-nothoney/Flint2-installer-awg2sub/actions/workflows/lint.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow?style=flat-square)](LICENSE)

[🇷🇺 Русский](README.md) &nbsp;|&nbsp; **🇬🇧 English**

</div>

---

> [!NOTE]
> **2026-12-05 — Verified working:** GL.iNet Flint 2 (`GL-MT6000`), Stable `4.11.3` (`OpenWrt 21.02-SNAPSHOT r15812+1103-46b6ee7ffc`).

## ✨ Highlights

- **No Docker required** — runs natively on OpenWrt with minimal CPU and RAM overhead.
- **Native GL.iNet VPN Dashboard** — keep selecting which home devices go through the tunnel in the stock GL.iNet UI while their traffic is transparently routed through your Mihomo subscription.
- **Zero conflicts** — leaves stock `wgserver`, LAN, DHCP, DNS, Docker, and existing firewall zones/VPN profiles untouched.
- **Bonus AmneziaWG 2.0 server** — dedicated `awg2sub` interface with full AWG 2.0 obfuscation (`S1–S4`, `H1–H4`, `I1`) for direct smartphone connections (LAN or WAN).
- **Clean uninstall** — dedicated `uninstall_awg_sub.sh` script safely removes every component added by the installer.

---

## 🧭 Architecture

```mermaid
flowchart LR
    Phone["📱 Smartphone<br/>phone.conf / phone-wan.conf"] -->|"AWG 2.0 (51821/udp)"| AWG["awg2sub<br/>10.66.0.1/32 · tbl 200"]
    Home["🏠 Home Devices<br/>GL.iNet VPN Dashboard"] -->|"router.conf"| NS["ns_awg2sub / a2s_ns<br/>51822/udp · veth · tbl 201"]
    AWG --> TUN["Mihomo TUN (a2s_tun)<br/>gvisor · MTU 1340 · DNS :1053"]
    NS --> TUN
    TUN -->|"Clash / Mihomo sub"| Proxy["🌐 Proxy Subscription"]
```

| Component | Interface / Port | Purpose |
| --- | --- | --- |
| **Primary AWG 2.0** | `awg2sub` · `51821/udp` · `10.66.0.1/32` · `tbl 200` | Direct smartphone access (`phone.conf` / `phone-wan.conf`) with full AWG 2.0 obfuscation (`Jc/Jmin/Jmax`, `S1–S4`, `H1–H4`, `I1`) |
| **Isolated namespace** | `ns_awg2sub` / `a2s_ns` · `51822/udp` · `veth` `10.66.10.0/30` · `tbl 201` | Local AWG endpoint for the stock GL.iNet WireGuard client (`router.conf`) |
| **Mihomo (`Clash.Meta`)** | `a2s_tun` (TUN, `gvisor`, MTU `1340`) · DNS `:1053` · Mixed `:7890` · WebUI `:9090` | Subscription-based proxy routing, `fake-ip` DNS, and `metacubexd` WebUI |

---

## 📋 Requirements

- **GL.iNet Flint 2 (`GL-MT6000`)** (Stable or Beta firmware).
- A **Clash / Mihomo** subscription URL.
- **Configuration backup** before making changes:
  `GL.iNet UI → System → Backup / Flash Firmware → Generate archive`

---

## 🚀 Installation

> [!IMPORTANT]
> Always create a router configuration backup before running the installer.

### Interactive install (one-liner)

```sh
curl -fsSL https://raw.githubusercontent.com/notmoney-nothoney/Flint2-installer-awg2sub/main/setup_awg_sub.sh \
  -o /root/setup_awg_sub.sh && \
chmod +x /root/setup_awg_sub.sh && \
sh /root/setup_awg_sub.sh "https://your-provider.com/sub/YOUR_TOKEN"
```

Replace `https://your-provider.com/sub/YOUR_TOKEN` with your subscription URL.

### Non-interactive mode (`--auto`)

```sh
sh /root/setup_awg_sub.sh "https://your-provider.com/sub/YOUR_TOKEN" --auto
```

<details>
<summary>⚙️ Environment variable overrides (optional)</summary>

You can override default parameters before running the script:

```sh
WGS_PORT=51830 AWG_MTU=1320 sh /root/setup_awg_sub.sh "https://your-provider.com/sub/YOUR_TOKEN" --auto
```

| Variable | Default | Description |
| --- | --- | --- |
| `AWG_IFACE` | `awg2sub` | Main AWG 2.0 interface name |
| `WGS_PORT` | `51821` | UDP listen port for main AWG 2.0 server |
| `AWG_NS_PORT` | `51822` | UDP listen port for namespace AWG server |
| `AWG_MTU` | `1340` | Unified MTU for tunnels and client profiles |
| `AWG_DNS` | `1.1.1.1` | DNS server in generated client configs |
| `MIHOMO_MIXED_PORT` | `7890` | Mihomo HTTP/SOCKS5 mixed proxy port |
| `MIHOMO_API_PORT` | `9090` | Mihomo API and `metacubexd` WebUI port |
| `MIHOMO_DNS_PORT` | `1053` | Mihomo local `fake-ip` DNS port |

</details>

### ✅ Self-check verification

At the end of installation, the script prints a self-check summary. Expected output:

```text
=== Self-check ===
  awg2sub:    UP (51821/udp, phone 10.66.0.2/32, tbl 200, AWG 2.0)
  ns/veth:    UP / UP (51822/udp, router 10.66.1.3/32, tbl 201, simplified AWG)
  mihomo/tun: RUNNING / UP
  proxy IP:   <not your WAN IP>
  WebUI:      http://<LAN_IP>:9090/ui/?hostname=<LAN_IP>&port=9090
  configs:    /etc/amnezia/phone.conf | /etc/amnezia/phone-wan.conf | /etc/amnezia/router.conf
```

---

## 🛠 Post-Install

### 🌐 Mihomo WebUI (`metacubexd`)

Open in your browser (replace `<LAN_IP>` with your router's LAN IP, e.g. `192.168.8.1`):

```text
http://<LAN_IP>:9090/ui/?hostname=<LAN_IP>&port=9090
```

### 🧩 Stock GL.iNet UI Profiles

The installer creates the **`AWG2SUB`** group (`group_9901`) with **`phone`** (`peer_9901`) and **`router`** (`peer_9902`) profiles without modifying existing groups:

```text
VPN → WireGuard Client → group "AWG2SUB" → profiles "phone" & "router"
```

- **`router`** — select this profile in **VPN Dashboard** to route home devices through Mihomo.
- **`phone`** — imported for visibility (use the config file or QR code below on your phone).

### 📱 Client Configs & QR Code

<details>
<summary>Show commands to view configs and generate QR codes</summary>

Print configs (LAN / WAN / router):

```sh
cat /etc/amnezia/phone.conf
cat /etc/amnezia/phone-wan.conf
cat /etc/amnezia/router.conf
```

Generate QR code for LAN (`phone.conf`):

```sh
command -v qrencode >/dev/null 2>&1 || opkg install qrencode
qrencode -t ANSIUTF8 -m 1 < /etc/amnezia/phone.conf
```

Generate QR code for external WAN access (`phone-wan.conf`):

```sh
qrencode -t ANSIUTF8 -m 1 < /etc/amnezia/phone-wan.conf
```

</details>

---

## 🗑 Uninstall

```sh
curl -fsSL https://raw.githubusercontent.com/notmoney-nothoney/Flint2-installer-awg2sub/main/uninstall_awg_sub.sh \
  -o /root/uninstall_awg_sub.sh && \
chmod +x /root/uninstall_awg_sub.sh && \
sh /root/uninstall_awg_sub.sh
```

Removes all created interfaces, network namespace/`veth`, policy routing rules and tables, init services (`mihomo`, `awg-ns`), hotplug hooks, UCI/`sysctl.conf`/`sysupgrade.conf` entries, `/etc/amnezia`, `/etc/mihomo` (configs and WebUI), and `/usr/bin/mihomo`.

> [!TIP]
> **Preserves:** stock `wgserver`, LAN, DHCP, DNS, Docker, stock firewall zones/rules, and all other VPN profiles.

---

## ☕ Support the Project

**Support the project — buy me a coffee via the link below:**

[![Buy Me a Coffee](https://img.shields.io/badge/☕_Buy_Me_a_Coffee-choco.tips-FFDD00?style=for-the-badge)](https://choco.tips/qr/31432531)

👉 **https://choco.tips/qr/31432531**

---

## ⚠️ Disclaimer

All materials and scripts in this repository are published strictly for **educational, informational, and research purposes** to study routing, Linux network namespaces, and tunneling protocols on your own hardware.

The author does not encourage violating any laws, does not endorse bypassing restrictions, and assumes no liability for any direct or indirect use of the provided code. Everything is provided **"as-is"** without warranty of any kind.

Licensed under the [MIT License](LICENSE).
