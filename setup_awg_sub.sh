#!/bin/sh
# =============================================================================
# setup_native_awg.sh v9.2
# AmneziaWG (netifd proto) + native Mihomo, GL-MT6000 (OpenWrt 21.02)
#
# Изменения vs v9.1:
#   - Подсеть AWG вынесена в переменные вверху файла (AWG_SRV_IP / AWG_CLI_IP).
#   - Дефолт: 10.66.0.0/24 (штатный WG GL.iNet уже занял 10.1.0.0/24).
#   - Переопределение из окружения:
#       AWG_SRV_IP=10.77.0.1 AWG_CLI_IP=10.77.0.2 sh $0 "URL" --auto
#   - LAN-маршрут в table 200 (mihomo_rt_lan), как в v9.1.
# =============================================================================

SUB_URL="$1"
AUTO_MODE="$2"

# --- Подсеть AWG (измените здесь, если нужно) --------------------------------
AWG_SRV_IP="${AWG_SRV_IP:-10.66.0.1}"       # IP сервера awg0
AWG_CLI_IP="${AWG_CLI_IP:-10.66.0.2}"       # IP клиента (телефон/mihomo)
AWG_SRV_CIDR="${AWG_SRV_CIDR:-${AWG_SRV_IP}/24}"
AWG_CLI_CIDR="${AWG_CLI_CIDR:-${AWG_CLI_IP}/32}"
# -----------------------------------------------------------------------------

MIHOMO_DIR="/etc/mihomo"
AWG_DIR="/etc/amnezia"
AWG_IFACE="awg0"
WGS_PORT="${WGS_PORT:-51821}"

AWG_JC=3; AWG_JMIN=50; AWG_JMAX=1000
AWG_S1=75; AWG_S2=75
AWG_H1=1234567891; AWG_H2=1234567892; AWG_H3=1234567893; AWG_H4=1234567894

[ -z "$SUB_URL" ] && { echo "Usage: sh $0 \"<SUB_URL>\" [--auto]"; exit 1; }

pause_step() {
    [ "$AUTO_MODE" = "--auto" ] && return 0
    printf "\n>>> [PAUSE] %s (Enter=continue, q=abort): " "$1"
    read -r a; case "$a" in q|Q) echo "Aborted."; exit 0 ;; esac
}

# =============================================================================
echo "[1/10] Dependencies & cleanup of previous installs..."
# =============================================================================
opkg update >/dev/null 2>&1
opkg install curl ca-bundle coreutils-nohup kmod-tun jq >/dev/null 2>&1

opkg list-installed | grep -q kmod-amneziawg || { echo "ERROR: kmod-amneziawg not installed"; exit 1; }
[ -f /lib/netifd/proto/amneziawg.sh ] || { echo "ERROR: /lib/netifd/proto/amneziawg.sh missing"; exit 1; }

AWG_BIN=$(command -v awg || command -v wg)
[ -z "$AWG_BIN" ] && { echo "ERROR: awg/wg binary not found"; exit 1; }
echo "  awg:      $AWG_BIN"
echo "  proto:    /lib/netifd/proto/amneziawg.sh"

modprobe amneziawg 2>/dev/null || true
sleep 1
lsmod | grep -q amneziawg && echo "  module:   loaded" || echo "  module:   WARN not loaded"

if [ -f /etc/init.d/amneziawg ]; then
    /etc/init.d/amneziawg stop  2>/dev/null
    /etc/init.d/amneziawg disable 2>/dev/null
    rm -f /etc/init.d/amneziawg
    echo "  removed:  /etc/init.d/amneziawg (конфликтовал с netifd)"
fi

LAN_IP=$(uci -q get network.lan.ipaddr || echo "192.168.8.1")
WAN_IFACE=$(ip route show default | awk '/default/ {print $5; exit}')
[ -z "$WAN_IFACE" ] && WAN_IFACE=$(uci -q get network.wan.device || echo "pppoe-wan")
echo "  LAN IP:   $LAN_IP"
echo "  WAN iface:$WAN_IFACE"
echo "  AWG srv:  $AWG_SRV_CIDR  (клиент $AWG_CLI_CIDR)"

