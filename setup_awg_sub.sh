#!/bin/sh
# =============================================================================
# setup_native_awg.sh v9.3
# AmneziaWG (netifd proto) + native Mihomo, GL-MT6000 (OpenWrt 21.02)
#
# Изменения vs v9.2:
#   - Проверка пакетов AWG: если чего-то нет — предложение установить
#     через amneziawg-install.sh (--auto: ставит сам, без вопросов).
#   - Умный выбор порта: если 51821 занят, перебирает 51830/51840/51850/51900.
#     В --auto берёт первый свободный; в интерактиве спрашивает.
#   - Перед выбором порта пытается освободить «висящий» awg0 от старого запуска.
#   - Убран шум «Interface awg0 not found» (2>/dev/null на ifdown).
# =============================================================================

SUB_URL="$1"
AUTO_MODE="$2"

# --- Подсеть AWG (измените здесь, если нужно) --------------------------------
AWG_SRV_IP="${AWG_SRV_IP:-10.66.0.1}"
AWG_CLI_IP="${AWG_CLI_IP:-10.66.0.2}"
AWG_SRV_CIDR="${AWG_SRV_CIDR:-${AWG_SRV_IP}/32}"
AWG_CLI_CIDR="${AWG_CLI_CIDR:-${AWG_CLI_IP}/32}"
# -----------------------------------------------------------------------------

MIHOMO_DIR="/etc/mihomo"
AWG_DIR="/etc/amnezia"
AWG_IFACE="awg0"
WGS_PORT="${WGS_PORT:-51821}"
WGS_PORT_CANDIDATES="51821 51830 51840 51850 51900 51910"

AWG_JC=3; AWG_JMIN=50; AWG_JMAX=1000
AWG_S1=75; AWG_S2=75
AWG_H1=1234567891; AWG_H2=1234567892; AWG_H3=1234567893; AWG_H4=1234567894

[ -z "$SUB_URL" ] && { echo "Usage: sh $0 \"<SUB_URL>\" [--auto]"; exit 1; }

pause_step() {
    [ "$AUTO_MODE" = "--auto" ] && return 0
    printf "\n>>> [PAUSE] %s (Enter=continue, q=abort): " "$1"
    read -r a; case "$a" in q|Q) echo "Aborted."; exit 0 ;; esac
}

ask_yes_no() {
    # $1 = вопрос. Возврат 0 (yes) / 1 (no). В --auto всегда yes.
    [ "$AUTO_MODE" = "--auto" ] && return 0
    printf "%s [Y/n]: " "$1"
    read -r a
    case "$a" in n|N|no|NO|н|Н) return 1 ;; *) return 0 ;; esac
}

port_busy() {
    netstat -lnup 2>/dev/null | grep -q ":$1\b"
}

# =============================================================================
echo "[1/12] Dependencies & cleanup of previous installs..."
# =============================================================================
opkg update >/dev/null 2>&1
opkg install curl ca-bundle coreutils-nohup kmod-tun jq >/dev/null 2>&1

# --- Проверка пакетов AWG ---------------------------------------------------
AWG_MISSING=0
opkg list-installed 2>/dev/null | grep -q kmod-amneziawg || AWG_MISSING=1
opkg list-installed 2>/dev/null | grep -q amneziawg-tools || AWG_MISSING=1
[ -f /lib/netifd/proto/amneziawg.sh ] || AWG_MISSING=1
command -v awg >/dev/null 2>&1 || AWG_MISSING=1

if [ "$AWG_MISSING" = "1" ]; then
    echo "  WARN: не все компоненты AmneziaWG установлены"
    opkg list-installed 2>/dev/null | grep -q kmod-amneziawg || echo "        - kmod-amneziawg: MISSING"
    opkg list-installed 2>/dev/null | grep -q amneziawg-tools || echo "        - amneziawg-tools: MISSING"
    [ -f /lib/netifd/proto/amneziawg.sh ] || echo "        - /lib/netifd/proto/amneziawg.sh: MISSING"
    command -v awg >/dev/null 2>&1 || echo "        - /usr/bin/awg: MISSING"

    if ask_yes_no "Установить AmneziaWG через amneziawg-install.sh?"; then
        echo "  Installing AmneziaWG via community script..."
        if ! wget -qO- https://raw.githubusercontent.com/Slava-Shchipunov/awg-openwrt/refs/heads/master/amneziawg-install.sh | sh; then
            echo "  WARN: amneziawg-install.sh завершился с ошибкой — проверьте вручную"
        fi
        # повторная проверка
        opkg list-installed 2>/dev/null | grep -q kmod-amneziawg || { echo "ERROR: kmod-amneziawg так и не установился"; exit 1; }
        command -v awg >/dev/null 2>&1 || { echo "ERROR: /usr/bin/awg так и не появился"; exit 1; }
        [ -f /lib/netifd/proto/amneziawg.sh ] || { echo "ERROR: proto amneziawg не появился"; exit 1; }
        echo "  AmneziaWG установлен"
    else
        echo "ERROR: AmneziaWG не установлен — установите вручную и перезапустите скрипт"
        exit 1
    fi
