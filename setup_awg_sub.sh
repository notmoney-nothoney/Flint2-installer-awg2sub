#!/bin/sh
# =============================================================================
# setup_awg_sub.sh v9.12
# AmneziaWG (netifd proto) + isolated ns_awg/veth for router profile +
# native Mihomo, GL-MT6000 (OpenWrt 21.02)
#
# Особенности v9.12:
#   - Создаёт отдельную группу group_9901 ('AWG Clients') и добавляет туда
#     'phone' (peer_9901) и 'router' (peer_9902) без кавычек-артефактов,
#     не удаляя существующие группы и профили.
#   - Автоочистка битых строк в /etc/config/wireguard перед uci commit.
#   - 'phone' (10.66.0.2/32) -> основной awg0 (51821/udp, table 200 -> utun -> Mihomo).
#   - 'router' (10.66.1.3/32, router.conf) -> изолированный namespace ns_awg +
#     veth (veth_awg_h <-> veth_awg_n) + awg_ns (51822/udp) -> table 201 -> utun -> Mihomo.
#   - hotplug (/etc/hotplug.d/iface/51-awg-ns-wgclient) и /etc/init.d/awg-ns
#     прописывают маршрут до endpoint в таблицу 100N для любого поднятого wgclientN.
#   - Защита от -EEXIST / r-awg_ns в sysfs при перезапусках awg-ns.
#   - net.ipv4.conf.*.route_localnet=1 для DNAT DNS на 127.0.0.1:1053.
#   - Чистая установка: не удаляет стоковые зоны и правила (в т.ч. docker).
# =============================================================================

SUB_URL="$1"
AUTO_MODE="$2"

# --- Подсеть и параметры AWG -------------------------------------------------
AWG_SRV_IP="${AWG_SRV_IP:-10.66.0.1}"
AWG_CLI_IP="${AWG_CLI_IP:-10.66.0.2}"
AWG_SRV_CIDR="${AWG_SRV_CIDR:-${AWG_SRV_IP}/32}"
AWG_CLI_CIDR="${AWG_CLI_CIDR:-${AWG_CLI_IP}/32}"

# Изолированный контур ns_awg + veth для профиля 'router' (на том же роутере)
NS_NAME="${NS_NAME:-ns_awg}"
VETH_HOST="${VETH_HOST:-veth_awg_h}"
VETH_NS="${VETH_NS:-veth_awg_n}"
AWG_NS_IF="${AWG_NS_IF:-awg_ns}"
AWG_NS_PORT="${AWG_NS_PORT:-51822}"
VETH_H_IP="${VETH_H_IP:-10.66.10.1}"
VETH_N_IP="${VETH_N_IP:-10.66.10.2}"
NS_SRV_IP="${NS_SRV_IP:-10.66.1.1}"
AWG_RTR_IP="${AWG_RTR_IP:-10.66.1.3}"
NS_SRV_CIDR="${NS_SRV_CIDR:-${NS_SRV_IP}/32}"
AWG_RTR_CIDR="${AWG_RTR_CIDR:-${AWG_RTR_IP}/32}"

AWG_MTU="${AWG_MTU:-1340}"
AWG_DNS="${AWG_DNS:-1.1.1.1}"
# -----------------------------------------------------------------------------

MIHOMO_DIR="/etc/mihomo"
AWG_DIR="/etc/amnezia"
AWG_IFACE="awg0"
WGS_PORT="${WGS_PORT:-51821}"
WGS_PORT_OVERRIDE="${WGS_PORT_OVERRIDE:-0}"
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
    [ "$AUTO_MODE" = "--auto" ] && return 0
    printf "%s [Y/n]: " "$1"
    read -r a
    case "$a" in n|N|no|NO|н|Н) return 1 ;; *) return 0 ;; esac
}

port_busy() {
    local target_port="$1"
    if command -v ss >/dev/null 2>&1; then
        ss -lun 2>/dev/null | awk -v p="$target_port" '
            NR > 1 {
                addr = $4
                sub(/^\[.*\]/, "", addr)
                if (addr ~ (":" p "$")) found = 1
            }
            END { exit(found ? 0 : 1) }
        '
        return $?
    fi
    netstat -lnup 2>/dev/null | awk -v p="$target_port" '
        $1 ~ /^udp/ {
            addr = $4
            n = split(addr, parts, ":")
            if (n > 1 && parts[n] == p) found = 1
        }
        END { exit(found ? 0 : 1) }
    '
}

fetch_url() {
    local url="$1"
    local out="$2"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --max-time 60 "$url" -o "$out" && return 0
    fi
    if command -v wget >/dev/null 2>&1; then
        wget -qO "$out" "$url" && return 0
    fi
    return 1
}

sanitize_wireguard_config() {
    [ -f /etc/config/wireguard ] || return 0
    cp -f /etc/config/wireguard /tmp/wireguard.bak 2>/dev/null || true
    awk '
        /^config .*peer_990[12]/ { skip=1; next }
        /^config '\''/ { skip=1; next }
        /^config / { skip=0 }
        !skip { print }
    ' /etc/config/wireguard > /tmp/wireguard.clean && mv /tmp/wireguard.clean /etc/config/wireguard
}

