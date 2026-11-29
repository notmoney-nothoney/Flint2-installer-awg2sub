#!/bin/sh
# =============================================================================
# setup_native_awg.sh v9.7 FINAL
# AmneziaWG V2.0 + native Mihomo (GL-MT6000 / OpenWrt / GL.iNet v4.9.0+)
#
# Изменения vs v9.6:
#   - Исправлен фаервол: убран lan->utun, добавлен utun->awg0 для ответов.
#   - Интегрирован конфиг Mihomo с GEOIP,RU и явными локальными сетями.
#   - Интерфейс жестко задан как 'pppoe-wan' (или динамически определенный).
#   - Улучшенная логика DNS: смешанный режим (Fake-IP + прямые запросы).
# =============================================================================

SUB_URL="$1"
AUTO_MODE="$2"

# --- Подсеть AWG -------------------------------------------------------------
AWG_SRV_IP="${AWG_SRV_IP:-10.66.0.1}"
AWG_ROUTER_IP="${AWG_ROUTER_IP:-10.66.0.2}"
AWG_PHONE_IP="${AWG_PHONE_IP:-10.66.0.3}"
AWG_SRV_CIDR="${AWG_SRV_CIDR:-${AWG_SRV_IP}/24}"
AWG_ROUTER_CIDR="${AWG_ROUTER_CIDR:-${AWG_ROUTER_IP}/24}"
AWG_PHONE_CIDR="${AWG_PHONE_CIDR:-${AWG_PHONE_IP}/24}"
# -----------------------------------------------------------------------------

MIHOMO_DIR="/etc/mihomo"
AWG_DIR="/etc/amnezia"
AWG_IFACE="awg0"
WGS_PORT="${WGS_PORT:-51821}"
WGS_PORT_CANDIDATES="51821 51830 51840 51850 51900 51910"

# --- AmneziaWG V2.0 Parameters ---
AWG_JC=8; AWG_JMIN=200; AWG_JMAX=800
AWG_S1=85; AWG_S2=120; AWG_S3=60; AWG_S4=16

gen_h_range() {
    local offset=$1
    local base=$((offset + RANDOM * 10000 + RANDOM))
    local width=$((RANDOM % 50000 + 10000))
    echo "${base}-$((base + width))"
}
AWG_H1=$(gen_h_range 100000000); AWG_H2=$(gen_h_range 600000000)
AWG_H3=$(gen_h_range 1100000000); AWG_H4=$(gen_h_range 1600000000)

gen_i1_blob() {
    local len=$((60 + RANDOM % 40))
    awk -v len=$len 'BEGIN {
        srand(); chars="0123456789abcdef"; 
        res="<r 2><b 0x"; 
        for(i=0;i<len;i++) res=res substr(chars, int(rand()*16)+1, 1); 
        res=res "><rc " len "><b 0x";
        for(i=0;i<len;i++) res=res substr(chars, int(rand()*16)+1, 1);
        res=res ">"; 
        print res
    }'
}
AWG_I1=$(gen_i1_blob)

[ -z "$SUB_URL" ] && { echo "Usage: sh $0 \"<SUB_URL>\" [--auto]"; exit 1; }

pause_step() {
    [ "$AUTO_MODE" = "--auto" ] && return 0
    printf "\n>>> [PAUSE] %s (Enter=continue, q=abort): " "$1"
    read -r a; case "$a" in q|Q) echo "Aborted."; exit 0 ;; esac
}

ask_yes_no() {
    [ "$AUTO_MODE" = "--auto" ] && return 0
    printf "%s [Y/n]: " "$1"
    read -r a
    case "$a" in n|N|no|NO|н|Н) return 1 ;; *) return 0 ;; esac
}

port_busy() {
    netstat -lnup 2>/dev/null | grep -q ":$1\b"
}

# =============================================================================
echo "[1/12] Dependencies & cleanup..."
# =============================================================================
opkg update >/dev/null 2>&1
opkg install curl ca-bundle coreutils-nohup kmod-tun jq awk >/dev/null 2>&1

AWG_MISSING=0
opkg list-installed 2>/dev/null | grep -q kmod-amneziawg || AWG_MISSING=1
opkg list-installed 2>/dev/null | grep -q amneziawg-tools || AWG_MISSING=1
[ -f /lib/netifd/proto/amneziawg.sh ] || AWG_MISSING=1
command -v awg >/dev/null 2>&1 || AWG_MISSING=1

