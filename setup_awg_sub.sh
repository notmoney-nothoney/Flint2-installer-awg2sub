#!/bin/sh
# =============================================================================
# setup_native_awg.sh v9.7
# AmneziaWG (netifd proto) + native Mihomo, GL-MT6000 (OpenWrt 21.02)
#
# Особенности v9.7:
#   - Два симметричных клиентских профиля: 'phone' ($AWG_CLI_CIDR) и 'router'
#     ($AWG_RTR_CIDR) с раздельными ключами — в конфигах, UI и пирах awg0.
#   - Добавлен net.ipv4.conf.*.route_localnet=1 и net.ipv4.conf.all.route_localnet=1
#     для корректного DNAT DNS на 127.0.0.1:1053 (сохраняется в /etc/sysctl.conf).
#   - Исправлен формат header[User-Agent] в config.yaml (список строк для Mihomo).
#   - Чистая установка: не удаляет стоковые зоны и правила (в т.ч. docker).
#   - Без проброса awg0 -> lan; весь трафик клиентов идёт в Mihomo (MATCH,PROXY).
#   - В конфигах и UI задаётся MTU; AllowedIPs на сервере = IP клиента/32,
#     на клиенте = 0.0.0.0/0 с адресом сервера в Endpoint.
#   - Опциональный вывод QR-кода для phone.conf в консоль (в --auto везде "да").
# =============================================================================

SUB_URL="$1"
AUTO_MODE="$2"

# --- Подсеть и параметры AWG -------------------------------------------------
AWG_SRV_IP="${AWG_SRV_IP:-10.66.0.1}"
AWG_CLI_IP="${AWG_CLI_IP:-10.66.0.2}"
AWG_RTR_IP="${AWG_RTR_IP:-10.66.0.3}"
AWG_SRV_CIDR="${AWG_SRV_CIDR:-${AWG_SRV_IP}/32}"
AWG_CLI_CIDR="${AWG_CLI_CIDR:-${AWG_CLI_IP}/32}"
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
    # $1 = вопрос. Возврат 0 (yes) / 1 (no). В --auto по умолчанию всегда yes (0).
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

write_client_uci_and_conf() {
    # $1=section_id $2=name $3=cidr $4=priv $5=pub $6=prefix_file
    local sec_id="$1"
    local cname="$2"
    local ccidr="$3"
    local cpriv="$4"
    local cpub="$5"
    local fprefix="$6"

    uci -q delete "wireguard.$sec_id"
    uci set "wireguard.$sec_id='peers'"
    uci set "wireguard.$sec_id.group_id='9901'"
    uci set "wireguard.$sec_id.name='$cname'"
    uci set "wireguard.$sec_id.address_v4=$ccidr"
    uci set "wireguard.$sec_id.private_key=$cpriv"
    uci set "wireguard.$sec_id.public_key=$SRV_PUB"
    uci set "wireguard.$sec_id.end_point=${LAN_IP}:${WGS_PORT}"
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
Endpoint = ${LAN_IP}:${WGS_PORT}
PersistentKeepalive = 25
PublicKey = $SRV_PUB
CLIENT_CONF
    chmod 600 "$AWG_DIR/${fprefix}.conf"

    sed "s|^Endpoint = .*|Endpoint = ${WAN_ENDPOINT_HOST}:${WGS_PORT}|" \
        "$AWG_DIR/${fprefix}.conf" > "$AWG_DIR/${fprefix}-wan.conf"
    chmod 600 "$AWG_DIR/${fprefix}-wan.conf"

    if [ ! -s "$AWG_DIR/${fprefix}-wan.conf" ]; then
        echo "  ERROR: не удалось создать $AWG_DIR/${fprefix}-wan.conf"
        exit 1
    fi
}

# =============================================================================
echo "[1/12] Dependencies & AWG check..."
# =============================================================================
opkg update >/dev/null 2>&1
opkg install curl ca-bundle coreutils-nohup kmod-tun jq >/dev/null 2>&1

AWG_MISSING=0
opkg list-installed 2>/dev/null | grep -q '^kmod-amneziawg ' || AWG_MISSING=1
opkg list-installed 2>/dev/null | grep -q '^amneziawg-tools ' || AWG_MISSING=1
[ -f /lib/netifd/proto/amneziawg.sh ] || AWG_MISSING=1
command -v awg >/dev/null 2>&1 || AWG_MISSING=1