write_client_uci_and_conf() {
    # $1=sec_id $2=gid $3=name $4=cidr $5=priv $6=srv_pub $7=endpoint_ip $8=endpoint_port $9=fprefix $10=wan_mode
    local sec_id="$1"
    local gid="$2"
    local cname="$3"
    local ccidr="$4"
    local cpriv="$5"
    local spub="$6"
    local ep_ip="$7"
    local ep_port="$8"
    local fprefix="$9"
    local wan_mode="${10}"

    uci -q delete "wireguard.$sec_id"
    uci set "wireguard.$sec_id=peers"
    uci set "wireguard.$sec_id.group_id=$gid"
    uci set "wireguard.$sec_id.name=$cname"
    uci set "wireguard.$sec_id.address_v4=$ccidr"
    uci set "wireguard.$sec_id.private_key=$cpriv"
    uci set "wireguard.$sec_id.public_key=$spub"
    uci set "wireguard.$sec_id.end_point=${ep_ip}:${ep_port}"
    uci set "wireguard.$sec_id.allowed_ips=0.0.0.0/0"
    uci set "wireguard.$sec_id.dns=$AWG_DNS"
    uci set "wireguard.$sec_id.mtu=$AWG_MTU"
    uci set "wireguard.$sec_id.persistent_keepalive=25"
    uci set "wireguard.$sec_id.presharedkey_enable=0"
    uci set "wireguard.$sec_id.local_access=0"
    uci set "wireguard.$sec_id.masq=1"
    uci set "wireguard.$sec_id.type=1"
    uci set "wireguard.$sec_id.jc=$AWG_JC"
    uci set "wireguard.$sec_id.jmin=$AWG_JMIN"
    uci set "wireguard.$sec_id.jmax=$AWG_JMAX"
    uci set "wireguard.$sec_id.s1=$AWG_S1"
    uci set "wireguard.$sec_id.s2=$AWG_S2"
    uci set "wireguard.$sec_id.h1=$AWG_H1"
    uci set "wireguard.$sec_id.h2=$AWG_H2"
    uci set "wireguard.$sec_id.h3=$AWG_H3"
    uci set "wireguard.$sec_id.h4=$AWG_H4"

    cat > "$AWG_DIR/${fprefix}.conf" << CLIENT_CONF
[Interface]
Address = $ccidr
PrivateKey = $cpriv
DNS = $AWG_DNS
MTU = $AWG_MTU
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
Endpoint = ${ep_ip}:${ep_port}
PersistentKeepalive = 25
PublicKey = $spub
CLIENT_CONF
    chmod 600 "$AWG_DIR/${fprefix}.conf"

    if [ "$wan_mode" = "1" ]; then
        sed "s|^Endpoint = .*|Endpoint = ${WAN_ENDPOINT_HOST}:${ep_port}|" \
            "$AWG_DIR/${fprefix}.conf" > "$AWG_DIR/${fprefix}-wan.conf"
        chmod 600 "$AWG_DIR/${fprefix}-wan.conf"
        if [ ! -s "$AWG_DIR/${fprefix}-wan.conf" ]; then
            echo "  ERROR: не удалось создать $AWG_DIR/${fprefix}-wan.conf"
            exit 1
        fi
    fi
}

# =============================================================================
echo "[1/12] Dependencies & AWG check..."
# =============================================================================
opkg update >/dev/null 2>&1
opkg install curl ca-bundle coreutils-nohup kmod-tun kmod-veth jq >/dev/null 2>&1

AWG_MISSING=0
opkg list-installed 2>/dev/null | grep -q '^kmod-amneziawg ' || AWG_MISSING=1
opkg list-installed 2>/dev/null | grep -q '^amneziawg-tools ' || AWG_MISSING=1
[ -f /lib/netifd/proto/amneziawg.sh ] || AWG_MISSING=1
command -v awg >/dev/null 2>&1 || AWG_MISSING=1

if [ "$AWG_MISSING" = "1" ]; then
    echo "  WARN: не все компоненты AmneziaWG установлены"
    if ask_yes_no "Установить AmneziaWG через amneziawg-install.sh?"; then
        INSTALL_URL="https://raw.githubusercontent.com/Slava-Shchipunov/awg-openwrt/refs/heads/master/amneziawg-install.sh"
        fetch_url "$INSTALL_URL" /tmp/amneziawg-install.sh || true
        if [ "$AUTO_MODE" = "--auto" ]; then
            sh /tmp/amneziawg-install.sh < /dev/null || true
        else
            sh /tmp/amneziawg-install.sh || true
        fi
        rm -f /tmp/amneziawg-install.sh
        opkg list-installed 2>/dev/null | grep -q '^kmod-amneziawg ' || { echo "ERROR: kmod-amneziawg не установился"; exit 1; }
        command -v awg >/dev/null 2>&1 || { echo "ERROR: /usr/bin/awg не появился"; exit 1; }
        [ -f /lib/netifd/proto/amneziawg.sh ] || { echo "ERROR: proto amneziawg не появился"; exit 1; }
    else
        echo "ERROR: AmneziaWG не установлен"
        exit 1
    fi
fi

AWG_BIN=$(command -v awg || command -v wg)
[ -z "$AWG_BIN" ] && { echo "ERROR: awg/wg binary not found"; exit 1; }
echo "  awg:      $AWG_BIN"
echo "  proto:    /lib/netifd/proto/amneziawg.sh"
echo "  kmod:     $(opkg list-installed | awk '/^kmod-amneziawg / {print $3}')"
echo "  tools:    $(opkg list-installed | awk '/^amneziawg-tools / {print $3}')"

modprobe amneziawg 2>/dev/null || true
modprobe veth 2>/dev/null || true
sleep 1
lsmod | grep -q amneziawg && echo "  module:   amneziawg loaded" || echo "  module:   WARN amneziawg not loaded"
lsmod | grep -q veth && echo "  module:   veth loaded" || echo "  module:   WARN veth not loaded"

