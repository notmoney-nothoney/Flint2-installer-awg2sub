Вот обновлённый `setup_awg_sub.sh` с **общими, понятными инженерными комментариями на английском** (описывающими назначение блоков, переменных, функций и сетевых компонентов без привязки к текущим правкам), исходным шаблоном `config.yaml` в блоке `[6/12]`, единым `$AWG_MTU`, увеличенными сокетными буферами в `sysctl` и доработанным блоком `[10/12] WebUI`:

```sh
#!/bin/sh
# =============================================================================
# setup_awg_sub.sh
# Deploys AmneziaWG 2.0 on the main interface ('awg2sub' for phone / phone-wan),
# simplified AWG inside an isolated network namespace ('a2s_ns' for router),
# and Mihomo TUN/DNS/proxy routing on GL-MT6000 (OpenWrt 21.02).
# =============================================================================

SUB_URL="$1"
AUTO_MODE="$2"

# Enable non-interactive mode when requested via CLI argument
case "$AUTO_MODE" in
    --auto|-auto|auto) IS_AUTO=1 ;;
    *) IS_AUTO=0 ;;
esac

# Primary AmneziaWG 2.0 interface serving mobile/WAN client profiles
AWG_IFACE="${AWG_IFACE:-awg2sub}"

# Isolated network namespace and veth pair for router-side AWG traffic
NS_NAME="${NS_NAME:-ns_awg2sub}"
VETH_HOST="${VETH_HOST:-veth_a2s_h}"
VETH_NS="${VETH_NS:-veth_a2s_n}"
AWG_NS_IF="${AWG_NS_IF:-a2s_ns}"
AWG_NS_PORT="${AWG_NS_PORT:-51822}"

# Mihomo TUN device, working directory, and local listeners
MIHOMO_TUN_IF="${MIHOMO_TUN_IF:-a2s_tun}"
MIHOMO_DIR="${MIHOMO_DIR:-/etc/mihomo}"
MIHOMO_MIXED_PORT="${MIHOMO_MIXED_PORT:-7890}"
MIHOMO_API_PORT="${MIHOMO_API_PORT:-9090}"
MIHOMO_DNS_PORT="${MIHOMO_DNS_PORT:-1053}"

# Policy routing table IDs for phone and namespace traffic
PHONE_RT_TABLE="${PHONE_RT_TABLE:-200}"
NS_RT_TABLE="${NS_RT_TABLE:-201}"

# Point-to-point addressing for main AWG interface and client peer
AWG_SRV_IP="${AWG_SRV_IP:-10.66.0.1}"
AWG_CLI_IP="${AWG_CLI_IP:-10.66.0.2}"
AWG_SRV_CIDR="${AWG_SRV_CIDR:-${AWG_SRV_IP}/32}"
AWG_CLI_CIDR="${AWG_CLI_CIDR:-${AWG_CLI_IP}/32}"

# Addressing across veth link and namespace AWG peer
VETH_H_IP="${VETH_H_IP:-10.66.10.1}"
VETH_N_IP="${VETH_N_IP:-10.66.10.2}"
NS_SRV_IP="${NS_SRV_IP:-10.66.1.1}"
AWG_RTR_IP="${AWG_RTR_IP:-10.66.1.3}"
NS_SRV_CIDR="${NS_SRV_CIDR:-${NS_SRV_IP}/32}"
AWG_RTR_CIDR="${AWG_RTR_CIDR:-${AWG_RTR_IP}/32}"

# Shared MTU and DNS server used across tunnel interfaces and generated profiles
AWG_MTU="${AWG_MTU:-1340}"
AWG_DNS="${AWG_DNS:-1.1.1.1}"

AWG_DIR="/etc/amnezia"
WGS_PORT="${WGS_PORT:-51821}"
WGS_PORT_OVERRIDE="${WGS_PORT_OVERRIDE:-0}"
WGS_PORT_CANDIDATES="51821 51830 51840 51850 51900 51910"

# --- AmneziaWG 2.0 obfuscation parameters for main iface and phone profiles ---
AWG_JC="${AWG_JC:-8}"
AWG_JMIN="${AWG_JMIN:-200}"
AWG_JMAX="${AWG_JMAX:-800}"
AWG_S1="${AWG_S1:-85}"
AWG_S2="${AWG_S2:-120}"
AWG_S3="${AWG_S3:-60}"
AWG_S4="${AWG_S4:-16}"
AWG_H1="${AWG_H1:-100000000-100010000}"
AWG_H2="${AWG_H2:-600000000-600010000}"
AWG_H3="${AWG_H3:-1100000000-1100010000}"
AWG_H4="${AWG_H4:-1600000000-1600010000}"
AWG_I1="${AWG_I1:-<r 2><b 0xf04507f6a9061838e35985a72bbf70879238226ebaeca22478c0d5710fa6><rc 60><b 0x15c629f187a1097f914f3291c54fa646b2203719f7685184cf99f3a6abbd>}"

# --- Simplified AWG parameters for namespace and router peer ---
AWG_NS_JC="${AWG_NS_JC:-3}"
AWG_NS_JMIN="${AWG_NS_JMIN:-50}"
AWG_NS_JMAX="${AWG_NS_JMAX:-1000}"
AWG_NS_S1="${AWG_NS_S1:-75}"
AWG_NS_S2="${AWG_NS_S2:-75}"
AWG_NS_S3="${AWG_NS_S3:-}"
AWG_NS_S4="${AWG_NS_S4:-}"
AWG_NS_H1="${AWG_NS_H1:-1234567891}"
AWG_NS_H2="${AWG_NS_H2:-1234567892}"
AWG_NS_H3="${AWG_NS_H3:-1234567893}"
AWG_NS_H4="${AWG_NS_H4:-1234567894}"
AWG_NS_I1="${AWG_NS_I1:-}"

[ -z "$SUB_URL" ] && { echo "Usage: sh $0 \"<SUB_URL>\" [--auto]"; exit 1; }

# Validate Linux interface name length limit (IFNAMSIZ - 1 = 15 characters)
check_ifname_len() {
    local name="$1"
    local len
    len=$(printf '%s' "$name" | wc -c)
    if [ "$len" -gt 15 ]; then
        echo "ERROR: interface name '$name' is ${len} chars (max 15)"
        exit 1
    fi
}

check_ifname_len "$AWG_IFACE"
check_ifname_len "$VETH_HOST"
check_ifname_len "$VETH_NS"
check_ifname_len "$AWG_NS_IF"
check_ifname_len "$MIHOMO_TUN_IF"

# Prompt before continuing unless running in automated mode
pause_step() {
    [ "$IS_AUTO" -eq 1 ] && return 0
    printf "\n>>> [PAUSE] %s (Enter=continue, q=abort): " "$1"
    read -r a; case "$a" in q|Q) echo "Aborted."; exit 0 ;; esac
}

# Ask a binary confirmation question in interactive mode
ask_yes_no() {
    [ "$IS_AUTO" -eq 1 ] && return 0
    printf "%s [Y/n]: " "$1"
    read -r a
    case "$a" in n|N|no|NO) return 1 ;; *) return 0 ;; esac
}

# Check whether a UDP port is already bound on the host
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

# Download a remote file using curl or wget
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

# Apply extra AWG 2.0 parameters (S3, S4, I1) directly to the live interface
apply_awg2_extra_params() {
    local bin="$1"
    local ifc="$2"
    [ -n "$AWG_S3" ] && "$bin" set "$ifc" s3 "$AWG_S3" 2>/dev/null || true
    [ -n "$AWG_S4" ] && "$bin" set "$ifc" s4 "$AWG_S4" 2>/dev/null || true
    [ -n "$AWG_I1" ] && "$bin" set "$ifc" i1 "$AWG_I1" 2>/dev/null || true
}

# Configure policy routing rules, TUN routes, namespace DNS, and DNS interception
apply_phone_routing_and_dns() {
    ip rule add iif "$AWG_IFACE" lookup "$PHONE_RT_TABLE" priority 50 2>/dev/null || true
    if ip link show "$MIHOMO_TUN_IF" >/dev/null 2>&1; then
        ip link set dev "$MIHOMO_TUN_IF" mtu "$AWG_MTU" up 2>/dev/null || true
        ip route replace default dev "$MIHOMO_TUN_IF" table "$PHONE_RT_TABLE" 2>/dev/null || true
        ip route replace default dev "$MIHOMO_TUN_IF" table "$NS_RT_TABLE" 2>/dev/null || true
    fi
    if ip netns list 2>/dev/null | grep -q "^${NS_NAME}\b"; then
        ip netns exec "$NS_NAME" sh -c "printf 'nameserver %s\nsearch lan\n' \"$VETH_H_IP\" > /etc/resolv.conf" 2>/dev/null || true
    fi
    for p in udp tcp; do
        iptables -w -t nat -C PREROUTING -i "$AWG_IFACE" -p "$p" --dport 53 -j DNAT --to-destination "127.0.0.1:${MIHOMO_DNS_PORT}" 2>/dev/null || \
            iptables -w -t nat -I PREROUTING 1 -i "$AWG_IFACE" -p "$p" --dport 53 -j DNAT --to-destination "127.0.0.1:${MIHOMO_DNS_PORT}" 2>/dev/null || true
    done
}

# Remove stale script-generated peer sections from /etc/config/wireguard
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

# Write UCI peer entry and generate client configuration file(s)
write_client_uci_and_conf() {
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
    local p_jc="${11}"
    local p_jmin="${12}"
    local p_jmax="${13}"
    local p_s1="${14}"
    local p_s2="${15}"
    local p_s3="${16}"
    local p_s4="${17}"
    local p_h1="${18}"
    local p_h2="${19}"
    local p_h3="${20}"
    local p_h4="${21}"
    local p_i1="${22}"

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
    uci set "wireguard.$sec_id.jc=$p_jc"
    uci set "wireguard.$sec_id.jmin=$p_jmin"
    uci set "wireguard.$sec_id.jmax=$p_jmax"
    uci set "wireguard.$sec_id.s1=$p_s1"
    uci set "wireguard.$sec_id.s2=$p_s2"
    [ -n "$p_s3" ] && uci set "wireguard.$sec_id.s3=$p_s3"
    [ -n "$p_s4" ] && uci set "wireguard.$sec_id.s4=$p_s4"
    uci set "wireguard.$sec_id.h1=$p_h1"
    uci set "wireguard.$sec_id.h2=$p_h2"
    uci set "wireguard.$sec_id.h3=$p_h3"
    uci set "wireguard.$sec_id.h4=$p_h4"
    [ -n "$p_i1" ] && uci set "wireguard.$sec_id.i1=$p_i1"

    {
        cat << CLIENT_CONF
[Interface]
Address = $ccidr
PrivateKey = $cpriv
DNS = $AWG_DNS
MTU = $AWG_MTU
Jc = $p_jc
Jmin = $p_jmin
Jmax = $p_jmax
S1 = $p_s1
S2 = $p_s2
CLIENT_CONF
        [ -n "$p_s3" ] && printf 'S3 = %s\n' "$p_s3"
        [ -n "$p_s4" ] && printf 'S4 = %s\n' "$p_s4"
        cat << CLIENT_H
H1 = $p_h1
H2 = $p_h2
H3 = $p_h3
H4 = $p_h4
CLIENT_H
        [ -n "$p_i1" ] && printf 'I1 = %s\n' "$p_i1"
        cat << CLIENT_PEER

[Peer]
AllowedIPs = 0.0.0.0/0
Endpoint = ${ep_ip}:${ep_port}
PersistentKeepalive = 25
PublicKey = $spub
CLIENT_PEER
    } > "$AWG_DIR/${fprefix}.conf"
    chmod 600 "$AWG_DIR/${fprefix}.conf"

    if [ "$wan_mode" = "1" ]; then
        sed "s|^Endpoint = .*|Endpoint = ${WAN_ENDPOINT_HOST}:${ep_port}|" \
            "$AWG_DIR/${fprefix}.conf" > "$AWG_DIR/${fprefix}-wan.conf"
        chmod 600 "$AWG_DIR/${fprefix}-wan.conf"
        [ -s "$AWG_DIR/${fprefix}-wan.conf" ] || { echo "ERROR: failed to create $AWG_DIR/${fprefix}-wan.conf"; exit 1; }
    fi
}

# Install required packages, verify AmneziaWG availability, and select a free UDP port
echo "[1/12] Dependencies & AWG check..."
opkg update >/dev/null 2>&1
opkg install curl ca-bundle coreutils-nohup kmod-tun kmod-veth jq >/dev/null 2>&1

AWG_MISSING=0
opkg list-installed 2>/dev/null | grep -q '^kmod-amneziawg ' || AWG_MISSING=1
opkg list-installed 2>/dev/null | grep -q '^amneziawg-tools ' || AWG_MISSING=1
[ -f /lib/netifd/proto/amneziawg.sh ] || AWG_MISSING=1
command -v awg >/dev/null 2>&1 || AWG_MISSING=1

if [ "$AWG_MISSING" = "1" ]; then
    if ask_yes_no "Install AmneziaWG via amneziawg-install.sh?"; then
        INSTALL_URL="https://raw.githubusercontent.com/Slava-Shchipunov/awg-openwrt/refs/heads/master/amneziawg-install.sh"
        fetch_url "$INSTALL_URL" /tmp/amneziawg-install.sh || true
        if [ "$IS_AUTO" -eq 1 ]; then
            sh /tmp/amneziawg-install.sh < /dev/null || true
        else
            sh /tmp/amneziawg-install.sh || true
        fi
        rm -f /tmp/amneziawg-install.sh
        opkg list-installed 2>/dev/null | grep -q '^kmod-amneziawg ' || { echo "ERROR: kmod-amneziawg not installed"; exit 1; }
        command -v awg >/dev/null 2>&1 || { echo "ERROR: awg binary missing"; exit 1; }
        [ -f /lib/netifd/proto/amneziawg.sh ] || { echo "ERROR: amneziawg netifd proto missing"; exit 1; }
    else
        echo "ERROR: AmneziaWG not installed"
        exit 1
    fi
fi

AWG_BIN=$(command -v awg || command -v wg)
[ -z "$AWG_BIN" ] && { echo "ERROR: awg/wg binary not found"; exit 1; }

modprobe amneziawg 2>/dev/null || true
modprobe veth 2>/dev/null || true
sleep 1

# Disable legacy standalone init script if present so netifd manages the interface
if [ -f /etc/init.d/amneziawg ]; then
    /etc/init.d/amneziawg stop    2>/dev/null || true
    /etc/init.d/amneziawg disable 2>/dev/null || true
    rm -f /etc/init.d/amneziawg
fi

LAN_IP=$(uci -q get network.lan.ipaddr || echo "192.168.8.1")
WAN_IFACE=$(ip route show default | awk '/default/ {print $5; exit}')
[ -z "$WAN_IFACE" ] && WAN_IFACE=$(uci -q get network.wan.device || echo "pppoe-wan")

if port_busy "$WGS_PORT" && ip link show "$AWG_IFACE" >/dev/null 2>&1; then
    ifdown "$AWG_IFACE" >/dev/null 2>&1 || true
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
    [ -z "$NEW_PORT" ] && { echo "ERROR: all candidate ports busy ($WGS_PORT_CANDIDATES)"; exit 1; }
    if [ "$IS_AUTO" -eq 1 ]; then
        WGS_PORT="$NEW_PORT"
    else
        printf "Port [%s]: " "$NEW_PORT"
        read -r USER_PORT
        [ -n "$USER_PORT" ] && NEW_PORT="$USER_PORT"
        port_busy "$NEW_PORT" && { echo "ERROR: port $NEW_PORT busy"; exit 1; }
        WGS_PORT="$NEW_PORT"
    fi
fi

# Create configuration and hotplug directories
echo "[2/12] Preparing directories..."
mkdir -p "$MIHOMO_DIR" "$AWG_DIR" /etc/hotplug.d/iface

# Generate keypairs for main AWG interface and isolated namespace/router link
echo "[3/12] Generating keys & reference configs..."
SRV_PRIV=$(timeout 10 "$AWG_BIN" genkey)
SRV_PUB=$(printf '%s\n' "$SRV_PRIV" | timeout 10 "$AWG_BIN" pubkey)
CLI_PRIV=$(timeout 10 "$AWG_BIN" genkey)
CLI_PUB=$(printf '%s\n' "$CLI_PRIV" | timeout 10 "$AWG_BIN" pubkey)
NS_SRV_PRIV=$(timeout 10 "$AWG_BIN" genkey)
NS_SRV_PUB=$(printf '%s\n' "$NS_SRV_PRIV" | timeout 10 "$AWG_BIN" pubkey)
RTR_PRIV=$(timeout 10 "$AWG_BIN" genkey)
RTR_PUB=$(printf '%s\n' "$RTR_PRIV" | timeout 10 "$AWG_BIN" pubkey)

{
    cat << EOF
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
EOF
    [ -n "$AWG_S3" ] && printf 'S3 = %s\n' "$AWG_S3"
    [ -n "$AWG_S4" ] && printf 'S4 = %s\n' "$AWG_S4"
    cat << EOF
H1 = $AWG_H1
H2 = $AWG_H2
H3 = $AWG_H3
H4 = $AWG_H4
EOF
    [ -n "$AWG_I1" ] && printf 'I1 = %s\n' "$AWG_I1"
    cat << EOF

[Peer]
PublicKey = $CLI_PUB
AllowedIPs = $AWG_CLI_CIDR
PersistentKeepalive = 25
EOF
} > "$AWG_DIR/${AWG_IFACE}.conf"
chmod 600 "$AWG_DIR/${AWG_IFACE}.conf"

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
AWG_JC="$AWG_NS_JC"
AWG_JMIN="$AWG_NS_JMIN"
AWG_JMAX="$AWG_NS_JMAX"
AWG_S1="$AWG_NS_S1"
AWG_S2="$AWG_NS_S2"
AWG_S3="$AWG_NS_S3"
AWG_S4="$AWG_NS_S4"
AWG_H1="$AWG_NS_H1"
AWG_H2="$AWG_NS_H2"
AWG_H3="$AWG_NS_H3"
AWG_H4="$AWG_NS_H4"
AWG_I1="$AWG_NS_I1"
NS_SRV_PRIV="$NS_SRV_PRIV"
RTR_PUB="$RTR_PUB"
MIHOMO_TUN_IF="$MIHOMO_TUN_IF"
MIHOMO_DNS_PORT="$MIHOMO_DNS_PORT"
NS_RT_TABLE="$NS_RT_TABLE"
NSENV
chmod 600 "$AWG_DIR/ns_awg.env"

# Configure main AmneziaWG interface in UCI and bring it up via netifd
echo "[4/12] Bringing up $AWG_IFACE via netifd + AWG 2.0 extra params..."
ifdown "$AWG_IFACE" >/dev/null 2>&1 || true
ip link delete dev "$AWG_IFACE" 2>/dev/null || true
sleep 1

uci -q delete "network.${AWG_IFACE}"
uci -q delete "network.${AWG_IFACE}_client"

uci set "network.${AWG_IFACE}=interface"
uci set "network.${AWG_IFACE}.proto=amneziawg"
uci set "network.${AWG_IFACE}.private_key=$SRV_PRIV"
uci set "network.${AWG_IFACE}.listen_port=$WGS_PORT"
uci set "network.${AWG_IFACE}.addresses=$AWG_SRV_CIDR"
uci set "network.${AWG_IFACE}.mtu=$AWG_MTU"
uci set "network.${AWG_IFACE}.awg_jc=$AWG_JC"
uci set "network.${AWG_IFACE}.awg_jmin=$AWG_JMIN"
uci set "network.${AWG_IFACE}.awg_jmax=$AWG_JMAX"
uci set "network.${AWG_IFACE}.awg_s1=$AWG_S1"
uci set "network.${AWG_IFACE}.awg_s2=$AWG_S2"
[ -n "$AWG_S3" ] && uci set "network.${AWG_IFACE}.awg_s3=$AWG_S3"
[ -n "$AWG_S4" ] && uci set "network.${AWG_IFACE}.awg_s4=$AWG_S4"
uci set "network.${AWG_IFACE}.awg_h1=$AWG_H1"
uci set "network.${AWG_IFACE}.awg_h2=$AWG_H2"
uci set "network.${AWG_IFACE}.awg_h3=$AWG_H3"
uci set "network.${AWG_IFACE}.awg_h4=$AWG_H4"
[ -n "$AWG_I1" ] && uci set "network.${AWG_IFACE}.awg_i1=$AWG_I1"

uci set "network.${AWG_IFACE}_client=amneziawg_${AWG_IFACE}"
uci set "network.${AWG_IFACE}_client.public_key=$CLI_PUB"
uci set "network.${AWG_IFACE}_client.allowed_ips=$AWG_CLI_CIDR"
uci set "network.${AWG_IFACE}_client.persistent_keepalive=25"
uci set "network.${AWG_IFACE}_client.route_allowed_ips=1"

uci commit network
ifup "$AWG_IFACE"
sleep 3

if ! "$AWG_BIN" show "$AWG_IFACE" 2>/dev/null | grep -qF "$AWG_CLI_IP"; then
    echo "ERROR: peer phone ($AWG_CLI_IP) not registered on $AWG_IFACE"
    "$AWG_BIN" show "$AWG_IFACE"
    exit 1
fi
apply_awg2_extra_params "$AWG_BIN" "$AWG_IFACE"
ACTUAL_PORT=$("$AWG_BIN" show "$AWG_IFACE" 2>/dev/null | awk '/listening port:/{print $3}')
[ -n "$ACTUAL_PORT" ] && [ "$ACTUAL_PORT" != "$WGS_PORT" ] && WGS_PORT="$ACTUAL_PORT"
pause_step "$AWG_IFACE up"

# Populate wireguard UCI group/peers and generate client profile files
echo "[5/12] UI profiles & client configs..."
sanitize_wireguard_config

uci -q delete wireguard.group_9901
uci set wireguard.group_9901=groups
uci set wireguard.group_9901.group_type=2
uci set wireguard.group_9901.auth_type=0
uci set "wireguard.group_9901.group_name=AWG2SUB"

WAN_IP_TMP=$(ip -4 addr show "$WAN_IFACE" 2>/dev/null | awk '/inet /{print $2; exit}' | cut -d/ -f1)
WAN_ENDPOINT_HOST="${WAN_IP_TMP:-<EXTERNAL_IP_OR_DDNS>}"

write_client_uci_and_conf "peer_9901" "9901" "phone" "$AWG_CLI_CIDR" "$CLI_PRIV" "$SRV_PUB" \
    "${LAN_IP}" "$WGS_PORT" "phone" "1" \
    "$AWG_JC" "$AWG_JMIN" "$AWG_JMAX" "$AWG_S1" "$AWG_S2" "$AWG_S3" "$AWG_S4" \
    "$AWG_H1" "$AWG_H2" "$AWG_H3" "$AWG_H4" "$AWG_I1"

write_client_uci_and_conf "peer_9902" "9901" "router" "$AWG_RTR_CIDR" "$RTR_PRIV" "$NS_SRV_PUB" \
    "${VETH_N_IP}" "$AWG_NS_PORT" "router" "0" \
    "$AWG_NS_JC" "$AWG_NS_JMIN" "$AWG_NS_JMAX" "$AWG_NS_S1" "$AWG_NS_S2" "$AWG_NS_S3" "$AWG_NS_S4" \
    "$AWG_NS_H1" "$AWG_NS_H2" "$AWG_NS_H3" "$AWG_NS_H4" "$AWG_NS_I1"

uci commit wireguard
pause_step "UI + client configs ready"

# Generate Mihomo configuration with TUN, fake-IP DNS, and subscription provider
echo "[6/12] Writing Mihomo config.yaml..."
rm -f "$MIHOMO_DIR"/*.dat "$MIHOMO_DIR"/country.mmdb 2>/dev/null || true

cat > "$MIHOMO_DIR/config.yaml" << YAML
mixed-port: $MIHOMO_MIXED_PORT
allow-lan: true
bind-address: '*'
mode: rule
log-level: info
external-controller: 0.0.0.0:$MIHOMO_API_PORT
external-ui: ui
interface-name: $WAN_IFACE

tun:
  enable: true
  stack: gvisor
  device: $MIHOMO_TUN_IF
  mtu: $AWG_MTU
  auto-route: false
  auto-detect-interface: false

dns:
  enable: true
  listen: 0.0.0.0:$MIHOMO_DNS_PORT
  enhanced-mode: fake-ip
  fake-ip-range: 198.18.0.1/16
  default-nameserver:
- 1.1.1.1
- 8.8.8.8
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

# Install Mihomo binary if missing, set up procd service, and install hotplug hooks
echo "[7/12] Mihomo binary + init.d + hotplug..."
if [ ! -x /usr/bin/mihomo ]; then
    MIHOMO_VER="v1.19.0"
    MIHOMO_URL="https://github.com/MetaCubeX/mihomo/releases/download/${MIHOMO_VER}/mihomo-linux-arm64-${MIHOMO_VER}.gz"
    fetch_url "$MIHOMO_URL" /tmp/mihomo.gz || { echo "ERROR: mihomo download failed"; exit 1; }
    gunzip -f /tmp/mihomo.gz && chmod +x /tmp/mihomo && mv /tmp/mihomo /usr/bin/mihomo
fi

cat > /etc/init.d/mihomo << INIT
#!/bin/sh /etc/rc.common
USE_PROCD=1
START=99
STOP=01

start_service() {
    [ ! -c /dev/net/tun ] && { mkdir -p /dev/net; mknod /dev/net/tun c 10 200; chmod 600 /dev/net/tun; }
    ip rule add iif $AWG_IFACE lookup $PHONE_RT_TABLE priority 50 2>/dev/null || true
    procd_open_instance
    procd_set_param command /usr/bin/mihomo
    procd_append_param command -d "$MIHOMO_DIR"
    procd_append_param command -f "$MIHOMO_DIR/config.yaml"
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

if ip link show "$MIHOMO_TUN_IF" >/dev/null 2>&1; then
    ip link set dev "$MIHOMO_TUN_IF" mtu "$AWG_MTU" up 2>/dev/null || true
else
    echo "WARN: $MIHOMO_TUN_IF interface not appeared"
fi

# Hotplug script for main AWG interface events
rm -f /etc/hotplug.d/iface/50-awg0-rule
cat > "/etc/hotplug.d/iface/50-${AWG_IFACE}-rule" << HOTPLUG
#!/bin/sh
[ "\$INTERFACE" = "$AWG_IFACE" ] || exit 0
case "\$ACTION" in
    ifup)
        ip rule add iif $AWG_IFACE lookup $PHONE_RT_TABLE priority 50 2>/dev/null || true
        if ip link show "$MIHOMO_TUN_IF" >/dev/null 2>&1; then
            ip link set dev "$MIHOMO_TUN_IF" mtu "$AWG_MTU" up 2>/dev/null || true
            ip route replace default dev "$MIHOMO_TUN_IF" table $PHONE_RT_TABLE 2>/dev/null || true
            ip route replace default dev "$MIHOMO_TUN_IF" table $NS_RT_TABLE 2>/dev/null || true
        fi
        if ip netns list 2>/dev/null | grep -q "^${NS_NAME}\b"; then
            ip netns exec "$NS_NAME" sh -c 'printf "nameserver %s\nsearch lan\n" "$VETH_H_IP" > /etc/resolv.conf' 2>/dev/null || true
        fi
        for p in udp tcp; do
            iptables -w -t nat -C PREROUTING -i $AWG_IFACE -p \$p --dport 53 -j DNAT --to-destination "127.0.0.1:${MIHOMO_DNS_PORT}" 2>/dev/null || \
                iptables -w -t nat -I PREROUTING 1 -i $AWG_IFACE -p \$p --dport 53 -j DNAT --to-destination "127.0.0.1:${MIHOMO_DNS_PORT}" 2>/dev/null || true
        done
        [ -n "$AWG_S3" ] && /usr/bin/awg set $AWG_IFACE s3 "$AWG_S3" 2>/dev/null || true
        [ -n "$AWG_S4" ] && /usr/bin/awg set $AWG_IFACE s4 "$AWG_S4" 2>/dev/null || true
        [ -n "$AWG_I1" ] && /usr/bin/awg set $AWG_IFACE i1 "$AWG_I1" 2>/dev/null || true
        ;;
    ifdown)
        ip rule del iif $AWG_IFACE lookup $PHONE_RT_TABLE priority 50 2>/dev/null || true
        ;;
esac
HOTPLUG
chmod +x "/etc/hotplug.d/iface/50-${AWG_IFACE}-rule"

# Hotplug script to maintain return routes into the namespace for wgclient interfaces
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

# Configure UCI routes/firewall zones and create the isolated namespace service
echo "[8/12] Routing, firewall & ns_awg service..."
cp -f /etc/config/firewall /tmp/firewall.bak 2>/dev/null || true

for s in awg_mihomo_utun awg_mihomo_rt_peer_main awg_mihomo_rt_peer_200 awg_mihomo_rt_utun; do
    uci -q delete "network.$s"
done

uci set network.awg_mihomo_utun='interface'
uci set network.awg_mihomo_utun.proto='none'
uci set network.awg_mihomo_utun.device="$MIHOMO_TUN_IF"
uci set network.awg_mihomo_utun.mtu="$AWG_MTU"
uci set network.awg_mihomo_utun.auto='0'

uci set network.awg_mihomo_rt_peer_main='route'
uci set network.awg_mihomo_rt_peer_main.interface="$AWG_IFACE"
uci set network.awg_mihomo_rt_peer_main.target="$AWG_CLI_CIDR"

uci set network.awg_mihomo_rt_peer_200='route'
uci set network.awg_mihomo_rt_peer_200.interface="$AWG_IFACE"
uci set network.awg_mihomo_rt_peer_200.target="$AWG_CLI_CIDR"
uci set network.awg_mihomo_rt_peer_200.table="$PHONE_RT_TABLE"

uci set network.awg_mihomo_rt_utun='route'
uci set network.awg_mihomo_rt_utun.interface='awg_mihomo_utun'
uci set network.awg_mihomo_rt_utun.target='0.0.0.0/0'
uci set network.awg_mihomo_rt_utun.table="$PHONE_RT_TABLE"

uci commit network

for sec in $(uci show firewall 2>/dev/null | sed -n "s/^firewall\.\(awg_mihomo_[^=]*\)=.*/\1/p" | sort -u); do
    uci -q delete "firewall.$sec"
done

uci set firewall.awg_mihomo_zone_awg='zone'
uci set firewall.awg_mihomo_zone_awg.name="$AWG_IFACE"
uci set firewall.awg_mihomo_zone_awg.network="$AWG_IFACE"
uci set firewall.awg_mihomo_zone_awg.input='ACCEPT'
uci set firewall.awg_mihomo_zone_awg.output='ACCEPT'
uci set firewall.awg_mihomo_zone_awg.forward='ACCEPT'
uci set firewall.awg_mihomo_zone_awg.masq='1'
uci set firewall.awg_mihomo_zone_awg.mtu_fix='1'

uci set firewall.awg_mihomo_zone_utun='zone'
uci set firewall.awg_mihomo_zone_utun.name="$MIHOMO_TUN_IF"
uci set firewall.awg_mihomo_zone_utun.network='awg_mihomo_utun'
uci set firewall.awg_mihomo_zone_utun.input='ACCEPT'
uci set firewall.awg_mihomo_zone_utun.output='ACCEPT'
uci set firewall.awg_mihomo_zone_utun.forward='ACCEPT'
uci set firewall.awg_mihomo_zone_utun.masq='1'
uci set firewall.awg_mihomo_zone_utun.mtu_fix='1'

uci set firewall.awg_mihomo_fwd_utun='forwarding'
uci set firewall.awg_mihomo_fwd_utun.src="$AWG_IFACE"
uci set firewall.awg_mihomo_fwd_utun.dest="$MIHOMO_TUN_IF"

uci set firewall.awg_mihomo_fwd_ret='forwarding'
uci set firewall.awg_mihomo_fwd_ret.src="$MIHOMO_TUN_IF"
uci set firewall.awg_mihomo_fwd_ret.dest="$AWG_IFACE"

for proto in udp tcp; do
    uci set "firewall.awg_mihomo_dns_${proto}=redirect"
    uci set "firewall.awg_mihomo_dns_${proto}.name=mihomo_dns_${proto}"
    uci set "firewall.awg_mihomo_dns_${proto}.src=$AWG_IFACE"
    uci set "firewall.awg_mihomo_dns_${proto}.proto=${proto}"
    uci set "firewall.awg_mihomo_dns_${proto}.src_dport=53"
    uci set "firewall.awg_mihomo_dns_${proto}.dest_ip=127.0.0.1"
    uci set "firewall.awg_mihomo_dns_${proto}.dest_port=$MIHOMO_DNS_PORT"
    uci set "firewall.awg_mihomo_dns_${proto}.target=DNAT"
    uci set "firewall.awg_mihomo_dns_${proto}.family=ipv4"
done

uci set firewall.awg_mihomo_lan_access='rule'
uci set firewall.awg_mihomo_lan_access.name='Allow-Mihomo-LAN'
uci set firewall.awg_mihomo_lan_access.src='lan'
uci set firewall.awg_mihomo_lan_access.proto='tcp udp'
uci set firewall.awg_mihomo_lan_access.dest_port="$MIHOMO_MIXED_PORT $MIHOMO_API_PORT $MIHOMO_DNS_PORT"
uci set firewall.awg_mihomo_lan_access.target='ACCEPT'

uci set firewall.awg_mihomo_allow_wan='rule'
uci set firewall.awg_mihomo_allow_wan.name='Allow-AWG-WAN'
uci set firewall.awg_mihomo_allow_wan.src='wan'
uci set firewall.awg_mihomo_allow_wan.proto='udp'
uci set firewall.awg_mihomo_allow_wan.dest_port="$WGS_PORT"
uci set firewall.awg_mihomo_allow_wan.target='ACCEPT'
uci set firewall.awg_mihomo_allow_wan.enabled='1'

uci commit firewall

# Init script managing the isolated namespace, veth link, NAT, and namespace AWG peer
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
    ip link set dev "$VETH_HOST" mtu "$AWG_MTU" up

    ip netns exec "$NS_NAME" ip addr add "${VETH_N_IP}/30" dev "$VETH_NS" 2>/dev/null || true
    ip netns exec "$NS_NAME" ip link set dev "$VETH_NS" mtu "$AWG_MTU" up
    ip netns exec "$NS_NAME" ip link set dev lo up
    ip netns exec "$NS_NAME" sh -c "printf 'nameserver %s\nsearch lan\n' \"$VETH_H_IP\" > /etc/resolv.conf" 2>/dev/null || true
    ip netns exec "$NS_NAME" sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
    ip netns exec "$NS_NAME" sysctl -w net.ipv4.conf.all.rp_filter=0 >/dev/null 2>&1 || true

    create_ns_awg_if || return 1

    printf '%s\n' "$NS_SRV_PRIV" > /tmp/ns_srv.key
    chmod 600 /tmp/ns_srv.key

    NS_SET_ARGS="private-key /tmp/ns_srv.key listen-port $AWG_NS_PORT jc $AWG_JC jmin $AWG_JMIN jmax $AWG_JMAX s1 $AWG_S1 s2 $AWG_S2"
    [ -n "$AWG_S3" ] && NS_SET_ARGS="$NS_SET_ARGS s3 $AWG_S3"
    [ -n "$AWG_S4" ] && NS_SET_ARGS="$NS_SET_ARGS s4 $AWG_S4"
    NS_SET_ARGS="$NS_SET_ARGS h1 $AWG_H1 h2 $AWG_H2 h3 $AWG_H3 h4 $AWG_H4 peer $RTR_PUB allowed-ips $AWG_RTR_CIDR persistent-keepalive 25"

    # shellcheck disable=SC2086
    ip netns exec "$NS_NAME" "$AWG_BIN" set "$AWG_NS_IF" $NS_SET_ARGS

    if [ -n "$AWG_I1" ]; then
        ip netns exec "$NS_NAME" "$AWG_BIN" set "$AWG_NS_IF" i1 "$AWG_I1" 2>/dev/null || true
    fi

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
    sysctl -w net.ipv4.conf.${MIHOMO_TUN_IF}.accept_local=1 >/dev/null 2>&1 || true
    sysctl -w net.ipv4.conf.${MIHOMO_TUN_IF}.rp_filter=0 >/dev/null 2>&1 || true

    for proto in udp tcp; do
        iptables -t nat -C PREROUTING -i "$VETH_HOST" -p "$proto" --dport 53 -j DNAT --to-destination "127.0.0.1:${MIHOMO_DNS_PORT}" 2>/dev/null || \
            iptables -t nat -I PREROUTING 1 -i "$VETH_HOST" -p "$proto" --dport 53 -j DNAT --to-destination "127.0.0.1:${MIHOMO_DNS_PORT}"
    done

    iptables -t nat -C POSTROUTING -s 10.66.10.0/30 -j MASQUERADE 2>/dev/null || \
        iptables -t nat -A POSTROUTING -s 10.66.10.0/30 -j MASQUERADE
    iptables -C FORWARD -i "$VETH_HOST" -j ACCEPT 2>/dev/null || \
        iptables -I FORWARD 1 -i "$VETH_HOST" -j ACCEPT
    iptables -C FORWARD -o "$VETH_HOST" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || \
        iptables -I FORWARD 1 -o "$VETH_HOST" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT

    ip route replace default dev "$MIHOMO_TUN_IF" table "$NS_RT_TABLE" 2>/dev/null || true
    ip route replace 10.66.10.0/30 dev "$VETH_HOST" table "$NS_RT_TABLE" 2>/dev/null || true
    ip route replace "${VETH_N_IP}/32" dev "$VETH_HOST" 2>/dev/null || true

    ip rule del iif "$VETH_HOST" to "${VETH_H_IP}/32" lookup main priority 54 2>/dev/null || true
    ip rule del iif "$VETH_HOST" lookup "$NS_RT_TABLE" priority 55 2>/dev/null || true
    ip rule add iif "$VETH_HOST" to "${VETH_H_IP}/32" lookup main priority 54 2>/dev/null || true
    ip rule add iif "$VETH_HOST" lookup "$NS_RT_TABLE" priority 55 2>/dev/null || true

    sync_wgclient_routes
}

cleanup_ns_and_host() {
    [ -f "$ENV_FILE" ] || return 0
    . "$ENV_FILE"
    ip rule del iif "$VETH_HOST" to "${VETH_H_IP}/32" lookup main priority 54 2>/dev/null || true
    ip rule del iif "$VETH_HOST" lookup "$NS_RT_TABLE" priority 55 2>/dev/null || true
    ip route flush table "$NS_RT_TABLE" 2>/dev/null || true
    for iface in $(ip -o link show 2>/dev/null | awk -F': ' '/wgclient[0-9]+/{print $2}' | cut -d'@' -f1); do
        idx=$(printf '%s\n' "$iface" | sed 's/^wgclient//')
        case "$idx" in ''|*[!0-9]*) continue ;; esac
        ip route del "${VETH_N_IP}/32" dev "$VETH_HOST" table $((1000 + idx)) 2>/dev/null || true
    done
    ip route del "${VETH_N_IP}/32" dev "$VETH_HOST" 2>/dev/null || true
    for proto in udp tcp; do
        iptables -t nat -D PREROUTING -i "$VETH_HOST" -p "$proto" --dport 53 -j DNAT --to-destination "127.0.0.1:${MIHOMO_DNS_PORT}" 2>/dev/null || true
    done
    iptables -t nat -D POSTROUTING -s 10.66.10.0/30 -j MASQUERADE 2>/dev/null || true
    iptables -D FORWARD -i "$VETH_HOST" -j ACCEPT 2>/dev/null || true
    iptables -D FORWARD -o "$VETH_HOST" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true
    ip netns exec "$NS_NAME" ip link del dev "$AWG_NS_IF" 2>/dev/null || true
    sleep 1
    ip netns del "$NS_NAME" 2>/dev/null || true
    ip link del dev "$VETH_HOST" 2>/dev/null || true
}

start() { apply_ns_and_host; }
stop() { cleanup_ns_and_host; }
restart() { stop; sleep 1; start; }
AWGNS
chmod +x /etc/init.d/awg-ns
/etc/init.d/awg-ns enable

# Apply kernel network parameters, reload network/firewall, and start awg-ns
echo "[9/12] sysctl, reload & start ns_awg..."
for i in "$AWG_IFACE" "$MIHOMO_TUN_IF"; do
    sysctl -w net.ipv4.conf.$i.accept_local=1   >/dev/null 2>&1 || true
    sysctl -w net.ipv4.conf.$i.rp_filter=0      >/dev/null 2>&1 || true
    sysctl -w net.ipv4.conf.$i.route_localnet=1 >/dev/null 2>&1 || true
done
sysctl -w net.ipv4.conf.all.route_localnet=1 >/dev/null 2>&1 || true
sysctl -w net.core.rmem_max=2621440 >/dev/null 2>&1 || true
sysctl -w net.core.wmem_max=2621440 >/dev/null 2>&1 || true

touch /etc/sysctl.conf
sed -i '/# BEGIN MIHOMO_SYSCTL/,/# END MIHOMO_SYSCTL/d' /etc/sysctl.conf
cat >> /etc/sysctl.conf << SYSCTL
# BEGIN MIHOMO_SYSCTL
net.ipv4.conf.all.route_localnet=1
net.ipv4.conf.${AWG_IFACE}.accept_local=1
net.ipv4.conf.${AWG_IFACE}.rp_filter=0
net.ipv4.conf.${AWG_IFACE}.route_localnet=1
net.ipv4.conf.${MIHOMO_TUN_IF}.accept_local=1
net.ipv4.conf.${MIHOMO_TUN_IF}.rp_filter=0
net.ipv4.conf.${MIHOMO_TUN_IF}.route_localnet=1
net.core.rmem_max=2621440
net.core.wmem_max=2621440
# END MIHOMO_SYSCTL
SYSCTL

timeout 30 /etc/init.d/network reload   >/dev/null 2>&1 || true
sleep 3
timeout 40 /etc/init.d/firewall reload  >/dev/null 2>&1 || true
sleep 3

sysctl -p /etc/sysctl.conf >/dev/null 2>&1 || true
apply_awg2_extra_params "$AWG_BIN" "$AWG_IFACE"
apply_phone_routing_and_dns
sleep 2

/etc/init.d/awg-ns start
sleep 2

# Install metacubexd WebUI assets and refresh runtime tunnel/routing state
echo "[10/12] WebUI..."
rm -rf "$MIHOMO_DIR/ui" && mkdir -p "$MIHOMO_DIR/ui"
UI_URL="https://github.com/MetaCubeX/metacubexd/releases/latest/download/compressed-dist.tgz"
if fetch_url "$UI_URL" /tmp/ui.tgz || \
   (command -v curl >/dev/null 2>&1 && curl -fsSL -x "http://127.0.0.1:${MIHOMO_MIXED_PORT}" --max-time 40 "$UI_URL" -o /tmp/ui.tgz); then
    tar -xzf /tmp/ui.tgz -C "$MIHOMO_DIR/ui" && rm -f /tmp/ui.tgz
    /etc/init.d/mihomo restart
    sleep 4
    INTERFACE="$AWG_IFACE" ACTION=ifup sh "/etc/hotplug.d/iface/50-${AWG_IFACE}-rule"
    apply_awg2_extra_params "$AWG_BIN" "$AWG_IFACE"
    apply_phone_routing_and_dns
    /etc/init.d/awg-ns restart
else
    rm -f /tmp/ui.tgz
    echo "WARN: WebUI download failed"
fi

# Register modified paths in /etc/sysupgrade.conf and optionally display phone QR code
echo "[11/12] Persistence & optional console QR..."
touch /etc/sysupgrade.conf
sed -i '\#^/etc/init.d/amneziawg$#d' /etc/sysupgrade.conf
for item in "$MIHOMO_DIR" "$AWG_DIR" /etc/sysctl.conf /etc/init.d/mihomo /etc/init.d/awg-ns "/etc/hotplug.d/iface/50-${AWG_IFACE}-rule" /etc/hotplug.d/iface/51-awg-ns-wgclient; do
    grep -qxF "$item" /etc/sysupgrade.conf 2>/dev/null || echo "$item" >> /etc/sysupgrade.conf
done

if [ "$IS_AUTO" -eq 0 ] && ask_yes_no "Print QR code for phone.conf in console?"; then
    command -v qrencode >/dev/null 2>&1 || opkg install qrencode >/dev/null 2>&1 || true
    if command -v qrencode >/dev/null 2>&1; then
        qrencode -t ANSIUTF8 -m 1 < "$AWG_DIR/phone.conf" 2>/dev/null || \
            qrencode -t UTF8 -m 1 < "$AWG_DIR/phone.conf" 2>/dev/null || \
            qrencode -t ASCII -m 1 < "$AWG_DIR/phone.conf"
    else
        echo "WARN: qrencode not available"
    fi
fi

# Run final status checks and print summary endpoints/paths
echo "[12/12] Self-check..."
PROXY_IP=$(timeout 15 curl -x "http://127.0.0.1:${MIHOMO_MIXED_PORT}" -4 -s https://api.ipify.org 2>/dev/null || echo "TIMEOUT")

echo "=== Self-check ==="
echo "  $AWG_IFACE:    $(ip link show "$AWG_IFACE" 2>/dev/null | grep -q UP && echo UP || echo DOWN) (${WGS_PORT}/udp, phone $AWG_CLI_CIDR, tbl $PHONE_RT_TABLE, AWG 2.0)"
echo "  ns/veth:    $(ip link show "$VETH_HOST" 2>/dev/null | grep -q UP && echo UP || echo DOWN) / $(ip netns exec "$NS_NAME" ip link show "$AWG_NS_IF" 2>/dev/null | grep -q UP && echo UP || echo DOWN) (${AWG_NS_PORT}/udp, router $AWG_RTR_CIDR, tbl $NS_RT_TABLE, simplified AWG)"
echo "  mihomo/tun: $(pgrep -f '/usr/bin/mihomo' >/dev/null && echo RUNNING || echo DOWN) / $(ip link show "$MIHOMO_TUN_IF" 2>/dev/null | grep -q UP && echo UP || echo DOWN)"
echo "  proxy IP:   $PROXY_IP"
echo "  WebUI:      http://${LAN_IP}:${MIHOMO_API_PORT}/ui/?hostname=${LAN_IP}&port=${MIHOMO_API_PORT}"
echo "  configs:    $AWG_DIR/phone.conf | $AWG_DIR/phone-wan.conf | $AWG_DIR/router.conf"

```