if [ "$AWG_MISSING" = "1" ]; then
    echo "  WARN: не все компоненты AmneziaWG установлены"
    opkg list-installed 2>/dev/null | grep -q '^kmod-amneziawg ' || echo "        - kmod-amneziawg: MISSING"
    opkg list-installed 2>/dev/null | grep -q '^amneziawg-tools ' || echo "        - amneziawg-tools: MISSING"
    [ -f /lib/netifd/proto/amneziawg.sh ] || echo "        - /lib/netifd/proto/amneziawg.sh: MISSING"
    command -v awg >/dev/null 2>&1 || echo "        - /usr/bin/awg: MISSING"

    if ask_yes_no "Установить AmneziaWG через amneziawg-install.sh?"; then
        echo "  Installing AmneziaWG via community script..."
        INSTALL_URL="https://raw.githubusercontent.com/Slava-Shchipunov/awg-openwrt/refs/heads/master/amneziawg-install.sh"
        if [ "$AUTO_MODE" = "--auto" ]; then
            if ! fetch_url "$INSTALL_URL" /tmp/amneziawg-install.sh || ! sh /tmp/amneziawg-install.sh < /dev/null; then
                echo "  WARN: amneziawg-install.sh завершился с ошибкой — проверьте вручную"
            fi
        else
            if ! fetch_url "$INSTALL_URL" /tmp/amneziawg-install.sh || ! sh /tmp/amneziawg-install.sh; then
                echo "  WARN: amneziawg-install.sh завершился с ошибкой — проверьте вручную"
            fi
        fi
        rm -f /tmp/amneziawg-install.sh

        opkg list-installed 2>/dev/null | grep -q '^kmod-amneziawg ' || { echo "ERROR: kmod-amneziawg так и не установился"; exit 1; }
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
echo "  kmod:     $(opkg list-installed | awk '/^kmod-amneziawg / {print $3}')"
echo "  tools:    $(opkg list-installed | awk '/^amneziawg-tools / {print $3}')"

modprobe amneziawg 2>/dev/null || true
sleep 1
lsmod | grep -q amneziawg && echo "  module:   loaded" || echo "  module:   WARN not loaded"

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
echo "  AWG srv:  $AWG_SRV_CIDR  (phone $AWG_CLI_CIDR, router $AWG_RTR_CIDR, MTU $AWG_MTU)"

# --- Проверка и выбор порта -------------------------------------------------
if port_busy "$WGS_PORT" && ip link show "$AWG_IFACE" >/dev/null 2>&1; then
    echo "  port $WGS_PORT/udp занят, но обнаружен $AWG_IFACE — пробую освободить..."
    ifdown "$AWG_IFACE" 2>/dev/null || true
    ip link delete dev "$AWG_IFACE" 2>/dev/null || true
    sleep 2
fi

if port_busy "$WGS_PORT"; then
    echo "  WARN: порт ${WGS_PORT}/udp занят:"
    netstat -lnup 2>/dev/null | awk -v p="$WGS_PORT" '$1 ~ /^udp/ {split($4,a,":"); if (a[length(a)] == p) print "        " $0}'
    if [ "$WGS_PORT_OVERRIDE" = "1" ]; then
        echo "ERROR: WGS_PORT=$WGS_PORT задан явно и занят. Выберите другой."
        exit 1
    fi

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
SRV_PRIV=$(timeout 10 "$AWG_BIN" genkey)
SRV_PUB=$(printf '%s\n' "$SRV_PRIV" | timeout 10 "$AWG_BIN" pubkey)

CLI_PRIV=$(timeout 10 "$AWG_BIN" genkey)
CLI_PUB=$(printf '%s\n' "$CLI_PRIV" | timeout 10 "$AWG_BIN" pubkey)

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

[Peer]
PublicKey = $RTR_PUB
AllowedIPs = $AWG_RTR_CIDR
PersistentKeepalive = 25
EOF
chmod 600 "$AWG_DIR/awg0.conf"
echo "  reference: $AWG_DIR/awg0.conf (srv $AWG_SRV_CIDR, phone $AWG_CLI_CIDR, router $AWG_RTR_CIDR, port $WGS_PORT)"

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

uci set network.awg0_router='amneziawg_awg0'
uci set network.awg0_router.public_key="$RTR_PUB"
uci set network.awg0_router.allowed_ips="$AWG_RTR_CIDR"
uci set network.awg0_router.persistent_keepalive='25'
uci set network.awg0_router.route_allowed_ips='1'

uci commit network
ifup "$AWG_IFACE"
sleep 3

if ! "$AWG_BIN" show "$AWG_IFACE" 2>/dev/null | grep -qF "$AWG_CLI_IP"; then
    echo "  ERROR: peer phone ($AWG_CLI_IP) not registered"
    "$AWG_BIN" show "$AWG_IFACE"
    exit 1