if [ "$AWG_MISSING" = "1" ]; then
    echo "  WARN: не все компоненты AmneziaWG установлены"
    if ask_yes_no "Установить AmneziaWG через amneziawg-install.sh?"; then
        echo "  Installing AmneziaWG..."
        if ! curl -fsSL https://raw.githubusercontent.com/Slava-Shchipunov/awg-openwrt/refs/heads/master/amneziawg-install.sh | sh; then
            echo "  WARN: amneziawg-install.sh завершился с ошибкой"
        fi
        opkg list-installed 2>/dev/null | grep -q kmod-amneziawg || { echo "ERROR: kmod-amneziawg не установился"; exit 1; }
        command -v awg >/dev/null 2>&1 || { echo "ERROR: /usr/bin/awg не появился"; exit 1; }
        [ -f /lib/netifd/proto/amneziawg.sh ] || { echo "ERROR: proto amneziawg не появился"; exit 1; }
    else
        echo "ERROR: AmneziaWG не установлен"; exit 1
    fi
fi

AWG_BIN=$(command -v awg || command -v wg)
modprobe amneziawg 2>/dev/null || true
sleep 1

if [ -f /etc/init.d/amneziawg ]; then
    /etc/init.d/amneziawg stop 2>/dev/null; /etc/init.d/amneziawg disable 2>/dev/null; rm -f /etc/init.d/amneziawg
fi

LAN_IP=$(uci -q get network.lan.ipaddr || echo "192.168.8.1")
WAN_IFACE=$(ip route show default | awk '/default/ {print $5; exit}')
[ -z "$WAN_IFACE" ] && WAN_IFACE=$(uci -q get network.wan.device || echo "pppoe-wan")

# --- Проверка и выбор порта -------------------------------------------------
if port_busy "$WGS_PORT" && ip link show "$AWG_IFACE" >/dev/null 2>&1; then
    ifdown "$AWG_IFACE" 2>/dev/null; ip link delete dev "$AWG_IFACE" 2>/dev/null; sleep 2
fi

if port_busy "$WGS_PORT"; then
    NEW_PORT=""
    for p in $WGS_PORT_CANDIDATES; do
        [ "$p" = "$WGS_PORT" ] && continue
        if ! port_busy "$p"; then NEW_PORT="$p"; break; fi
    done
    [ -z "$NEW_PORT" ] && { echo "ERROR: все кандидаты заняты"; exit 1; }
    if [ "$AUTO_MODE" = "--auto" ]; then
        WGS_PORT="$NEW_PORT"
    else
        printf "  Порт $WGS_PORT занят. Введите новый [%s]: " "$NEW_PORT"
        read -r USER_PORT; [ -n "$USER_PORT" ] && NEW_PORT="$USER_PORT"
        port_busy "$NEW_PORT" && { echo "ERROR: порт $NEW_PORT занят"; exit 1; }
        WGS_PORT="$NEW_PORT"
    fi
fi
echo "  port: ${WGS_PORT}/udp free"

# =============================================================================
echo "[2/12] Preparing directories..."
# =============================================================================
mkdir -p "$MIHOMO_DIR" "$AWG_DIR" /etc/hotplug.d/iface

# =============================================================================
echo "[3/12] Generating V2.0 keys & reference awg0.conf..."
# =============================================================================
SRV_PRIV=$(timeout 10 $AWG_BIN genkey); SRV_PUB=$(echo "$SRV_PRIV" | timeout 10 $AWG_BIN pubkey)
ROUTER_PRIV=$(timeout 10 $AWG_BIN genkey); ROUTER_PUB=$(echo "$ROUTER_PRIV" | timeout 10 $AWG_BIN pubkey)
PHONE_PRIV=$(timeout 10 $AWG_BIN genkey); PHONE_PUB=$(echo "$PHONE_PRIV" | timeout 10 $AWG_BIN pubkey)

cat > "$AWG_DIR/awg0.conf" << EOF
[Interface]
PrivateKey = $SRV_PRIV
Address = $AWG_SRV_CIDR
ListenPort = $WGS_PORT
MTU = 1420
Jc = $AWG_JC
Jmin = $AWG_JMIN
Jmax = $AWG_JMAX
S1 = $AWG_S1
S2 = $AWG_S2
S3 = $AWG_S3
S4 = $AWG_S4
H1 = $AWG_H1
H2 = $AWG_H2
H3 = $AWG_H3
H4 = $AWG_H4
I1 = $AWG_I1