if netstat -lnup 2>/dev/null | grep -q ":${WGS_PORT}\b"; then
    echo "ERROR: порт ${WGS_PORT}/udp уже занят:"
    netstat -lnup | grep ":${WGS_PORT}\b"
    echo "Задайте другой: WGS_PORT=51830 sh $0 ..."
    exit 1
fi
echo "  port:     ${WGS_PORT}/udp free"

# =============================================================================
echo "[2/10] Preparing directories..."
# =============================================================================
mkdir -p "$MIHOMO_DIR" "$AWG_DIR" /etc/hotplug.d/iface

# =============================================================================
echo "[3/10] Generating keys & reference awg0.conf..."
# =============================================================================
SRV_PRIV=$(timeout 10 $AWG_BIN genkey)
SRV_PUB=$(echo "$SRV_PRIV" | timeout 10 $AWG_BIN pubkey)
CLI_PRIV=$(timeout 10 $AWG_BIN genkey)
CLI_PUB=$(echo "$CLI_PRIV" | timeout 10 $AWG_BIN pubkey)

cat > "$AWG_DIR/awg0.conf" << EOF
[Interface]
PrivateKey = $SRV_PRIV
Address = $AWG_SRV_CIDR
ListenPort = $WGS_PORT
Jc = $AWG_JC
Jmin = $AWG_JMIN
Jmax = $AWG_JMAX
S1 = $AWG_S1
S2 = $AWG_S2
H1 = $AWG_H1
H2 = $AWG_H2
H3 = $AWG_H3
H4 = $AWG_H4

[Peer]
PublicKey = $CLI_PUB
AllowedIPs = $AWG_CLI_CIDR
PersistentKeepalive = 25
EOF
echo "  reference: $AWG_DIR/awg0.conf (srv $AWG_SRV_CIDR, cli $AWG_CLI_CIDR)"

# =============================================================================
echo "[4/10] Bringing up awg0 via netifd (proto 'amneziawg')..."
# =============================================================================
ifdown "$AWG_IFACE" 2>/dev/null || true
ip link delete dev "$AWG_IFACE" 2>/dev/null || true
sleep 1

uci -q delete network.awg0
uci -q delete network.awg0_client

uci set network.awg0='interface'
uci set network.awg0.proto='amneziawg'
uci set network.awg0.private_key="$SRV_PRIV"
uci set network.awg0.listen_port="$WGS_PORT"
uci set network.awg0.addresses="$AWG_SRV_CIDR"
uci set network.awg0.awg_jc="$AWG_JC"
uci set network.awg0.awg_jmin="$AWG_JMIN"
uci set network.awg0.awg_jmax="$AWG_JMAX"
uci set network.awg0.awg_s1="$AWG_S1"
uci set network.awg0.awg_s2="$AWG_S2"
uci set network.awg0.awg_h1="$AWG_H1"
uci set network.awg0.awg_h2="$AWG_H2"
uci set network.awg0.awg_h3="$AWG_H3"
uci set network.awg0.awg_h4="$AWG_H4"

uci set network.awg0_client='amneziawg_awg0'
uci set network.awg0_client.public_key="$CLI_PUB"
uci set network.awg0_client.allowed_ips="$AWG_CLI_CIDR"
uci set network.awg0_client.persistent_keepalive='25'
uci set network.awg0_client.route_allowed_ips='1'

uci commit network
ifup "$AWG_IFACE"
sleep 3

if ! awg show "$AWG_IFACE" 2>/dev/null | grep -qF "$AWG_CLI_IP"; then
    echo "  ERROR: peer $AWG_CLI_IP not registered"
    awg show "$AWG_IFACE"
    exit 1
fi
echo "  $AWG_IFACE: UP (peer $AWG_CLI_CIDR)"
pause_step "awg0 up"