fi
if ! "$AWG_BIN" show "$AWG_IFACE" 2>/dev/null | grep -qF "$AWG_RTR_IP"; then
    echo "  ERROR: peer router ($AWG_RTR_IP) not registered"
    "$AWG_BIN" show "$AWG_IFACE"
    exit 1
fi
ACTUAL_PORT=$("$AWG_BIN" show "$AWG_IFACE" 2>/dev/null | awk '/listening port:/{print $3}')
if [ -n "$ACTUAL_PORT" ] && [ "$ACTUAL_PORT" != "$WGS_PORT" ]; then
    echo "  WARN: awg0 слушает на $ACTUAL_PORT, ожидался $WGS_PORT"
    WGS_PORT="$ACTUAL_PORT"
fi
echo "  $AWG_IFACE: UP (peers $AWG_CLI_CIDR & $AWG_RTR_CIDR, port $WGS_PORT)"
pause_step "awg0 up"

# =============================================================================
echo "[5/12] UI profiles + phone.conf & router.conf generation..."
# =============================================================================
uci -q delete wireguard.group_9901

uci set wireguard.group_9901='groups'
uci set wireguard.group_9901.group_type='2'
uci set wireguard.group_9901.auth_type='0'
uci set wireguard.group_9901.group_name='AWG Clients'

WAN_IP_TMP=$(ip -4 addr show "$WAN_IFACE" 2>/dev/null | awk '/inet /{print $2; exit}' | cut -d/ -f1)
WAN_ENDPOINT_HOST="${WAN_IP_TMP:-<ВНЕШНИЙ_IP_ИЛИ_DDNS>}"

write_client_uci_and_conf "peer_9901" "phone"  "$AWG_CLI_CIDR" "$CLI_PRIV" "$CLI_PUB" "phone"
write_client_uci_and_conf "peer_9902" "router" "$AWG_RTR_CIDR" "$RTR_PRIV" "$RTR_PUB" "router"
uci commit wireguard

echo "  UI profile 'phone'  -> Address $AWG_CLI_CIDR, Endpoint ${LAN_IP}:${WGS_PORT}, MTU $AWG_MTU, AllowedIPs 0.0.0.0/0"
echo "  UI profile 'router' -> Address $AWG_RTR_CIDR, Endpoint ${LAN_IP}:${WGS_PORT}, MTU $AWG_MTU, AllowedIPs 0.0.0.0/0"
echo "  phone.conf:     ${LAN_IP}:${WGS_PORT} (MTU=$AWG_MTU)"
echo "  router.conf:    ${LAN_IP}:${WGS_PORT} (MTU=$AWG_MTU)"
case "$WAN_IP_TMP" in
    10.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*|192.168.*|100.6[4-9].*|100.[7-9][0-9].*|100.1[01][0-9].*|100.12[0-7].*)
        echo "  WAN configs:    $WAN_IP_TMP:${WGS_PORT} (WARN: приватный/CGNAT — снаружи не пустит)" ;;
    "") echo "  WAN configs:    <ВНЕШНИЙ_IP_ИЛИ_DDNS>:${WGS_PORT} (WARN: WAN IP не определён)" ;;
    *)  echo "  WAN configs:    $WAN_IP_TMP:${WGS_PORT} (MTU=$AWG_MTU)" ;;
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
echo "  hotplug:  /etc/hotplug.d/iface/50-awg0-rule"

# =============================================================================
echo "[8/12] Routing & firewall (clean add, preserving stock & docker rules)..."
# =============================================================================
cp -f /etc/config/firewall /tmp/firewall.bak 2>/dev/null || true

for s in awg_mihomo_utun awg_mihomo_rt_peer_main awg_mihomo_rt_peer_router awg_mihomo_rt_peer_200 awg_mihomo_rt_utun; do
    uci -q delete "network.$s"
done

uci set network.awg_mihomo_utun='interface'
uci set network.awg_mihomo_utun.proto='none'
uci set network.awg_mihomo_utun.device='utun'
uci set network.awg_mihomo_utun.auto='0'

uci set network.awg_mihomo_rt_peer_main='route'
uci set network.awg_mihomo_rt_peer_main.interface="$AWG_IFACE"
uci set network.awg_mihomo_rt_peer_main.target="$AWG_CLI_CIDR"

uci set network.awg_mihomo_rt_peer_router='route'
uci set network.awg_mihomo_rt_peer_router.interface="$AWG_IFACE"
uci set network.awg_mihomo_rt_peer_router.target="$AWG_RTR_CIDR"

uci set network.awg_mihomo_rt_peer_200='route'
uci set network.awg_mihomo_rt_peer_200.interface="$AWG_IFACE"
uci set network.awg_mihomo_rt_peer_200.target="$AWG_CLI_CIDR"
uci set network.awg_mihomo_rt_peer_200.table='200'

