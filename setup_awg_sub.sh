#!/bin/sh
# =============================================================================
# setup_native_awg.sh v7.0
# Kernel AmneziaWG (kmod-amneziawg) + native Mihomo (без Docker)
# Для GL.iNet GL-MT6000 (OpenWrt 21.02-SNAPSHOT)
# Проверка luci-app-amneziawg ОТКЛЮЧЕНА — скрипт не зависит от неё.
# =============================================================================

SUB_URL="$1"
AUTO_MODE="$2"
MIHOMO_DIR="/etc/mihomo"
AWG_DIR="/etc/amnezia"
AWG_IFACE="awg0"
WGS_PORT="51820"

[ -z "$SUB_URL" ] && { echo "Usage: sh $0 \"<SUB_URL>\" [--auto]"; exit 1; }

pause_step() {
    [ "$AUTO_MODE" = "--auto" ] && return 0
    printf "\n>>> [PAUSE] %s (Enter=continue, q=abort): " "$1"
    read -r a; case "$a" in q|Q) echo "Aborted."; exit 0 ;; esac
}

# =============================================================================
echo "[1/10] Dependencies (без проверки luci-app-amneziawg)..."
# =============================================================================
opkg update >/dev/null 2>&1
opkg install curl ca-bundle coreutils-nohup kmod-tun jq >/dev/null 2>&1

opkg list-installed | grep -q kmod-amneziawg || { echo "ERROR: kmod-amneziawg not installed"; exit 1; }
AWG_BIN=$(command -v awg || command -v wg)
[ -z "$AWG_BIN" ] && { echo "ERROR: awg binary not found"; exit 1; }
echo "  awg:        $AWG_BIN"
echo "  kmod:       present"

modprobe amneziawg 2>/dev/null || true
sleep 1
lsmod | grep -q amneziawg && echo "  module:     loaded" || echo "  module:     WARN not loaded"

LAN_IP=$(uci -q get network.lan.ipaddr || echo "192.168.8.1")
WAN_IFACE=$(ip route show default | awk '/default/ {print $5; exit}')
[ -z "$WAN_IFACE" ] && WAN_IFACE=$(uci -q get network.wan.device || echo "pppoe-wan")
echo "  LAN IP:     $LAN_IP"
echo "  WAN iface:  $WAN_IFACE"

# =============================================================================
echo "[2/10] Preparing directories..."
# =============================================================================
mkdir -p "$MIHOMO_DIR" "$AWG_DIR"

# =============================================================================
echo "[3/10] Generating AWG keys & config..."
# =============================================================================
SRV_PRIV=$(timeout 10 $AWG_BIN genkey)
SRV_PUB=$(echo "$SRV_PRIV" | timeout 10 $AWG_BIN pubkey)
CLI_PRIV=$(timeout 10 $AWG_BIN genkey)
CLI_PUB=$(echo "$CLI_PRIV" | timeout 10 $AWG_BIN pubkey)

cat > "$AWG_DIR/awg0.conf" << EOF
[Interface]
PrivateKey = $SRV_PRIV
Address = 10.1.0.1/24
ListenPort = $WGS_PORT
Jc = 3
Jmin = 50
Jmax = 1000
S1 = 75
S2 = 75
H1 = 1234567891
H2 = 1234567892
H3 = 1234567893
H4 = 1234567894

[Peer]
PublicKey = $CLI_PUB
AllowedIPs = 10.1.1.2/32
PersistentKeepalive = 25
EOF
echo "  $AWG_DIR/awg0.conf written"

# =============================================================================
echo "[4/10] Starting AWG (kernel module)..."
# =============================================================================
ip link delete "$AWG_IFACE" 2>/dev/null || true
sleep 1
if ip link add dev "$AWG_IFACE" type amneziawg 2>/dev/null; then
    $AWG_BIN setconf "$AWG_IFACE" "$AWG_DIR/awg0.conf"
    ip addr add 10.1.0.1/24 dev "$AWG_IFACE" 2>/dev/null || true
    ip link set up dev "$AWG_IFACE"
else
    echo "  ip link add failed, trying awg-quick fallback..."
    AWG_QUICK=$(command -v awg-quick)
    [ -z "$AWG_QUICK" ] && { echo "ERROR: no amneziawg kernel support"; exit 1; }
    $AWG_QUICK up "$AWG_DIR/awg0.conf" || { echo "ERROR: awg-quick failed"; exit 1; }