# =============================================================================
echo "[5/10] UI profile + phone.conf generation..."
# =============================================================================
uci -q delete wireguard.group_9901
uci -q delete wireguard.peer_9901

uci set wireguard.group_9901='groups'
uci set wireguard.group_9901.group_type='2'
uci set wireguard.group_9901.auth_type='0'
uci set wireguard.group_9901.group_name='AWG Clients'

uci set wireguard.peer_9901='peers'
uci set wireguard.peer_9901.group_id='9901'
uci set wireguard.peer_9901.name='phone'
uci set wireguard.peer_9901.address_v4="$AWG_CLI_CIDR"
uci set wireguard.peer_9901.private_key="$CLI_PRIV"
uci set wireguard.peer_9901.public_key="$SRV_PUB"
uci set wireguard.peer_9901.end_point="${LAN_IP}:${WGS_PORT}"
uci set wireguard.peer_9901.allowed_ips='0.0.0.0/0'
uci set wireguard.peer_9901.dns='1.1.1.1'
uci set wireguard.peer_9901.mtu='1340'
uci set wireguard.peer_9901.persistent_keepalive='25'
uci set wireguard.peer_9901.presharedkey_enable='0'
uci set wireguard.peer_9901.local_access='0'
uci set wireguard.peer_9901.masq='1'
uci set wireguard.peer_9901.type='1'
uci set wireguard.peer_9901.jc="$AWG_JC"
uci set wireguard.peer_9901.jmin="$AWG_JMIN"
uci set wireguard.peer_9901.jmax="$AWG_JMAX"
uci set wireguard.peer_9901.s1="$AWG_S1"
uci set wireguard.peer_9901.s2="$AWG_S2"
uci set wireguard.peer_9901.h1="$AWG_H1"
uci set wireguard.peer_9901.h2="$AWG_H2"
uci set wireguard.peer_9901.h3="$AWG_H3"
uci set wireguard.peer_9901.h4="$AWG_H4"
for p in s3 s4 i1 i2 i3 i4 i5; do uci -q delete "wireguard.peer_9901.$p"; done
uci commit wireguard
echo "  UI profile 'phone' → Address $AWG_CLI_CIDR, Endpoint ${LAN_IP}:${WGS_PORT}"

cat > "$AWG_DIR/phone.conf" << PHONE
[Interface]
Address = $AWG_CLI_CIDR
PrivateKey = $CLI_PRIV
DNS = 1.1.1.1
MTU = 1340
Jc = $AWG_JC
Jmin = $AWG_JMIN
Jmax = $AWG_JMAX
S1 = $AWG_S1
S2 = $AWG_S2
H1 = $AWG_H1
H2 = $AWG_H2
H3 = $AWG_H3
H4 = $AWG_H4

[Peer]
AllowedIPs = 0.0.0.0/0
Endpoint = ${LAN_IP}:${WGS_PORT}
PersistentKeepalive = 25
PublicKey = $SRV_PUB
PHONE
chmod 600 "$AWG_DIR/phone.conf"

WAN_IP_TMP=$(ip -4 addr show "$WAN_IFACE" 2>/dev/null | awk '/inet /{print $2; exit}' | cut -d/ -f1)
sed "s|^Endpoint = .*|Endpoint = ${WAN_IP_TMP:-<ВНЕШНИЙ_IP_ИЛИ_DDNS>}:${WGS_PORT}|" \
    "$AWG_DIR/phone.conf" > "$AWG_DIR/phone-wan.conf"
chmod 600 "$AWG_DIR/phone-wan.conf"

echo "  phone.conf:     ${LAN_IP}:${WGS_PORT}"
case "$WAN_IP_TMP" in
    10.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*|192.168.*|100.6[4-9].*|100.[7-9][0-9].*|100.1[01][0-9].*|100.12[0-7].*)
        echo "  phone-wan.conf: $WAN_IP_TMP (WARN: приватный/CGNAT — снаружи не пустит)" ;;
    "") echo "  phone-wan.conf: <ВНЕШНИЙ_IP_ИЛИ_DDNS> (WARN: WAN IP не определён)" ;;
    *)  echo "  phone-wan.conf: $WAN_IP_TMP:${WGS_PORT}" ;;