[Peer]
# Router Client
PublicKey = $ROUTER_PUB
AllowedIPs = $AWG_ROUTER_CIDR
PersistentKeepalive = 25

[Peer]
# Phone Client
PublicKey = $PHONE_PUB
AllowedIPs = $AWG_PHONE_CIDR
PersistentKeepalive = 25
EOF

# =============================================================================
echo "[4/12] Bringing up awg0 via netifd..."
# =============================================================================
ifdown "$AWG_IFACE" 2>/dev/null || true; ip link delete dev "$AWG_IFACE" 2>/dev/null || true; sleep 1

uci -q delete network.awg0; uci -q delete network.awg0_router; uci -q delete network.awg0_phone

uci set network.awg0='interface'
uci set network.awg0.proto='amneziawg'
uci set network.awg0.private_key="$SRV_PRIV"
uci set network.awg0.listen_port="$WGS_PORT"
uci set network.awg0.addresses="$AWG_SRV_CIDR"
uci set network.awg0.awg_jc="$AWG_JC"; uci set network.awg0.awg_jmin="$AWG_JMIN"; uci set network.awg0.awg_jmax="$AWG_JMAX"
uci set network.awg0.awg_s1="$AWG_S1"; uci set network.awg0.awg_s2="$AWG_S2"
uci set network.awg0.awg_s3="$AWG_S3"; uci set network.awg0.awg_s4="$AWG_S4"
uci set network.awg0.awg_h1="$AWG_H1"; uci set network.awg0.awg_h2="$AWG_H2"
uci set network.awg0.awg_h3="$AWG_H3"; uci set network.awg0.awg_h4="$AWG_H4"
uci set network.awg0.awg_i1="$AWG_I1"

uci set network.awg0_router='amneziawg_awg0'
uci set network.awg0_router.public_key="$ROUTER_PUB"
uci set network.awg0_router.allowed_ips="$AWG_ROUTER_CIDR"
uci set network.awg0_router.persistent_keepalive='25'
uci set network.awg0_router.route_allowed_ips='1'

uci set network.awg0_phone='amneziawg_awg0'
uci set network.awg0_phone.public_key="$PHONE_PUB"
uci set network.awg0_phone.allowed_ips="$AWG_PHONE_CIDR"
uci set network.awg0_phone.persistent_keepalive='25'
uci set network.awg0_phone.route_allowed_ips='1'

uci commit network
ifup "$AWG_IFACE"
sleep 3

if ! awg show "$AWG_IFACE" 2>/dev/null | grep -qF "listening port"; then
    echo "  ERROR: awg0 не поднялся корректно"; awg show "$AWG_IFACE"; exit 1
fi
echo "  $AWG_IFACE: UP (V2.0, port $WGS_PORT)"
pause_step "awg0 up"

# =============================================================================
echo "[5/12] UI profiles + client configs generation (V2.0)..."
# =============================================================================
uci -q delete wireguard.group_9901
uci -q delete wireguard.peer_9901
uci -q delete wireguard.peer_9902

uci set wireguard.group_9901='groups'
uci set wireguard.group_9901.group_type='2'
uci set wireguard.group_9901.auth_type='0'
uci set wireguard.group_9901.group_name='AWG Clients'