fi
sleep 1
ip link show "$AWG_IFACE" >/dev/null 2>&1 || { echo "ERROR: $AWG_IFACE not up"; exit 1; }
echo "  $AWG_IFACE: UP"

# =============================================================================
echo "[5/10] Injecting profile into GL.iNet Web UI..."
# =============================================================================
uci -q delete wireguard.group_9901
uci -q delete wireguard.peer_9901

uci set wireguard.group_9901='groups'
uci set wireguard.group_9901.group_type='2'
uci set wireguard.group_9901.auth_type='0'
uci set wireguard.group_9901.group_name='Native AWG (Mihomo-Sub)'

uci set wireguard.peer_9901='peers'
uci set wireguard.peer_9901.group_id='9901'
uci set wireguard.peer_9901.name='router-local-mihomo'
uci set wireguard.peer_9901.address_v4='10.1.1.2/32'
uci set wireguard.peer_9901.private_key="$CLI_PRIV"
uci set wireguard.peer_9901.public_key="$SRV_PUB"
uci set wireguard.peer_9901.end_point="127.0.0.1:${WGS_PORT}"
uci set wireguard.peer_9901.allowed_ips='0.0.0.0/0'
uci set wireguard.peer_9901.dns='1.1.1.1'
uci set wireguard.peer_9901.mtu='1340'
uci set wireguard.peer_9901.persistent_keepalive='25'
uci set wireguard.peer_9901.presharedkey_enable='0'
uci set wireguard.peer_9901.local_access='0'
uci set wireguard.peer_9901.masq='1'
uci set wireguard.peer_9901.type='1'

for param in jc jmin jmax s1 s2 s3 s4 h1 h2 h3 h4 i1 i2 i3 i4 i5; do
    val=$($AWG_BIN showconf "$AWG_IFACE" 2>/dev/null | grep -i "^${param}[[:space:]]*=" | head -n 1 | cut -d '=' -f 2 | tr -d ' ')
    if [ -n "$val" ]; then
        uci set "wireguard.peer_9901.${param}=$val"
    else
        uci -q delete "wireguard.peer_9901.${param}"
    fi
done
uci commit wireguard
echo "  GL.iNet UI profile injected"

# Также сохраняем .conf для ручного импорта
cat > "$AWG_DIR/client-router.conf" << EOF
[Interface]
PrivateKey = $CLI_PRIV
Address = 10.1.1.2/32
DNS = 1.1.1.1
MTU = 1340
Jc = 3
Jmin = 50
Jmax = 1000
S1 = 75
S2 = 75
H1 = 1234567891
H2 = 1234567892
H3 = 1234567893
H4 = 1234567894

[Peer]
PublicKey = $SRV_PUB
Endpoint = 127.0.0.1:$WGS_PORT
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25
EOF
echo "  client-router.conf saved (для ручного импорта)"