fi

AWG_BIN=$(command -v awg || command -v wg)
[ -z "$AWG_BIN" ] && { echo "ERROR: awg/wg binary not found"; exit 1; }
echo "  awg:      $AWG_BIN"
echo "  proto:    /lib/netifd/proto/amneziawg.sh"
echo "  kmod:     $(opkg list-installed | grep -E '^kmod-amneziawg' | awk '{print $3}')"
echo "  tools:    $(opkg list-installed | grep -E '^amneziawg-tools' | awk '{print $3}')"

modprobe amneziawg 2>/dev/null || true
sleep 1
lsmod | grep -q amneziawg && echo "  module:   loaded" || echo "  module:   WARN not loaded"

if [ -f /etc/init.d/amneziawg ]; then
    /etc/init.d/amneziawg stop    2>/dev/null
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

# --- Проверка и выбор порта -------------------------------------------------
# Сначала попытаемся освободить «висящий» awg0 от предыдущего запуска
if port_busy "$WGS_PORT" && ip link show "$AWG_IFACE" >/dev/null 2>&1; then
    echo "  port $WGS_PORT/udp занят, но обнаружен $AWG_IFACE — пробую освободить..."
    ifdown "$AWG_IFACE" 2>/dev/null
    ip link delete dev "$AWG_IFACE" 2>/dev/null
    sleep 2
fi

if port_busy "$WGS_PORT"; then
    echo "  WARN: порт ${WGS_PORT}/udp занят (не нашим awg0):"
    netstat -lnup 2>/dev/null | grep ":${WGS_PORT}\b" | sed 's/^/        /'
    if [ -n "$WGS_PORT" ] && [ "${WGS_PORT}" != "" ] && [ "$WGS_PORT_OVERRIDE" = "1" ]; then
        echo "ERROR: WGS_PORT=$WGS_PORT задан явно и занят. Выберите другой."
        exit 1
    fi

    # Ищем альтернативу
    NEW_PORT=""
    for p in $WGS_PORT_CANDIDATES; do
        [ "$p" = "$WGS_PORT" ] && continue
        if ! port_busy "$p"; then
            NEW_PORT="$p"
            break
        fi
    done

    if [ -z "$NEW_PORT" ]; then
        echo "ERROR: все кандидаты заняты ($WGS_PORT_CANDIDATES). Освободите один вручную."
        exit 1
    fi

    if [ "$AUTO_MODE" = "--auto" ]; then
        WGS_PORT="$NEW_PORT"
        echo "  auto: выбран свободный порт ${WGS_PORT}/udp"
    else
        echo "  Свободные кандидаты: $WGS_PORT_CANDIDATES"
        printf "  Введите порт [%s]: " "$NEW_PORT"
        read -r USER_PORT
        [ -n "$USER_PORT" ] && NEW_PORT="$USER_PORT"
        if port_busy "$NEW_PORT"; then
            echo "ERROR: порт $NEW_PORT тоже занят"; exit 1
        fi
        WGS_PORT="$NEW_PORT"
        echo "  выбран порт ${WGS_PORT}/udp"
    fi
fi
echo "  port:     ${WGS_PORT}/udp free"

# =============================================================================
echo "[2/12] Preparing directories..."
# =============================================================================
mkdir -p "$MIHOMO_DIR" "$AWG_DIR" /etc/hotplug.d/iface

# =============================================================================
echo "[3/12] Generating keys & reference awg0.conf..."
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
echo "  reference: $AWG_DIR/awg0.conf (srv $AWG_SRV_CIDR, cli $AWG_CLI_CIDR, port $WGS_PORT)"

# =============================================================================
echo "[4/12] Bringing up awg0 via netifd (proto 'amneziawg')..."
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
ACTUAL_PORT=$(awg show "$AWG_IFACE" 2>/dev/null | awk '/listening port:/{print $3}')
if [ "$ACTUAL_PORT" != "$WGS_PORT" ]; then
    echo "  WARN: awg0 слушает на $ACTUAL_PORT, ожидался $WGS_PORT"
    WGS_PORT="$ACTUAL_PORT"
fi
echo "  $AWG_IFACE: UP (peer $AWG_CLI_CIDR, port $WGS_PORT)"
pause_step "awg0 up"