if [ -f /etc/init.d/amneziawg ]; then
    /etc/init.d/amneziawg stop    2>/dev/null || true
    /etc/init.d/amneziawg disable 2>/dev/null || true
    rm -f /etc/init.d/amneziawg
    echo "  removed:  /etc/init.d/amneziawg (конфликтовал с netifd)"
fi

LAN_IP=$(uci -q get network.lan.ipaddr || echo "192.168.8.1")
WAN_IFACE=$(ip route show default | awk '/default/ {print $5; exit}')
[ -z "$WAN_IFACE" ] && WAN_IFACE=$(uci -q get network.wan.device || echo "pppoe-wan")
echo "  LAN IP:   $LAN_IP"
echo "  WAN iface:$WAN_IFACE"
echo "  AWG srv:  $AWG_SRV_CIDR  (phone $AWG_CLI_CIDR, router ns $AWG_RTR_CIDR via $VETH_N_IP:$AWG_NS_PORT, MTU $AWG_MTU)"

if port_busy "$WGS_PORT" && ip link show "$AWG_IFACE" >/dev/null 2>&1; then
    ifdown "$AWG_IFACE" 2>/dev/null || true
    ip link delete dev "$AWG_IFACE" 2>/dev/null || true
    sleep 2
fi

if port_busy "$WGS_PORT"; then
    NEW_PORT=""
    for p in $WGS_PORT_CANDIDATES; do
        [ "$p" = "$WGS_PORT" ] && continue
        if ! port_busy "$p"; then
            NEW_PORT="$p"
            break
        fi
    done
    [ -z "$NEW_PORT" ] && { echo "ERROR: все кандидаты заняты ($WGS_PORT_CANDIDATES)"; exit 1; }
    if [ "$AUTO_MODE" = "--auto" ]; then
        WGS_PORT="$NEW_PORT"
    else
        printf "  Введите порт [%s]: " "$NEW_PORT"
        read -r USER_PORT
        [ -n "$USER_PORT" ] && NEW_PORT="$USER_PORT"
        port_busy "$NEW_PORT" && { echo "ERROR: порт $NEW_PORT занят"; exit 1; }
        WGS_PORT="$NEW_PORT"
    fi
fi
echo "  port:     ${WGS_PORT}/udp free (awg0), ${AWG_NS_PORT}/udp (ns_awg)"

# =============================================================================
echo "[2/12] Preparing directories..."
# =============================================================================
mkdir -p "$MIHOMO_DIR" "$AWG_DIR" /etc/hotplug.d/iface

# =============================================================================
echo "[3/12] Generating keys & reference configs..."
# =============================================================================
SRV_PRIV=$(timeout 10 "$AWG_BIN" genkey)
SRV_PUB=$(printf '%s\n' "$SRV_PRIV" | timeout 10 "$AWG_BIN" pubkey)

CLI_PRIV=$(timeout 10 "$AWG_BIN" genkey)
CLI_PUB=$(printf '%s\n' "$CLI_PRIV" | timeout 10 "$AWG_BIN" pubkey)

NS_SRV_PRIV=$(timeout 10 "$AWG_BIN" genkey)
NS_SRV_PUB=$(printf '%s\n' "$NS_SRV_PRIV" | timeout 10 "$AWG_BIN" pubkey)

RTR_PRIV=$(timeout 10 "$AWG_BIN" genkey)
RTR_PUB=$(printf '%s\n' "$RTR_PRIV" | timeout 10 "$AWG_BIN" pubkey)

cat > "$AWG_DIR/awg0.conf" << EOF
[Interface]
PrivateKey = $SRV_PRIV
Address = $AWG_SRV_CIDR
ListenPort = $WGS_PORT
MTU = $AWG_MTU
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
chmod 600 "$AWG_DIR/awg0.conf"

cat > "$AWG_DIR/ns_awg.env" << NSENV
NS_NAME="$NS_NAME"
VETH_HOST="$VETH_HOST"
VETH_NS="$VETH_NS"
AWG_NS_IF="$AWG_NS_IF"
AWG_NS_PORT="$AWG_NS_PORT"
VETH_H_IP="$VETH_H_IP"
VETH_N_IP="$VETH_N_IP"
NS_SRV_IP="$NS_SRV_IP"
NS_SRV_CIDR="$NS_SRV_CIDR"
AWG_RTR_IP="$AWG_RTR_IP"
AWG_RTR_CIDR="$AWG_RTR_CIDR"
AWG_MTU="$AWG_MTU"
AWG_JC="$AWG_JC"
AWG_JMIN="$AWG_JMIN"
AWG_JMAX="$AWG_JMAX"
AWG_S1="$AWG_S1"
AWG_S2="$AWG_S2"
AWG_H1="$AWG_H1"
AWG_H2="$AWG_H2"
AWG_H3="$AWG_H3"
AWG_H4="$AWG_H4"
NS_SRV_PRIV="$NS_SRV_PRIV"
RTR_PUB="$RTR_PUB"
NSENV
chmod 600 "$AWG_DIR/ns_awg.env"
echo "  reference: $AWG_DIR/awg0.conf & $AWG_DIR/ns_awg.env"

# =============================================================================
echo "[4/12] Bringing up awg0 via netifd (proto 'amneziawg')..."
# =============================================================================
ifdown "$AWG_IFACE" 2>/dev/null || true
ip link delete dev "$AWG_IFACE" 2>/dev/null || true
sleep 1

uci -q delete network.awg0
uci -q delete network.awg0_client
uci -q delete network.awg0_router

uci set network.awg0='interface'
uci set network.awg0.proto='amneziawg'
uci set network.awg0.private_key="$SRV_PRIV"
uci set network.awg0.listen_port="$WGS_PORT"
uci set network.awg0.addresses="$AWG_SRV_CIDR"
uci set network.awg0.mtu="$AWG_MTU"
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