set_awg_peer_uci() {
    local prefix=$1; local priv=$2; local pub=$3; local ip=$4; local name=$5
    uci set wireguard.${prefix}='peers'
    uci set wireguard.${prefix}.group_id='9901'
    uci set wireguard.${prefix}.name="$name"
    uci set wireguard.${prefix}.address_v4="${ip}/24"
    uci set wireguard.${prefix}.private_key="$priv"
    uci set wireguard.${prefix}.public_key="$SRV_PUB"
    uci set wireguard.${prefix}.end_point="${LAN_IP}:${WGS_PORT}"
    uci set wireguard.${prefix}.allowed_ips='0.0.0.0/0'
    uci set wireguard.${prefix}.dns='1.1.1.1'
    uci set wireguard.${prefix}.mtu='1420'
    uci set wireguard.${prefix}.persistent_keepalive='25'
    uci set wireguard.${prefix}.presharedkey_enable='0'
    uci set wireguard.${prefix}.local_access='0'
    uci set wireguard.${prefix}.masq='1'
    uci set wireguard.${prefix}.type='1'
    uci set wireguard.${prefix}.jc="$AWG_JC"
    uci set wireguard.${prefix}.jmin="$AWG_JMIN"
    uci set wireguard.${prefix}.jmax="$AWG_JMAX"
    uci set wireguard.${prefix}.s1="$AWG_S1"
    uci set wireguard.${prefix}.s2="$AWG_S2"
    uci set wireguard.${prefix}.s3="$AWG_S3"
    uci set wireguard.${prefix}.s4="$AWG_S4"
    uci set wireguard.${prefix}.h1="$AWG_H1"
    uci set wireguard.${prefix}.h2="$AWG_H2"
    uci set wireguard.${prefix}.h3="$AWG_H3"
    uci set wireguard.${prefix}.h4="$AWG_H4"
    uci set wireguard.${prefix}.i1="$AWG_I1"
}

set_awg_peer_uci "peer_9901" "$ROUTER_PRIV" "$ROUTER_PUB" "$AWG_ROUTER_IP" "router"
set_awg_peer_uci "peer_9902" "$PHONE_PRIV" "$PHONE_PUB" "$AWG_PHONE_IP" "phone"
uci commit wireguard

generate_client_conf() {
    local NAME=$1; local PRIV=$2; local CLI_IP=$3
    local CONF_FILE="$AWG_DIR/${NAME}.conf"
    local CONF_WAN_FILE="$AWG_DIR/${NAME}-wan.conf"

    cat > "$CONF_FILE" << EOF
[Interface]
Address = ${CLI_IP}/24
PrivateKey = $PRIV
DNS = 1.1.1.1
MTU = 1420
Jc = $AWG_JC
Jmin = $AWG_JMIN
Jmax = $AWG_JMAX
S1 = $AWG_S1
S2 = $AWG_S2
S3 = $AWG_S3
S4 = $AWG_S4
H1 = $AWG_H1
H2 = $AWG_H2
H3 = $AWG_H3
H4 = $AWG_H4
I1 = $AWG_I1

[Peer]
AllowedIPs = 0.0.0.0/0, ::/0
Endpoint = ${LAN_IP}:${WGS_PORT}
PersistentKeepalive = 25
PublicKey = $SRV_PUB
EOF
    chmod 600 "$CONF_FILE"
    sed "s|^Endpoint = .*|Endpoint = <ВНЕШНИЙ_IP_ИЛИ_DDNS>:${WGS_PORT}|" "$CONF_FILE" > "$CONF_WAN_FILE"
    chmod 600 "$CONF_WAN_FILE"
}

generate_client_conf "router" "$ROUTER_PRIV" "$AWG_ROUTER_IP"
generate_client_conf "phone" "$PHONE_PRIV" "$AWG_PHONE_IP"

WAN_IP_TMP=$(ip -4 addr show "$WAN_IFACE" 2>/dev/null | awk '/inet /{print $2; exit}' | cut -d/ -f1)
if [ -n "$WAN_IP_TMP" ]; then
    case "$WAN_IP_TMP" in
        10.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*|192.168.*|100.6[4-9].*|100.[7-9][0-9].*|100.1[01][0-9].*|100.12[0-7].*)
            echo "  WARN: WAN IP ($WAN_IP_TMP) is private/CGNAT." ;;
        *)
            sed -i "s|<ВНЕШНИЙ_IP_ИЛИ_DDNS>|${WAN_IP_TMP}|g" "$AWG_DIR/router-wan.conf"
            sed -i "s|<ВНЕШНИЙ_IP_ИЛИ_DDNS>|${WAN_IP_TMP}|g" "$AWG_DIR/phone-wan.conf"
            echo "  WAN IP detected: $WAN_IP_TMP" ;;
    esac
fi
pause_step "UI + client configs ready"