esac
pause_step "UI + phone.conf ready"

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
    tolerance: 100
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
echo "  config.yaml: written"

# =============================================================================
echo "[7/10] Mihomo binary + init.d + hotplug..."
# =============================================================================
if [ ! -x /usr/bin/mihomo ]; then
    MIHOMO_VER="v1.19.0"
    MIHOMO_URL="https://github.com/MetaCubeX/mihomo/releases/download/${MIHOMO_VER}/mihomo-linux-arm64-${MIHOMO_VER}.gz"
    echo "  Downloading Mihomo ${MIHOMO_VER}..."
    curl -fL --max-time 90 "$MIHOMO_URL" -o /tmp/mihomo.gz || { echo "ERROR: mihomo download failed"; exit 1; }
    gunzip -f /tmp/mihomo.gz && chmod +x /tmp/mihomo && mv /tmp/mihomo /usr/bin/mihomo
fi
echo "  /usr/bin/mihomo: present"

cat > /etc/init.d/mihomo << 'INIT'
#!/bin/sh /etc/rc.common
USE_PROCD=1
START=99
STOP=01

start_service() {
    [ ! -c /dev/net/tun ] && { mkdir -p /dev/net; mknod /dev/net/tun c 10 200; chmod 600 /dev/net/tun; }
    ip rule add iif awg0 lookup 200 priority 50 2>/dev/null || true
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

cat > /etc/hotplug.d/iface/50-awg0-rule << 'HOTPLUG'
#!/bin/sh
[ "$INTERFACE" = "awg0" ] || exit 0
case "$ACTION" in
    ifup)   ip rule add iif awg0 lookup 200 priority 50 2>/dev/null || true ;;
    ifdown) ip rule del iif awg0 lookup 200 priority 50 2>/dev/null || true ;;
esac
HOTPLUG
chmod +x /etc/hotplug.d/iface/50-awg0-rule
echo "  hotplug:  /etc/hotplug.d/iface/50-awg0-rule"

# =============================================================================
echo "[8/10] Routing & firewall..."
# =============================================================================
LAN_PREFIX=$(echo "$LAN_IP" | awk -F. '{print $1"."$2"."$3}')
LAN_SUBNET="${LAN_PREFIX}.0/24"
echo "  LAN subnet: $LAN_SUBNET"

for s in mihomo_rule_iif mihomo_rt_peer_main mihomo_rt_peer_200 mihomo_rt_peer_205 mihomo_rt_utun mihomo_rt_lan utun; do
    uci -q delete "network.$s"
done

uci set network.utun='interface'
uci set network.utun.proto='none'
uci set network.utun.device='utun'
uci set network.utun.auto='0'

uci set network.mihomo_rt_peer_main='route'
uci set network.mihomo_rt_peer_main.interface="$AWG_IFACE"
uci set network.mihomo_rt_peer_main.target="$AWG_CLI_CIDR"

uci set network.mihomo_rt_peer_200='route'
uci set network.mihomo_rt_peer_200.interface="$AWG_IFACE"
uci set network.mihomo_rt_peer_200.target="$AWG_CLI_CIDR"
uci set network.mihomo_rt_peer_200.table='200'

uci set network.mihomo_rt_utun='route'
uci set network.mihomo_rt_utun.interface='utun'
uci set network.mihomo_rt_utun.target='0.0.0.0/0'
uci set network.mihomo_rt_utun.table='200'

uci set network.mihomo_rt_lan='route'
uci set network.mihomo_rt_lan.interface='lan'
uci set network.mihomo_rt_lan.target="$LAN_SUBNET"
uci set network.mihomo_rt_lan.table='200'

uci commit network