if ! "$AWG_BIN" show "$AWG_IFACE" 2>/dev/null | grep -qF "$AWG_CLI_IP"; then
    echo "  ERROR: peer phone ($AWG_CLI_IP) not registered"
    "$AWG_BIN" show "$AWG_IFACE"
    exit 1
fi
ACTUAL_PORT=$("$AWG_BIN" show "$AWG_IFACE" 2>/dev/null | awk '/listening port:/{print $3}')
if [ -n "$ACTUAL_PORT" ] && [ "$ACTUAL_PORT" != "$WGS_PORT" ]; then
    WGS_PORT="$ACTUAL_PORT"
fi
echo "  $AWG_IFACE: UP (peer AllowedIPs $AWG_CLI_CIDR, port $WGS_PORT)"
pause_step "awg0 up"

# =============================================================================
echo "[5/12] UI profiles (new group_9901) + phone.conf & router.conf generation..."
# =============================================================================
sanitize_wireguard_config

uci -q delete wireguard.group_9901
uci set wireguard.group_9901=groups
uci set wireguard.group_9901.group_type=2
uci set wireguard.group_9901.auth_type=0
uci set "wireguard.group_9901.group_name=AWG Clients"

WAN_IP_TMP=$(ip -4 addr show "$WAN_IFACE" 2>/dev/null | awk '/inet /{print $2; exit}' | cut -d/ -f1)
WAN_ENDPOINT_HOST="${WAN_IP_TMP:-<ВНЕШНИЙ_IP_ИЛИ_DDNS>}"

write_client_uci_and_conf "peer_9901" "9901" "phone"  "$AWG_CLI_CIDR" "$CLI_PRIV" "$SRV_PUB"    "${LAN_IP}"   "$WGS_PORT"    "phone"  "1"
write_client_uci_and_conf "peer_9902" "9901" "router" "$AWG_RTR_CIDR" "$RTR_PRIV" "$NS_SRV_PUB" "${VETH_N_IP}" "$AWG_NS_PORT" "router" "0"
uci commit wireguard

echo "  UI group:   group_9901 ('AWG Clients', existing profiles preserved)"
echo "  UI profile 'phone'  -> Address $AWG_CLI_CIDR, Endpoint ${LAN_IP}:${WGS_PORT}, MTU $AWG_MTU, AllowedIPs 0.0.0.0/0"
echo "  UI profile 'router' -> Address $AWG_RTR_CIDR, Endpoint ${VETH_N_IP}:${AWG_NS_PORT} (ns_awg), MTU $AWG_MTU, AllowedIPs 0.0.0.0/0"
echo "  phone.conf:     ${LAN_IP}:${WGS_PORT} (MTU=$AWG_MTU)"
echo "  router.conf:    ${VETH_N_IP}:${AWG_NS_PORT} (MTU=$AWG_MTU)"
case "$WAN_IP_TMP" in
    10.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*|192.168.*|100.6[4-9].*|100.[7-9][0-9].*|100.1[01][0-9].*|100.12[0-7].*)
        echo "  phone-wan.conf: $WAN_IP_TMP:${WGS_PORT} (WARN: приватный/CGNAT — снаружи не пустит)" ;;
    "") echo "  phone-wan.conf: <ВНЕШНИЙ_IP_ИЛИ_DDNS>:${WGS_PORT} (WARN: WAN IP не определён)" ;;
    *)  echo "  phone-wan.conf: $WAN_IP_TMP:${WGS_PORT} (MTU=$AWG_MTU)" ;;
esac
pause_step "UI + client configs ready"

# =============================================================================
echo "[6/12] Writing Mihomo config.yaml (all traffic -> PROXY)..."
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
  - MATCH,PROXY
YAML
echo "  config.yaml: written (MATCH,PROXY)"

# =============================================================================
echo "[7/12] Mihomo binary + init.d + hotplug..."
# =============================================================================
if [ ! -x /usr/bin/mihomo ]; then
    MIHOMO_VER="v1.19.0"
    MIHOMO_URL="https://github.com/MetaCubeX/mihomo/releases/download/${MIHOMO_VER}/mihomo-linux-arm64-${MIHOMO_VER}.gz"
    echo "  Downloading Mihomo ${MIHOMO_VER}..."
    fetch_url "$MIHOMO_URL" /tmp/mihomo.gz || { echo "ERROR: mihomo download failed"; exit 1; }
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
    ip link set up dev utun 2>/dev/null || true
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

cat > /etc/hotplug.d/iface/51-awg-ns-wgclient << 'HOTPLUG_WGC'
#!/bin/sh
case "$INTERFACE" in
    wgclient[0-9]*) ;;
    *) exit 0 ;;
esac

ENV_FILE="/etc/amnezia/ns_awg.env"
[ -f "$ENV_FILE" ] || exit 0
. "$ENV_FILE"

IDX=$(printf '%s\n' "$INTERFACE" | sed 's/^wgclient//')
case "$IDX" in
    ''|*[!0-9]*) exit 0 ;;
esac
TBL=$((1000 + IDX))

case "$ACTION" in
    ifup)
        if ip link show "$VETH_HOST" >/dev/null 2>&1; then
            ip route replace "${VETH_N_IP}/32" dev "$VETH_HOST" table "$TBL" 2>/dev/null || true
        fi
        ;;
    ifdown)
        ip route del "${VETH_N_IP}/32" dev "$VETH_HOST" table "$TBL" 2>/dev/null || true
        ;;