# =============================================================================
echo "[6/12] Writing Advanced Mihomo config.yaml..."
# =============================================================================
rm -f "$MIHOMO_DIR"/*.dat "$MIHOMO_DIR"/country.mmdb 2>/dev/null || true

cat > "$MIHOMO_DIR/config.yaml" << EOF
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
    - 1.1.1.1
    - 8.8.8.8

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
  # --- Приоритет №1: Явные локальные подсети (DIRECT) ---
  - IP-CIDR,10.66.0.0/24,DIRECT,no-resolve
  - IP-CIDR,10.1.0.0/24,DIRECT,no-resolve
  
  # --- Приоритет №2: Остальные стандартные локальные сети ---
  - IP-CIDR,10.0.0.0/8,DIRECT,no-resolve
  - IP-CIDR,127.0.0.0/8,DIRECT,no-resolve
  - IP-CIDR,169.254.0.0/16,DIRECT,no-resolve
  - IP-CIDR,172.16.0.0/12,DIRECT,no-resolve
  - IP-CIDR,192.168.0.0/16,DIRECT,no-resolve
  - IP-CIDR,100.64.0.0/10,DIRECT,no-resolve
  - IP-CIDR6,fc00::/7,DIRECT,no-resolve
  - IP-CIDR6,fe80::/10,DIRECT,no-resolve
  - IP-CIDR6,::1/128,DIRECT,no-resolve
  
  # --- Приоритет №3: Российские IP напрямую ---
  - GEOIP,RU,DIRECT,no-resolve
  
  # --- Приоритет №4: Весь остальной трафик через прокси ---
  - MATCH,PROXY
EOF
echo "  config.yaml: written with GEOIP,RU and local subnet priority"

# =============================================================================
echo "[7/12] Mihomo binary + init.d + hotplug..."
# =============================================================================
if [ ! -x /usr/bin/mihomo ]; then
    MIHOMO_VER="v1.19.0"
    MIHOMO_URL="https://github.com/MetaCubeX/mihomo/releases/download/${MIHOMO_VER}/mihomo-linux-arm64-compatible-${MIHOMO_VER}.gz"
    echo "  Downloading Mihomo ${MIHOMO_VER} (compatible)..."
    curl -fsSL --max-time 90 "$MIHOMO_URL" -o /tmp/mihomo.gz || { echo "ERROR: mihomo download failed"; exit 1; }
    gunzip -f /tmp/mihomo.gz && chmod +x /tmp/mihomo && mv /tmp/mihomo /usr/bin/mihomo
fi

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
/etc/init.d/mihomo enable && /etc/init.d/mihomo restart
sleep 5
ip link set up dev utun 2>/dev/null || true

cat > /etc/hotplug.d/iface/50-awg0-rule << 'HOTPLUG'
#!/bin/sh
[ "$INTERFACE" = "awg0" ] || exit 0
case "$ACTION" in
    ifup)   ip rule add iif awg0 lookup 200 priority 50 2>/dev/null || true ;;
    ifdown) ip rule del iif awg0 lookup 200 priority 50 2>/dev/null || true ;;
esac
HOTPLUG
chmod +x /etc/hotplug.d/iface/50-awg0-rule

# =============================================================================
echo "[8/12] Routing & firewall (Optimized Zones)..."
# =============================================================================
LAN_PREFIX=$(echo "$LAN_IP" | awk -F. '{print $1"."$2"."$3}')
LAN_SUBNET="${LAN_PREFIX}.0/24"

# Очистка старых маршрутов
for s in mihomo_rt_peer_main mihomo_rt_peer_200 mihomo_rt_utun mihomo_rt_lan utun; do
    uci -q delete "network.$s"
done

# Маршрутизация для таблицы 200
uci set network.utun='interface'; uci set network.utun.proto='none'; uci set network.utun.device='utun'; uci set network.utun.auto='0'
uci set network.mihomo_rt_peer_main='route'; uci set network.mihomo_rt_peer_main.interface="$AWG_IFACE"; uci set network.mihomo_rt_peer_main.target="$AWG_ROUTER_CIDR"
uci set network.mihomo_rt_peer_200='route'; uci set network.mihomo_rt_peer_200.interface="$AWG_IFACE"; uci set network.mihomo_rt_peer_200.target="$AWG_ROUTER_CIDR"; uci set network.mihomo_rt_peer_200.table='200'
uci set network.mihomo_rt_utun='route'; uci set network.mihomo_rt_utun.interface='utun'; uci set network.mihomo_rt_utun.target='0.0.0.0/0'; uci set network.mihomo_rt_utun.table='200'
uci set network.mihomo_rt_lan='route'; uci set network.mihomo_rt_lan.interface='lan'; uci set network.mihomo_rt_lan.target="$LAN_SUBNET"; uci set network.mihomo_rt_lan.table='200'
uci commit network

# Полная очистка старых зон и правил
for s in awg0 utun wgserver wgclient1 wgclient2 docker guest iot lan wan mihomo_fwd_wan mihomo_fwd_utun mihomo_fwd_ret mihomo_dns_udp mihomo_dns_tcp mihomo_lan_access awg_wan_allow lan_to_awg0 lan_to_wgserver awg0_to_wan awg0_to_wgserver utun_to_wan utun_to_awg0; do
    uci -q delete "firewall.$s"
done

# --- Зоны (Zones) ---
uci set firewall.lan='zone'
uci set firewall.lan.name='lan'
uci set firewall.lan.network='lan'
uci set firewall.lan.input='ACCEPT'
uci set firewall.lan.output='ACCEPT'
uci set firewall.lan.forward='REJECT'
uci set firewall.lan.masq='1'

uci set firewall.wan='zone'
uci set firewall.wan.name='wan'
uci set firewall.wan.network='wan'
uci set firewall.wan.input='REJECT'
uci set firewall.wan.output='ACCEPT'
uci set firewall.wan.forward='REJECT'
uci set firewall.wan.masq='1'
uci set firewall.wan.mtu_fix='1'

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

uci set firewall.wgserver='zone'
uci set firewall.wgserver.name='wgserver'
uci set firewall.wgserver.network='wgserver'
uci set firewall.wgserver.input='ACCEPT'
uci set firewall.wgserver.output='ACCEPT'
uci set firewall.wgserver.forward='ACCEPT'
uci set firewall.wgserver.masq='1'

# --- Форвардинг (Forwardings) ---
# LAN → AWG0 (разрешаем вход в туннель AWG)
uci set firewall.lan_to_awg0='forwarding'
uci set firewall.lan_to_awg0.src='lan'
uci set firewall.lan_to_awg0.dest='awg0'

# AWG0 → WAN (выход туннеля AWG в интернет)
uci set firewall.awg0_to_wan='forwarding'
uci set firewall.awg0_to_wan.src='awg0'
uci set firewall.awg0_to_wan.dest='wan'

# AWG0 → WGSERVER (связь AWG с WG-сервером)
uci set firewall.awg0_to_wgserver='forwarding'
uci set firewall.awg0_to_wgserver.src='awg0'
uci set firewall.awg0_to_wgserver.dest='wgserver'

# UTUN → WAN (выход прокси Mihomo в интернет)
uci set firewall.utun_to_wan='forwarding'
uci set firewall.utun_to_wan.src='utun'
uci set firewall.utun_to_wan.dest='wan'

# UTUN → AWG0 (ОБЯЗАТЕЛЬНО: ответы от Mihomo обратно в туннель AWG)
uci set firewall.utun_to_awg0='forwarding'
uci set firewall.utun_to_awg0.src='utun'
uci set firewall.utun_to_awg0.dest='awg0'

# --- Правила (Rules) ---
# Разрешаем входящий UDP на порт AWG из WAN
uci set firewall.awg_wan_allow='rule'
uci set firewall.awg_wan_allow.name='Allow-AWG-WAN-In'
uci set firewall.awg_wan_allow.src='wan'
uci set firewall.awg_wan_allow.proto='udp'
uci set firewall.awg_wan_allow.dest_port="$WGS_PORT"
uci set firewall.awg_wan_allow.target='ACCEPT'

# Доступ к WebUI и DNS Mihomo из LAN
uci set firewall.mihomo_lan_access='rule'
uci set firewall.mihomo_lan_access.name='Allow-Mihomo-LAN'
uci set firewall.mihomo_lan_access.src='lan'
uci set firewall.mihomo_lan_access.proto='tcp udp'
uci set firewall.mihomo_lan_access.dest_port='7890 9090 1053'
uci set firewall.mihomo_lan_access.target='ACCEPT'

# DNAT DNS трафика от клиентов AWG на локальный DNS Mihomo
for proto in udp tcp; do
    uci set firewall.mihomo_dns_${proto}='redirect'
    uci set firewall.mihomo_dns_${proto}.name="mihomo_dns_${proto}"
    uci set firewall.mihomo_dns_${proto}.src='awg0'
    uci set firewall.mihomo_dns_${proto}.proto="$proto"
    uci set firewall.mihomo_dns_${proto}.src_dport='53'
    uci set firewall.mihomo_dns_${proto}.dest_ip='127.0.0.1'
    uci set firewall.mihomo_dns_${proto}.dest_port='1053'
    uci set firewall.mihomo_dns_${proto}.target='DNAT'
    uci set firewall.mihomo_dns_${proto}.family='ipv4'
done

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

timeout 30 /etc/init.d/network reload || true; sleep 3
timeout 40 /etc/init.d/firewall reload || true; sleep 3
ip rule add iif awg0 lookup 200 priority 50 2>/dev/null || true
ifup utun 2>/dev/null || true

# =============================================================================
echo "[10/12] WebUI..."
# =============================================================================
rm -rf "$MIHOMO_DIR/ui" && mkdir -p "$MIHOMO_DIR/ui"
UI_URL="https://github.com/MetaCubeX/metacubexd/releases/latest/download/compressed-dist.tgz"
if curl -fsSL --max-time 40 "$UI_URL" -o /tmp/ui.tgz 2>/dev/null || curl -fsSL -x http://127.0.0.1:7890 --max-time 40 "$UI_URL" -o /tmp/ui.tgz 2>/dev/null; then
    tar -xzf /tmp/ui.tgz -C "$MIHOMO_DIR/ui" && rm -f /tmp/ui.tgz
    find "$MIHOMO_DIR/ui" -type f -name "*.js" -exec sed -i "s|127\.0\.0\.1|${LAN_IP}|g" {} + 2>/dev/null
    /etc/init.d/mihomo restart; sleep 3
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

# =============================================================================
echo "[12/12] Self-check..."
# =============================================================================
echo ""
echo "=== Self-check (AmneziaWG V2.0 + Advanced Mihomo) ==="
echo "  AWG subnet:     srv=$AWG_SRV_CIDR, router=$AWG_ROUTER_CIDR, phone=$AWG_PHONE_CIDR"
echo "  MTU:            1420"
echo "  Obfuscation:    Jc=$AWG_JC, S1=$AWG_S1, S2=$AWG_S2, S3=$AWG_S3, S4=$AWG_S4"
echo "  H-ranges:       H1=$AWG_H1, H2=$AWG_H2, H3=$AWG_H3, H4=$AWG_H4"
echo "  I1 signature:   ${AWG_I1:0:40}..."
echo "  $AWG_IFACE:      $(ip link show $AWG_IFACE 2>/dev/null | grep -q UP && echo UP || echo DOWN)"
echo "  peers:          $(awg show $AWG_IFACE 2>/dev/null | grep -c '^peer:') registered"
echo "  mihomo:         $(pgrep -f '/usr/bin/mihomo' >/dev/null && echo RUNNING || echo DOWN)"
echo "  rule 50:        $(ip rule show | grep '50:' | head -1)"
echo ""
PROXY_IP=$(timeout 15 curl -x http://127.0.0.1:7890 -4 -fsSL https://api.ipify.org 2>/dev/null || echo "TIMEOUT")
echo "  proxy IP:       $PROXY_IP"

echo ""
echo "============================================================"
echo "  SETUP COMPLETE (v9.7 FINAL)"
echo "============================================================"
echo "  WebUI:          http://${LAN_IP}:9090/ui/"
echo "  AWG port:       ${WGS_PORT}/udp"
echo ""
echo "  Client Configs (V2.0, MTU 1420):"
echo "    Router (LAN):  cat $AWG_DIR/router.conf"
echo "    Router (WAN):  cat $AWG_DIR/router-wan.conf"
echo "    Phone  (LAN):  cat $AWG_DIR/phone.conf"
echo "    Phone  (WAN):  cat $AWG_DIR/phone-wan.conf"
echo ""
echo "  Mihomo Rules:   GEOIP,RU -> DIRECT, Local -> DIRECT, Rest -> PROXY"
echo "  Interface:      $WAN_IFACE"
echo "  Firewall:       lan->awg0, awg0->wan, utun->wan, utun->awg0 (OK)"
echo "============================================================"