for s in awg0 utun mihomo_fwd_wan mihomo_fwd_utun mihomo_fwd_ret mihomo_dns_udp mihomo_dns_tcp mihomo_lan_access; do
    uci -q delete "firewall.$s"
done

while uci show firewall | grep -q "\.name='Allow-AWG-WAN'"; do
    N=$(uci show firewall | grep -oE "firewall\.@rule\[[0-9]+\]\.name='Allow-AWG-WAN'" | head -1 | grep -oE '\[[0-9]+\]' | tr -d '[]')
    [ -z "$N" ] && break
    uci -q delete "firewall.@rule[$N]"
done

uci set firewall.awg0='zone'
uci set firewall.awg0.name='awg0'
uci set firewall.awg0.network='awg0'
uci set firewall.awg0.input='ACCEPT'
uci set firewall.awg0.output='ACCEPT'
uci set firewall.awg0.forward='ACCEPT'
uci set firewall.awg0.masq='1'
uci set firewall.awg0.mtu_fix='1'

uci set firewall.utun='zone'
uci set firewall.utun.name='utun'
uci set firewall.utun.network='utun'
uci set firewall.utun.input='ACCEPT'
uci set firewall.utun.output='ACCEPT'
uci set firewall.utun.forward='ACCEPT'
uci set firewall.utun.masq='1'
uci set firewall.utun.mtu_fix='1'

uci set firewall.mihomo_fwd_wan='forwarding'
uci set firewall.mihomo_fwd_wan.src='awg0'
uci set firewall.mihomo_fwd_wan.dest='wan'

uci set firewall.mihomo_fwd_utun='forwarding'
uci set firewall.mihomo_fwd_utun.src='awg0'
uci set firewall.mihomo_fwd_utun.dest='utun'

uci set firewall.mihomo_fwd_ret='forwarding'
uci set firewall.mihomo_fwd_ret.src='utun'
uci set firewall.mihomo_fwd_ret.dest='awg0'

for proto in udp tcp; do
    uci set "firewall.mihomo_dns_${proto}=redirect"
    uci set "firewall.mihomo_dns_${proto}.name=mihomo_dns_${proto}"
    uci set "firewall.mihomo_dns_${proto}.src=awg0"
    uci set "firewall.mihomo_dns_${proto}.proto=${proto}"
    uci set "firewall.mihomo_dns_${proto}.src_dport=53"
    uci set "firewall.mihomo_dns_${proto}.dest_ip=127.0.0.1"
    uci set "firewall.mihomo_dns_${proto}.dest_port=1053"
    uci set "firewall.mihomo_dns_${proto}.target=DNAT"
    uci set "firewall.mihomo_dns_${proto}.family=ipv4"
done

uci set firewall.mihomo_lan_access='rule'
uci set firewall.mihomo_lan_access.name='Allow-Mihomo-LAN'
uci set firewall.mihomo_lan_access.src='lan'
uci set firewall.mihomo_lan_access.proto='tcp udp'
uci set firewall.mihomo_lan_access.dest_port='7890 9090 1053'
uci set firewall.mihomo_lan_access.target='ACCEPT'

uci add firewall rule >/dev/null
uci set firewall.@rule[-1].name='Allow-AWG-WAN'
uci set firewall.@rule[-1].src='wan'
uci set firewall.@rule[-1].proto='udp'
uci set firewall.@rule[-1].dest_port="$WGS_PORT"
uci set firewall.@rule[-1].target='ACCEPT'
uci set firewall.@rule[-1].enabled='1'

uci commit firewall

# =============================================================================
echo "[9/10] sysctl & reload..."
# =============================================================================
for i in awg0 utun; do
    sysctl -w net.ipv4.conf.$i.accept_local=1 >/dev/null 2>&1 || true
    sysctl -w net.ipv4.conf.$i.rp_filter=0     >/dev/null 2>&1 || true
done