esac
HOTPLUG_WGC
chmod +x /etc/hotplug.d/iface/51-awg-ns-wgclient
echo "  hotplug:  /etc/hotplug.d/iface/50-awg0-rule & 51-awg-ns-wgclient"

# =============================================================================
echo "[8/12] Routing, firewall & ns_awg service (clean add, preserving stock & docker rules)..."
# =============================================================================
cp -f /etc/config/firewall /tmp/firewall.bak 2>/dev/null || true

for s in awg_mihomo_utun awg_mihomo_rt_peer_main awg_mihomo_rt_peer_200 awg_mihomo_rt_utun; do
    uci -q delete "network.$s"
done

uci set network.awg_mihomo_utun='interface'
uci set network.awg_mihomo_utun.proto='none'
uci set network.awg_mihomo_utun.device='utun'
uci set network.awg_mihomo_utun.auto='0'

uci set network.awg_mihomo_rt_peer_main='route'
uci set network.awg_mihomo_rt_peer_main.interface="$AWG_IFACE"
uci set network.awg_mihomo_rt_peer_main.target="$AWG_CLI_CIDR"

uci set network.awg_mihomo_rt_peer_200='route'
uci set network.awg_mihomo_rt_peer_200.interface="$AWG_IFACE"
uci set network.awg_mihomo_rt_peer_200.target="$AWG_CLI_CIDR"
uci set network.awg_mihomo_rt_peer_200.table='200'

uci set network.awg_mihomo_rt_utun='route'
uci set network.awg_mihomo_rt_utun.interface='awg_mihomo_utun'
uci set network.awg_mihomo_rt_utun.target='0.0.0.0/0'
uci set network.awg_mihomo_rt_utun.table='200'

uci commit network

for sec in $(uci show firewall 2>/dev/null | sed -n "s/^firewall\.\(awg_mihomo_[^=]*\)=.*/\1/p" | sort -u); do
    uci -q delete "firewall.$sec"
done

uci set firewall.awg_mihomo_zone_awg0='zone'
uci set firewall.awg_mihomo_zone_awg0.name='awg0'
uci set firewall.awg_mihomo_zone_awg0.network='awg0'
uci set firewall.awg_mihomo_zone_awg0.input='ACCEPT'
uci set firewall.awg_mihomo_zone_awg0.output='ACCEPT'
uci set firewall.awg_mihomo_zone_awg0.forward='ACCEPT'
uci set firewall.awg_mihomo_zone_awg0.masq='1'
uci set firewall.awg_mihomo_zone_awg0.mtu_fix='1'

uci set firewall.awg_mihomo_zone_utun='zone'
uci set firewall.awg_mihomo_zone_utun.name='utun'
uci set firewall.awg_mihomo_zone_utun.network='awg_mihomo_utun'
uci set firewall.awg_mihomo_zone_utun.input='ACCEPT'
uci set firewall.awg_mihomo_zone_utun.output='ACCEPT'
uci set firewall.awg_mihomo_zone_utun.forward='ACCEPT'
uci set firewall.awg_mihomo_zone_utun.masq='1'
uci set firewall.awg_mihomo_zone_utun.mtu_fix='1'

uci set firewall.awg_mihomo_fwd_utun='forwarding'
uci set firewall.awg_mihomo_fwd_utun.src='awg0'
uci set firewall.awg_mihomo_fwd_utun.dest='utun'

uci set firewall.awg_mihomo_fwd_ret='forwarding'
uci set firewall.awg_mihomo_fwd_ret.src='utun'
uci set firewall.awg_mihomo_fwd_ret.dest='awg0'

for proto in udp tcp; do
    uci set "firewall.awg_mihomo_dns_${proto}=redirect"
    uci set "firewall.awg_mihomo_dns_${proto}.name=mihomo_dns_${proto}"
    uci set "firewall.awg_mihomo_dns_${proto}.src=awg0"
    uci set "firewall.awg_mihomo_dns_${proto}.proto=${proto}"
    uci set "firewall.awg_mihomo_dns_${proto}.src_dport=53"
    uci set "firewall.awg_mihomo_dns_${proto}.dest_ip=127.0.0.1"
    uci set "firewall.awg_mihomo_dns_${proto}.dest_port=1053"
    uci set "firewall.awg_mihomo_dns_${proto}.target=DNAT"
    uci set "firewall.awg_mihomo_dns_${proto}.family=ipv4"
done

uci set firewall.awg_mihomo_lan_access='rule'
uci set firewall.awg_mihomo_lan_access.name='Allow-Mihomo-LAN'
uci set firewall.awg_mihomo_lan_access.src='lan'
uci set firewall.awg_mihomo_lan_access.proto='tcp udp'
uci set firewall.awg_mihomo_lan_access.dest_port='7890 9090 1053'
uci set firewall.awg_mihomo_lan_access.target='ACCEPT'

uci set firewall.awg_mihomo_allow_wan='rule'
uci set firewall.awg_mihomo_allow_wan.name='Allow-AWG-WAN'
uci set firewall.awg_mihomo_allow_wan.src='wan'
uci set firewall.awg_mihomo_allow_wan.proto='udp'
uci set firewall.awg_mihomo_allow_wan.dest_port="$WGS_PORT"
uci set firewall.awg_mihomo_allow_wan.target='ACCEPT'
uci set firewall.awg_mihomo_allow_wan.enabled='1'

uci commit firewall

cat > /etc/init.d/awg-ns << 'AWGNS'
#!/bin/sh /etc/rc.common
START=98
STOP=10

ENV_FILE="/etc/amnezia/ns_awg.env"
AWG_BIN="/usr/bin/awg"