# =============================================================================
echo "[6/10] Writing Mihomo config.yaml..."
# =============================================================================
rm -f "$MIHOMO_DIR"/*.dat "$MIHOMO_DIR"/country.mmdb 2>/dev/null || true

cat > "$MIHOMO_DIR/config.yaml" << YAML
mixed-port: 7890
allow-lan: true
bind-address: '*'
mode: rule
log-level: info
external-controller: 0.0.0.0:9090
external-ui: ui
interface-name: $WAN_IFACE

tun:
  enable: true
  stack: gvisor
  device: utun
  auto-route: false
  auto-detect-interface: false

dns:
  enable: true
  listen: 0.0.0.0:1053
  enhanced-mode: fake-ip
  fake-ip-range: 198.18.0.1/16
  nameserver:
    - https://1.1.1.1/dns-query#PROXY
    - https://8.8.8.8/dns-query#PROXY

proxy-providers:
  sub:
    type: http
    url: "$SUB_URL"
    interval: 3600
    path: ./sub.yaml
    header:
      User-Agent:
        - "clash.meta"
    health-check:
      enable: true
      url: http://www.gstatic.com/generate_204
      interval: 300

proxy-groups:
  - name: PROXY
    type: url-test
    url: http://www.gstatic.com/generate_204
    interval: 60
    lazy: false
    tolerance: 50
    use:
      - sub

rules:
  - IP-CIDR,10.0.0.0/8,DIRECT,no-resolve
  - IP-CIDR,127.0.0.0/8,DIRECT,no-resolve
  - IP-CIDR,169.254.0.0/16,DIRECT,no-resolve
  - IP-CIDR,172.16.0.0/12,DIRECT,no-resolve
  - IP-CIDR,192.168.0.0/16,DIRECT,no-resolve
  - IP-CIDR,100.64.0.0/10,DIRECT,no-resolve
  - IP-CIDR6,fc00::/7,DIRECT,no-resolve
  - IP-CIDR6,fe80::/10,DIRECT,no-resolve
  - IP-CIDR6,::1/128,DIRECT,no-resolve
  - MATCH,PROXY
YAML
echo "  config.yaml written"

# =============================================================================
echo "[7/10] Installing native Mihomo binary & init scripts..."
# =============================================================================
if [ ! -x /usr/bin/mihomo ]; then
    MIHOMO_VER="v1.18.1"
    MIHOMO_URL="https://github.com/MetaCubeX/mihomo/releases/download/${MIHOMO_VER}/mihomo-linux-arm64-${MIHOMO_VER}.gz"
    echo "  Downloading Mihomo ${MIHOMO_VER}..."
    curl -fL --max-time 60 "$MIHOMO_URL" -o /tmp/mihomo.gz || { echo "ERROR: mihomo download failed"; exit 1; }
    gunzip -f /tmp/mihomo.gz
    chmod +x /tmp/mihomo
    mv /tmp/mihomo /usr/bin/mihomo
fi
echo "  /usr/bin/mihomo: present"

# init.d для AWG (создаёт интерфейс и применяет конфиг)
cat > /etc/init.d/amneziawg << 'INIT'
#!/bin/sh /etc/rc.common
USE_PROCD=1
START=95
STOP=10

start_service() {
    modprobe amneziawg 2>/dev/null
    sleep 1
    ip link show awg0 >/dev/null 2>&1 && ip link delete dev awg0
    ip link add dev awg0 type amneziawg || return 1
    awg setconf awg0 /etc/amnezia/awg0.conf
    ip addr add 10.1.0.1/24 dev awg0 2>/dev/null || true
    ip link set up dev awg0
}
stop_service() {
    ip link delete dev awg0 2>/dev/null || true
}
INIT
chmod +x /etc/init.d/amneziawg
/etc/init.d/amneziawg enable

# init.d для Mihomo
cat > /etc/init.d/mihomo << 'INIT'
#!/bin/sh /etc/rc.common
USE_PROCD=1
START=99
STOP=01

start_service() {
    [ ! -c /dev/net/tun ] && { mkdir -p /dev/net; mknod /dev/net/tun c 10 200; chmod 600 /dev/net/tun; }
    procd_open_instance
    procd_set_param command /usr/bin/mihomo
    procd_append_param command -d /etc/mihomo
    procd_append_param command -f /etc/mihomo/config.yaml
    procd_set_param pidfile /var/run/mihomo.pid
    procd_set_param respawn
    procd_set_param stdout 1
    procd_set_param stderr 1
    procd_close_instance
}
INIT
chmod +x /etc/init.d/mihomo
/etc/init.d/mihomo enable
/etc/init.d/mihomo restart
sleep 5

if ip link show utun >/dev/null 2>&1; then
    ip link set up dev utun 2>/dev/null
    echo "  utun: UP"
else
    echo "  utun: WARN not appeared"
fi

# =============================================================================
echo "[8/10] Configuring routing & firewall..."
# =============================================================================
for s in mihomo_rt_peer_main mihomo_rt_peer_200 mihomo_rt_peer_205 mihomo_rt_utun mihomo_rule_iif utun; do
    uci -q delete "network.$s"
done

uci set network.utun='interface'
uci set network.utun.proto='none'
uci set network.utun.device='utun'
uci set network.utun.auto='0'

uci set network.mihomo_rt_peer_main='route'
uci set network.mihomo_rt_peer_main.interface="$AWG_IFACE"
uci set network.mihomo_rt_peer_main.target='10.1.1.2/32'

uci set network.mihomo_rt_peer_200='route'
uci set network.mihomo_rt_peer_200.interface="$AWG_IFACE"
uci set network.mihomo_rt_peer_200.target='10.1.1.2/32'
uci set network.mihomo_rt_peer_200.table='200'

uci set network.mihomo_rt_peer_205='route'
uci set network.mihomo_rt_peer_205.interface="$AWG_IFACE"
uci set network.mihomo_rt_peer_205.target='10.1.1.2/32'
uci set network.mihomo_rt_peer_205.table='205'

uci set network.mihomo_rt_utun='route'
uci set network.mihomo_rt_utun.interface='utun'
uci set network.mihomo_rt_utun.target='0.0.0.0/0'
uci set network.mihomo_rt_utun.table='200'

uci set network.mihomo_rule_iif='rule'
uci set network.mihomo_rule_iif.in="$AWG_IFACE"
uci set network.mihomo_rule_iif.lookup='200'
uci set network.mihomo_rule_iif.priority='50'
uci commit network

for s in mihomo_fwd_wan mihomo_fwd_utun mihomo_fwd_ret mihomo_dns_udp mihomo_dns_tcp mihomo_lan_access utun; do
    uci -q delete "firewall.$s"
done

uci set firewall.utun='zone'
uci set firewall.utun.name='utun'
uci set firewall.utun.network='utun'
uci set firewall.utun.input='ACCEPT'
uci set firewall.utun.output='ACCEPT'
uci set firewall.utun.forward='ACCEPT'
uci set firewall.utun.masq='1'
uci set firewall.utun.mtu_fix='1'
uci set firewall.utun.enabled='1'

uci set firewall.mihomo_fwd_wan='forwarding'
uci set firewall.mihomo_fwd_wan.src="$AWG_IFACE"
uci set firewall.mihomo_fwd_wan.dest='wan'
uci set firewall.mihomo_fwd_wan.enabled='1'

uci set firewall.mihomo_fwd_utun='forwarding'
uci set firewall.mihomo_fwd_utun.src="$AWG_IFACE"
uci set firewall.mihomo_fwd_utun.dest='utun'
uci set firewall.mihomo_fwd_utun.enabled='1'

uci set firewall.mihomo_fwd_ret='forwarding'
uci set firewall.mihomo_fwd_ret.src='utun'
uci set firewall.mihomo_fwd_ret.dest="$AWG_IFACE"
uci set firewall.mihomo_fwd_ret.enabled='1'

uci set firewall.mihomo_dns_udp='redirect'
uci set firewall.mihomo_dns_udp.name='mihomo_dns_udp'
uci set firewall.mihomo_dns_udp.src="$AWG_IFACE"
uci set firewall.mihomo_dns_udp.proto='udp'
uci set firewall.mihomo_dns_udp.src_dport='53'
uci set firewall.mihomo_dns_udp.dest_ip='127.0.0.1'
uci set firewall.mihomo_dns_udp.dest_port='1053'
uci set firewall.mihomo_dns_udp.target='DNAT'
uci set firewall.mihomo_dns_udp.family='ipv4'
uci set firewall.mihomo_dns_udp.enabled='1'

uci set firewall.mihomo_dns_tcp='redirect'
uci set firewall.mihomo_dns_tcp.name='mihomo_dns_tcp'
uci set firewall.mihomo_dns_tcp.src="$AWG_IFACE"
uci set firewall.mihomo_dns_tcp.proto='tcp'
uci set firewall.mihomo_dns_tcp.src_dport='53'
uci set firewall.mihomo_dns_tcp.dest_ip='127.0.0.1'
uci set firewall.mihomo_dns_tcp.dest_port='1053'
uci set firewall.mihomo_dns_tcp.target='DNAT'
uci set firewall.mihomo_dns_tcp.family='ipv4'
uci set firewall.mihomo_dns_tcp.enabled='1'

uci set firewall.mihomo_lan_access='rule'
uci set firewall.mihomo_lan_access.name='Allow-Mihomo-LAN'
uci set firewall.mihomo_lan_access.src='lan'
uci set firewall.mihomo_lan_access.proto='tcp udp'
uci set firewall.mihomo_lan_access.dest_port='7890 9090 1053'
uci set firewall.mihomo_lan_access.target='ACCEPT'
uci set firewall.mihomo_lan_access.enabled='1'
uci commit firewall

# =============================================================================
echo "[9/10] Applying sysctl & reloading services..."
# =============================================================================
for iface in all default lo "$AWG_IFACE" utun; do
    sysctl -w net.ipv4.conf.$iface.accept_local=1 >/dev/null 2>&1 || true
    sysctl -w net.ipv4.conf.$iface.rp_filter=0 >/dev/null 2>&1 || true
done

touch /etc/sysctl.conf
sed -i '/# BEGIN MIHOMO_SYSCTL/,/# END MIHOMO_SYSCTL/d' /etc/sysctl.conf
cat >> /etc/sysctl.conf << SYSCTL
# BEGIN MIHOMO_SYSCTL
net.ipv4.conf.all.accept_local=1
net.ipv4.conf.default.accept_local=1
net.ipv4.conf.lo.accept_local=1
net.ipv4.conf.$AWG_IFACE.accept_local=1
net.ipv4.conf.utun.accept_local=1
net.ipv4.conf.all.rp_filter=0
net.ipv4.conf.default.rp_filter=0
net.ipv4.conf.lo.rp_filter=0
net.ipv4.conf.$AWG_IFACE.rp_filter=0
net.ipv4.conf.utun.rp_filter=0
# END MIHOMO_SYSCTL
SYSCTL

timeout 30 /etc/init.d/network reload || true
sleep 3
timeout 40 /etc/init.d/firewall reload || true
sleep 3
ip link set up dev utun 2>/dev/null || true
ifup utun 2>/dev/null || true
sleep 2

# =============================================================================
echo "[10/10] WebUI, persistence & self-check..."
# =============================================================================
rm -rf "$MIHOMO_DIR/ui" && mkdir -p "$MIHOMO_DIR/ui"
UI_URL="https://github.com/MetaCubeX/metacubexd/releases/latest/download/compressed-dist.tgz"
if curl -fL --max-time 40 "$UI_URL" -o /tmp/ui.tgz 2>/dev/null || \
   curl -fL -x http://127.0.0.1:7890 --max-time 40 "$UI_URL" -o /tmp/ui.tgz 2>/dev/null; then
    tar -xzf /tmp/ui.tgz -C "$MIHOMO_DIR/ui" && rm -f /tmp/ui.tgz
    find "$MIHOMO_DIR/ui" -type f -name "*.js" -exec sed -i "s|127\.0\.0\.1|${LAN_IP}|g" {} + 2>/dev/null
    /etc/init.d/mihomo restart
    sleep 3
    echo "  WebUI: http://${LAN_IP}:9090/ui/"
else
    rm -f /tmp/ui.tgz; echo "  WebUI: FAILED to download"
fi

touch /etc/sysupgrade.conf
for item in /etc/mihomo /etc/amnezia /etc/sysctl.conf /etc/init.d/amneziawg /etc/init.d/mihomo; do
    grep -qxF "$item" /etc/sysupgrade.conf 2>/dev/null || echo "$item" >> /etc/sysupgrade.conf
done

echo ""
echo "=== Self-check ==="
echo "  kmod amneziawg: $(lsmod | grep -q amneziawg && echo LOADED || echo NOT)"
echo "  $AWG_IFACE:     $(ip link show $AWG_IFACE 2>/dev/null | grep -q UP && echo UP || echo DOWN)"
echo "  mihomo:         $(pgrep -f '/usr/bin/mihomo' >/dev/null && echo RUNNING || echo DOWN)"
echo "  utun:           $(ip link show utun 2>/dev/null | grep -q UP && echo UP || echo DOWN)"
echo "  table 200:      $(ip route show table 200 | head -2 | tr '\n' ' ')"
echo "  rule 50:        $(ip rule show | grep '50:' | head -1)"
PROXY_IP=$(timeout 15 curl -x http://127.0.0.1:7890 -4 -s https://api.ipify.org 2>/dev/null || echo "TIMEOUT")
echo "  proxy IP:       $PROXY_IP"

echo ""
echo "============================================================"
echo "  SETUP COMPLETE (v7.0, kernel AWG + native Mihomo)"
echo "============================================================"
echo "  WebUI:   http://${LAN_IP}:9090/ui/"
echo "  Test:    curl -x http://127.0.0.1:7890 https://api.ipify.org"
echo "  Service: /etc/init.d/amneziawg {start|stop|restart|status}"
echo "           /etc/init.d/mihomo     {start|stop|restart|status}"
echo "  Manual profile: $AWG_DIR/client-router.conf"
echo "============================================================"