touch /etc/sysctl.conf
sed -i '/# BEGIN MIHOMO_SYSCTL/,/# END MIHOMO_SYSCTL/d' /etc/sysctl.conf
cat >> /etc/sysctl.conf << SYSCTL
# BEGIN MIHOMO_SYSCTL
net.ipv4.conf.awg0.accept_local=1
net.ipv4.conf.awg0.rp_filter=0
net.ipv4.conf.utun.accept_local=1
net.ipv4.conf.utun.rp_filter=0
# END MIHOMO_SYSCTL
SYSCTL

timeout 30 /etc/init.d/network reload   || true
sleep 3
timeout 40 /etc/init.d/firewall reload  || true
sleep 3

ip link set up dev utun 2>/dev/null || true
ip rule add iif awg0 lookup 200 priority 50 2>/dev/null || true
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
sed -i '\#^/etc/init.d/amneziawg$#d' /etc/sysupgrade.conf
for item in /etc/mihomo /etc/amnezia /etc/sysctl.conf /etc/init.d/mihomo /etc/hotplug.d/iface/50-awg0-rule; do
    grep -qxF "$item" /etc/sysupgrade.conf 2>/dev/null || echo "$item" >> /etc/sysupgrade.conf
done

echo ""
echo "=== Self-check ==="
echo "  AWG subnet:     srv=$AWG_SRV_CIDR  cli=$AWG_CLI_CIDR"
echo "  kmod amneziawg: $(lsmod | grep -q amneziawg && echo LOADED || echo NOT)"
echo "  $AWG_IFACE:      $(ip link show $AWG_IFACE 2>/dev/null | grep -q UP && echo UP || echo DOWN)"
echo "  listen port:    $(awg show $AWG_IFACE 2>/dev/null | awk '/listening port:/{print $3}')"
echo "  peer:           $(awg show $AWG_IFACE 2>/dev/null | grep -c '^peer:') peer(s)"
echo "  handshake:      $(awg show $AWG_IFACE 2>/dev/null | grep -c 'latest handshake')"
echo "  mihomo:         $(pgrep -f '/usr/bin/mihomo' >/dev/null && echo RUNNING || echo DOWN)"
echo "  utun:           $(ip link show utun 2>/dev/null | grep -q UP && echo UP || echo DOWN)"
echo "  rule 50:        $(ip rule show | grep '50:' | head -1)"
echo "  Allow-AWG-WAN:  $(uci show firewall | grep -c "name='Allow-AWG-WAN'") rule(s)"
echo ""
echo "  --- table 200 ---"
ip route show table 200 | sed 's/^/    /'
echo ""
echo "  --- LAN-route check ---"
if ip route show table 200 | grep -q "dev br-lan"; then
    echo "    LAN route: OK ($(ip route show table 200 | awk '/br-lan/{print $1}' | head -1))"
else
    echo "    LAN route: MISSING (проверьте network.mihomo_rt_lan и /etc/init.d/network reload)"
fi
echo ""
PROXY_IP=$(timeout 15 curl -x http://127.0.0.1:7890 -4 -s https://api.ipify.org 2>/dev/null || echo "TIMEOUT")
echo "  proxy IP:       $PROXY_IP"

echo ""
echo "============================================================"
echo "  SETUP COMPLETE (v9.2)"
echo "============================================================"
echo "  WebUI:          http://${LAN_IP}:9090/ui/"
echo "  Proxy test:     curl -x http://127.0.0.1:7890 https://api.ipify.org"
echo "  AWG subnet:     srv $AWG_SRV_CIDR, cli $AWG_CLI_CIDR"
echo "  Phone (LAN):    $AWG_DIR/phone.conf      → ${LAN_IP}:${WGS_PORT}"
echo "  Phone (WAN):    $AWG_DIR/phone-wan.conf  → ${WAN_IP_TMP:-<WAN>}:${WGS_PORT}"
echo "  LAN via AWG:    ${LAN_SUBNET} → br-lan (table 200)"
echo "  Services:       /etc/init.d/mihomo {start|stop|restart}"
echo "                  awg show awg0"
echo "  UI profile:     VPN → WireGuard Client → phone"
echo "============================================================"