create_ns_awg_if() {
    local try=1
    while [ "$try" -le 3 ]; do
        ip netns exec "$NS_NAME" ip link del dev "$AWG_NS_IF" 2>/dev/null || true
        sleep 1
        if ip netns exec "$NS_NAME" ip link add dev "$AWG_NS_IF" type amneziawg 2>/dev/null; then
            return 0
        fi
        try=$((try + 1))
        sleep 1
    done
    return 1
}

sync_wgclient_routes() {
    for iface in $(ip -o link show 2>/dev/null | awk -F': ' '/wgclient[0-9]+/{print $2}' | cut -d'@' -f1); do
        idx=$(printf '%s\n' "$iface" | sed 's/^wgclient//')
        case "$idx" in
            ''|*[!0-9]*) continue ;;
        esac
        tbl=$((1000 + idx))
        ip route replace "${VETH_N_IP}/32" dev "$VETH_HOST" table "$tbl" 2>/dev/null || true
    done
}

apply_ns_and_host() {
    [ -f "$ENV_FILE" ] || return 0
    . "$ENV_FILE"
    modprobe veth 2>/dev/null || true
    modprobe amneziawg 2>/dev/null || true

    ip netns exec "$NS_NAME" ip link del dev "$AWG_NS_IF" 2>/dev/null || true
    ip netns del "$NS_NAME" 2>/dev/null || true
    ip link del dev "$VETH_HOST" 2>/dev/null || true
    sleep 1

    ip netns add "$NS_NAME"
    ip link add "$VETH_HOST" type veth peer name "$VETH_NS"
    ip link set "$VETH_NS" netns "$NS_NAME"

    ip addr add "${VETH_H_IP}/30" dev "$VETH_HOST" 2>/dev/null || true
    ip link set dev "$VETH_HOST" up

    ip netns exec "$NS_NAME" ip addr add "${VETH_N_IP}/30" dev "$VETH_NS" 2>/dev/null || true
    ip netns exec "$NS_NAME" ip link set dev "$VETH_NS" up
    ip netns exec "$NS_NAME" ip link set dev lo up
    ip netns exec "$NS_NAME" sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
    ip netns exec "$NS_NAME" sysctl -w net.ipv4.conf.all.rp_filter=0 >/dev/null 2>&1 || true

    create_ns_awg_if || return 1

    printf '%s\n' "$NS_SRV_PRIV" > /tmp/ns_srv.key
    chmod 600 /tmp/ns_srv.key

    ip netns exec "$NS_NAME" "$AWG_BIN" set "$AWG_NS_IF" \
        private-key /tmp/ns_srv.key \
        listen-port "$AWG_NS_PORT" \
        jc "$AWG_JC" jmin "$AWG_JMIN" jmax "$AWG_JMAX" \
        s1 "$AWG_S1" s2 "$AWG_S2" \
        h1 "$AWG_H1" h2 "$AWG_H2" h3 "$AWG_H3" h4 "$AWG_H4" \
        peer "$RTR_PUB" allowed-ips "$AWG_RTR_CIDR" persistent-keepalive 25

    rm -f /tmp/ns_srv.key

    ip netns exec "$NS_NAME" ip addr add "$NS_SRV_CIDR" dev "$AWG_NS_IF" 2>/dev/null || true
    ip netns exec "$NS_NAME" ip link set dev "$AWG_NS_IF" mtu "$AWG_MTU" up
    ip netns exec "$NS_NAME" ip route add "$AWG_RTR_CIDR" dev "$AWG_NS_IF" 2>/dev/null || true
    ip netns exec "$NS_NAME" ip route add default via "$VETH_H_IP" dev "$VETH_NS" 2>/dev/null || true

    ip netns exec "$NS_NAME" iptables -t nat -C POSTROUTING -o "$VETH_NS" -j MASQUERADE 2>/dev/null || \
        ip netns exec "$NS_NAME" iptables -t nat -A POSTROUTING -o "$VETH_NS" -j MASQUERADE
    ip netns exec "$NS_NAME" iptables -C FORWARD -i "$AWG_NS_IF" -o "$VETH_NS" -j ACCEPT 2>/dev/null || \
        ip netns exec "$NS_NAME" iptables -A FORWARD -i "$AWG_NS_IF" -o "$VETH_NS" -j ACCEPT
    ip netns exec "$NS_NAME" iptables -C FORWARD -i "$VETH_NS" -o "$AWG_NS_IF" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || \
        ip netns exec "$NS_NAME" iptables -A FORWARD -i "$VETH_NS" -o "$AWG_NS_IF" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT

    sysctl -w net.ipv4.conf.${VETH_HOST}.route_localnet=1 >/dev/null 2>&1 || true
    sysctl -w net.ipv4.conf.${VETH_HOST}.accept_local=1 >/dev/null 2>&1 || true
    sysctl -w net.ipv4.conf.${VETH_HOST}.rp_filter=0 >/dev/null 2>&1 || true
    sysctl -w net.ipv4.conf.utun.accept_local=1 >/dev/null 2>&1 || true
    sysctl -w net.ipv4.conf.utun.rp_filter=0 >/dev/null 2>&1 || true

    for proto in udp tcp; do
        iptables -t nat -C PREROUTING -i "$VETH_HOST" -p "$proto" --dport 53 -j DNAT --to-destination 127.0.0.1:1053 2>/dev/null || \
            iptables -t nat -I PREROUTING 1 -i "$VETH_HOST" -p "$proto" --dport 53 -j DNAT --to-destination 127.0.0.1:1053
    done

    iptables -t nat -C POSTROUTING -s 10.66.10.0/30 -j MASQUERADE 2>/dev/null || \
        iptables -t nat -A POSTROUTING -s 10.66.10.0/30 -j MASQUERADE
    iptables -C FORWARD -i "$VETH_HOST" -j ACCEPT 2>/dev/null || \
        iptables -I FORWARD 1 -i "$VETH_HOST" -j ACCEPT
    iptables -C FORWARD -o "$VETH_HOST" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || \
        iptables -I FORWARD 1 -o "$VETH_HOST" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT

    ip route replace default dev utun table 201 2>/dev/null || true
    ip route replace 10.66.10.0/30 dev "$VETH_HOST" table 201 2>/dev/null || true
    ip route replace "${VETH_N_IP}/32" dev "$VETH_HOST" 2>/dev/null || true

    ip rule del iif "$VETH_HOST" to "${VETH_H_IP}/32" lookup main priority 54 2>/dev/null || true
    ip rule del iif "$VETH_HOST" lookup 201 priority 55 2>/dev/null || true
    ip rule add iif "$VETH_HOST" to "${VETH_H_IP}/32" lookup main priority 54 2>/dev/null || true
    ip rule add iif "$VETH_HOST" lookup 201 priority 55 2>/dev/null || true

    sync_wgclient_routes
}