# =============================================================================
echo "[5/12] UI profile + phone.conf generation..."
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
echo "[6/12] Writing Mihomo config.yaml..."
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
echo "[7/12] Mihomo binary + init.d + hotplug..."
# =============================================================================
if [ ! -x /usr/bin/mihomo ]; then
    MIHOMO_VER="v1.19.0"
    MIHOMO_URL="https://github.com/MetaCubeX/mihomo/releases/download/${MIHOMO_VER}/mihomo-linux-arm64-${MIHOMO_VER}.gz"
    echo "  Downloading Mihomo ${MIHOMO_VER}..."
    curl -fL --max-time 90 "$MIHOMO_URL" -o /tmp/mihomo.gz || { echo "ERROR: mihomo download failed"; exit 1; }
    gunzip -f /tmp/mihomo.gz && chmod +x /tmp/mihomo && mv /tmp/mihomo /usr/bin/mihomo
fi
echo "  /usr/bin/mihomo: $(/usr/bin/mihomo -v 2>/dev/null | head -1)"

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
echo "[8/12] Routing & firewall..."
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
echo "[9/12] sysctl & reload..."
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
echo "[10/12] WebUI..."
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

# =============================================================================
echo "[11/12] Persistence..."
# =============================================================================
touch /etc/sysupgrade.conf
sed -i '\#^/etc/init.d/amneziawg$#d' /etc/sysupgrade.conf
for item in /etc/mihomo /etc/amnezia /etc/sysctl.conf /etc/init.d/mihomo /etc/hotplug.d/iface/50-awg0-rule; do
    grep -qxF "$item" /etc/sysupgrade.conf 2>/dev/null || echo "$item" >> /etc/sysupgrade.conf
done
echo "  sysupgrade.conf updated"

# =============================================================================
echo "[12/12] Self-check..."
# =============================================================================
echo ""
echo "=== Self-check ==="
echo "  AWG subnet:     srv=$AWG_SRV_CIDR  cli=$AWG_CLI_CIDR"
echo "  kmod amneziawg: $(lsmod | grep -q amneziawg && echo LOADED || echo NOT)"
echo "  $AWG_IFACE:      $(ip link show $AWG_IFACE 2>/dev/null | grep -q UP && echo UP || echo DOWN)"
echo "  listen port:    $(awg show $AWG_IFACE 2>/dev/null | awk '/listening port:/{print $3}') (запрошен $WGS_PORT)"
echo "  peer:           $(awg show $AWG_IFACE 2>/dev/null | grep -c '^peer:') peer(s)"
echo "  handshake:      $(awg show $AWG_IFACE 2>/dev/null | grep -c 'latest handshake')"
echo "  mihomo:         $(pgrep -f '/usr/bin/mihomo' >/dev/null && echo RUNNING || echo DOWN)"
echo "  utun:           $(ip link show utun 2>/dev/null | grep -q UP && echo UP || echo DOWN)"
echo "  rule 50:        $(ip rule show | grep '50:' | head -1)"
echo "  Allow-AWG-WAN:  $(uci show firewall | grep -c "name='Allow-AWG-WAN'") rule(s), dest_port=$(uci show firewall | awk -F"'" '/Allow-AWG-WAN/{getline; if($0~/dest_port/)print $2}')"
echo ""
echo "  --- table 200 ---"
ip route show table 200 | sed 's/^/    /'
echo ""
echo "  --- LAN-route check ---"
if ip route show table 200 | grep -q "dev br-lan"; then
    echo "    LAN route: OK ($(ip route show table 200 | awk '/br-lan/{print $1}' | head -1))"
else
    echo "    LAN route: MISSING (проверьте network.mihomo_rt_lan)"
fi
echo ""
PROXY_IP=$(timeout 15 curl -x http://127.0.0.1:7890 -4 -s https://api.ipify.org 2>/dev/null || echo "TIMEOUT")
echo "  proxy IP:       $PROXY_IP"

echo ""
echo "============================================================"
echo "  SETUP COMPLETE (v9.3)"
echo "============================================================"
echo "  WebUI:          http://${LAN_IP}:9090/ui/"
echo "  Proxy test:     curl -x http://127.0.0.1:7890 https://api.ipify.org"
echo "  AWG subnet:     srv $AWG_SRV_CIDR, cli $AWG_CLI_CIDR"
echo "  AWG port:       ${WGS_PORT}/udp"
echo "  Phone (LAN):    $AWG_DIR/phone.conf      → ${LAN_IP}:${WGS_PORT}"
echo "  Phone (WAN):    $AWG_DIR/phone-wan.conf  → ${WAN_IP_TMP:-<WAN>}:${WGS_PORT}"
echo "  LAN via AWG:    ${LAN_SUBNET} → br-lan (table 200)"
echo "  Services:       /etc/init.d/mihomo {start|stop|restart}"
echo "                  awg show awg0"
echo "  UI profile:     VPN → WireGuard Client → phone"
echo "============================================================"