uci set network.awg_mihomo_rt_utun='route'
uci set network.awg_mihomo_rt_utun.interface='awg_mihomo_utun'
uci set network.awg_mihomo_rt_utun.target='0.0.0.0/0'
uci set network.awg_mihomo_rt_utun.table='200'

uci commit network

# Удаляем только собственные секции с префиксом awg_mihomo_ (стоковые зоны и docker не трогаем)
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
echo "  firewall backup: /tmp/firewall.bak (stock zones/rules preserved)"

# =============================================================================
echo "[9/12] sysctl & reload..."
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
    echo "  WebUI: http://${LAN_IP}:9090/ui/?hostname=${LAN_IP}&port=9090"
else
    rm -f /tmp/ui.tgz; echo "  WebUI: FAILED to download"
fi

# =============================================================================
echo "[11/12] Persistence & optional console QR..."
# =============================================================================
touch /etc/sysupgrade.conf
sed -i '\#^/etc/init.d/amneziawg$#d' /etc/sysupgrade.conf
for item in /etc/mihomo /etc/amnezia /etc/sysctl.conf /etc/init.d/mihomo /etc/hotplug.d/iface/50-awg0-rule; do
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
echo "  AWG subnet:     srv=$AWG_SRV_CIDR  phone=$AWG_CLI_CIDR  router=$AWG_RTR_CIDR  mtu=$AWG_MTU"
echo "  AllowedIPs:     srv peers=$AWG_CLI_CIDR & $AWG_RTR_CIDR  cli=0.0.0.0/0 (Endpoint in conf/UI)"
echo "  kmod amneziawg: $(lsmod | grep -q amneziawg && echo LOADED || echo NOT)"
echo "  $AWG_IFACE:      $(ip link show "$AWG_IFACE" 2>/dev/null | grep -q UP && echo UP || echo DOWN)"
echo "  listen port:    $("$AWG_BIN" show "$AWG_IFACE" 2>/dev/null | awk '/listening port:/{print $3}') (запрошен $WGS_PORT)"
echo "  peer:           $("$AWG_BIN" show "$AWG_IFACE" 2>/dev/null | grep -c '^peer:') peer(s)"
echo "  handshake:      $("$AWG_BIN" show "$AWG_IFACE" 2>/dev/null | grep -c 'latest handshake')"
echo "  mihomo:         $(pgrep -f '/usr/bin/mihomo' >/dev/null && echo RUNNING || echo DOWN)"
echo "  utun:           $(ip link show utun 2>/dev/null | grep -q UP && echo UP || echo DOWN)"
echo "  rule 50:        $(ip rule show | grep '50:' | head -1)"
echo "  Allow-AWG-WAN:  $(uci -q get firewall.awg_mihomo_allow_wan.enabled || echo 0), dest_port=$WAN_RULE_PORT"
echo ""
echo "  --- table 200 ---"
ip route show table 200 | sed 's/^/    /'
echo ""
PROXY_IP=$(timeout 15 curl -x http://127.0.0.1:7890 -4 -s https://api.ipify.org 2>/dev/null || echo "TIMEOUT")
echo "  proxy IP:       $PROXY_IP"

echo ""
echo "============================================================"
echo "  SETUP COMPLETE (v9.7)"
echo "============================================================"
echo "  WebUI:          http://${LAN_IP}:9090/ui/?hostname=${LAN_IP}&port=9090"
echo "  Proxy test:     curl -x http://127.0.0.1:7890 https://api.ipify.org"
echo "  AWG subnet:     srv $AWG_SRV_CIDR, phone $AWG_CLI_CIDR, router $AWG_RTR_CIDR, MTU $AWG_MTU"
echo "  AWG port:       ${WGS_PORT}/udp"
echo "  Phone (LAN):    $AWG_DIR/phone.conf      -> ${LAN_IP}:${WGS_PORT}"
echo "  Phone (WAN):    $AWG_DIR/phone-wan.conf  -> ${WAN_ENDPOINT_HOST}:${WGS_PORT}"
echo "  Router (LAN):   $AWG_DIR/router.conf     -> ${LAN_IP}:${WGS_PORT}"
echo "  Router (WAN):   $AWG_DIR/router-wan.conf -> ${WAN_ENDPOINT_HOST}:${WGS_PORT}"
echo "  Mihomo mode:    all traffic -> PROXY (MATCH,PROXY)"
echo "  Services:       /etc/init.d/mihomo {start|stop|restart}"
echo "                  $AWG_BIN show $AWG_IFACE"
echo "  UI profiles:    VPN -> WireGuard Client -> phone & router"
echo "============================================================"