cleanup_ns_and_host() {
    [ -f "$ENV_FILE" ] || return 0
    . "$ENV_FILE"
    ip rule del iif "$VETH_HOST" to "${VETH_H_IP}/32" lookup main priority 54 2>/dev/null || true
    ip rule del iif "$VETH_HOST" lookup 201 priority 55 2>/dev/null || true
    ip route flush table 201 2>/dev/null || true
    for iface in $(ip -o link show 2>/dev/null | awk -F': ' '/wgclient[0-9]+/{print $2}' | cut -d'@' -f1); do
        idx=$(printf '%s\n' "$iface" | sed 's/^wgclient//')
        case "$idx" in ''|*[!0-9]*) continue ;; esac
        ip route del "${VETH_N_IP}/32" dev "$VETH_HOST" table $((1000 + idx)) 2>/dev/null || true
    done
    ip route del "${VETH_N_IP}/32" dev "$VETH_HOST" 2>/dev/null || true
    for proto in udp tcp; do
        iptables -t nat -D PREROUTING -i "$VETH_HOST" -p "$proto" --dport 53 -j DNAT --to-destination 127.0.0.1:1053 2>/dev/null || true
    done
    iptables -t nat -D POSTROUTING -s 10.66.10.0/30 -j MASQUERADE 2>/dev/null || true
    iptables -D FORWARD -i "$VETH_HOST" -j ACCEPT 2>/dev/null || true
    iptables -D FORWARD -o "$VETH_HOST" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true
    ip netns exec "$NS_NAME" ip link del dev "$AWG_NS_IF" 2>/dev/null || true
    sleep 1
    ip netns del "$NS_NAME" 2>/dev/null || true
    ip link del dev "$VETH_HOST" 2>/dev/null || true
}

start() {
    apply_ns_and_host
}

stop() {
    cleanup_ns_and_host
}

restart() {
    stop
    sleep 1
    start
}
AWGNS
chmod +x /etc/init.d/awg-ns
/etc/init.d/awg-ns enable
echo "  firewall backup: /tmp/firewall.bak (stock zones/rules preserved)"
echo "  service:        /etc/init.d/awg-ns enabled"

# =============================================================================
echo "[9/12] sysctl, reload & start ns_awg..."
# =============================================================================
for i in awg0 utun; do
    sysctl -w net.ipv4.conf.$i.accept_local=1   >/dev/null 2>&1 || true
    sysctl -w net.ipv4.conf.$i.rp_filter=0      >/dev/null 2>&1 || true
    sysctl -w net.ipv4.conf.$i.route_localnet=1 >/dev/null 2>&1 || true
done
sysctl -w net.ipv4.conf.all.route_localnet=1 >/dev/null 2>&1 || true

touch /etc/sysctl.conf
sed -i '/# BEGIN MIHOMO_SYSCTL/,/# END MIHOMO_SYSCTL/d' /etc/sysctl.conf
cat >> /etc/sysctl.conf << SYSCTL
# BEGIN MIHOMO_SYSCTL
net.ipv4.conf.all.route_localnet=1
net.ipv4.conf.awg0.accept_local=1
net.ipv4.conf.awg0.rp_filter=0
net.ipv4.conf.awg0.route_localnet=1
net.ipv4.conf.utun.accept_local=1
net.ipv4.conf.utun.rp_filter=0
net.ipv4.conf.utun.route_localnet=1
# END MIHOMO_SYSCTL
SYSCTL

timeout 30 /etc/init.d/network reload   || true
sleep 3
timeout 40 /etc/init.d/firewall reload  || true
sleep 3

sysctl -p /etc/sysctl.conf >/dev/null 2>&1 || true
ip link set up dev utun 2>/dev/null || true
ip rule add iif awg0 lookup 200 priority 50 2>/dev/null || true
ifup awg_mihomo_utun 2>/dev/null || true
sleep 2

/etc/init.d/awg-ns start
sleep 2

# =============================================================================
echo "[10/12] WebUI..."
# =============================================================================
rm -rf "$MIHOMO_DIR/ui" && mkdir -p "$MIHOMO_DIR/ui"
UI_URL="https://github.com/MetaCubeX/metacubexd/releases/latest/download/compressed-dist.tgz"
if fetch_url "$UI_URL" /tmp/ui.tgz || \
   (command -v curl >/dev/null 2>&1 && curl -fsSL -x http://127.0.0.1:7890 --max-time 40 "$UI_URL" -o /tmp/ui.tgz); then
    tar -xzf /tmp/ui.tgz -C "$MIHOMO_DIR/ui" && rm -f /tmp/ui.tgz
    /etc/init.d/mihomo restart
    sleep 3
    /etc/init.d/awg-ns restart
    echo "  WebUI: http://${LAN_IP}:9090/ui/?hostname=${LAN_IP}&port=9090"
else
    rm -f /tmp/ui.tgz; echo "  WebUI: FAILED to download"
fi

# =============================================================================
echo "[11/12] Persistence & optional console QR..."
# =============================================================================
touch /etc/sysupgrade.conf
sed -i '\#^/etc/init.d/amneziawg$#d' /etc/sysupgrade.conf
for item in /etc/mihomo /etc/amnezia /etc/sysctl.conf /etc/init.d/mihomo /etc/init.d/awg-ns /etc/hotplug.d/iface/50-awg0-rule /etc/hotplug.d/iface/51-awg-ns-wgclient; do
    grep -qxF "$item" /etc/sysupgrade.conf 2>/dev/null || echo "$item" >> /etc/sysupgrade.conf
done
echo "  sysupgrade.conf updated"

if ask_yes_no "Нарисовать QR-код для phone.conf в консоли?"; then
    if ! command -v qrencode >/dev/null 2>&1; then
        echo "  Installing qrencode..."
        opkg install qrencode >/dev/null 2>&1 || true
    fi
    if command -v qrencode >/dev/null 2>&1; then
        echo "  Внимание: на экране будет отображён PrivateKey клиента."
        echo "  Если QR не считывается — уменьшите шрифт или расширьте окно терминала."
        qrencode -t ANSIUTF8 -m 1 < "$AWG_DIR/phone.conf" 2>/dev/null || \
            qrencode -t UTF8 -m 1 < "$AWG_DIR/phone.conf" 2>/dev/null || \
            qrencode -t ASCII -m 1 < "$AWG_DIR/phone.conf"
    else
        echo "  WARN: qrencode недоступен; скачайте $AWG_DIR/phone.conf или $AWG_DIR/phone-wan.conf напрямую"
    fi
fi

# =============================================================================
echo "[12/12] Self-check..."
# =============================================================================
WAN_RULE_PORT=$(uci -q get firewall.awg_mihomo_allow_wan.dest_port || echo "$WGS_PORT")

echo ""
echo "=== Self-check ==="
echo "  phone (awg0):   srv=$AWG_SRV_CIDR  cli=$AWG_CLI_CIDR  port=${WGS_PORT}/udp  mtu=$AWG_MTU"
echo "  router (ns):    ns=$NS_NAME  srv=$NS_SRV_CIDR  rtr=$AWG_RTR_CIDR  ep=${VETH_N_IP}:${AWG_NS_PORT}"
echo "  kmod amneziawg: $(lsmod | grep -q amneziawg && echo LOADED || echo NOT)"
echo "  kmod veth:      $(lsmod | grep -q veth && echo LOADED || echo NOT)"
echo "  $AWG_IFACE:      $(ip link show "$AWG_IFACE" 2>/dev/null | grep -q UP && echo UP || echo DOWN)"
echo "  $VETH_HOST:     $(ip link show "$VETH_HOST" 2>/dev/null | grep -q UP && echo UP || echo DOWN)"
echo "  $AWG_NS_IF:     $(ip netns exec "$NS_NAME" ip link show "$AWG_NS_IF" 2>/dev/null | grep -q UP && echo UP || echo DOWN)"
echo "  mihomo:         $(pgrep -f '/usr/bin/mihomo' >/dev/null && echo RUNNING || echo DOWN)"
echo "  utun:           $(ip link show utun 2>/dev/null | grep -q UP && echo UP || echo DOWN)"
echo "  rule 50:        $(ip rule show | grep '50:' | head -1)"
echo "  rule 55:        $(ip rule show | grep '55:' | head -1)"
echo "  Allow-AWG-WAN:  $(uci -q get firewall.awg_mihomo_allow_wan.enabled || echo 0), dest_port=$WAN_RULE_PORT"
echo ""
echo "  --- table 200 (phone -> utun) ---"
ip route show table 200 | sed 's/^/    /'
echo ""
echo "  --- table 201 (router ns -> utun) ---"
ip route show table 201 | sed 's/^/    /'
echo ""
PROXY_IP=$(timeout 15 curl -x http://127.0.0.1:7890 -4 -s https://api.ipify.org 2>/dev/null || echo "TIMEOUT")
echo "  proxy IP:       $PROXY_IP"

echo ""
echo "============================================================"
echo "  SETUP COMPLETE (v9.12)"
echo "============================================================"
echo "  WebUI:          http://${LAN_IP}:9090/ui/?hostname=${LAN_IP}&port=9090"
echo "  Proxy test:     curl -x http://127.0.0.1:7890 https://api.ipify.org"
echo "  Phone (LAN):    $AWG_DIR/phone.conf      -> ${LAN_IP}:${WGS_PORT}"
echo "  Phone (WAN):    $AWG_DIR/phone-wan.conf  -> ${WAN_ENDPOINT_HOST}:${WGS_PORT}"
echo "  Router (ns):    $AWG_DIR/router.conf     -> ${VETH_N_IP}:${AWG_NS_PORT} (UI: router)"
echo "  Mihomo mode:    all traffic -> PROXY (MATCH,PROXY)"
echo "  Services:       /etc/init.d/mihomo {start|stop|restart}"
echo "                  /etc/init.d/awg-ns {start|stop|restart}"
echo "============================================================"
