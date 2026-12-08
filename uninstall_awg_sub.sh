#!/bin/sh
# =============================================================================
# uninstall_awg_sub.sh
# Removes AmneziaWG interfaces, isolated network namespaces, Mihomo service/
# binary/configs, policy routing rules, firewall/iptables entries, hotplug
# hooks, and sysctl/sysupgrade entries created by setup_awg_sub.sh while
# preserving stock firewall/Docker rules and unrelated VPN profiles.
# =============================================================================

AWG_IFACE="${AWG_IFACE:-awg2sub}"
NS_NAME="${NS_NAME:-ns_awg2sub}"
VETH_HOST="${VETH_HOST:-veth_a2s_h}"
VETH_NS="${VETH_NS:-veth_a2s_n}"
AWG_NS_IF="${AWG_NS_IF:-a2s_ns}"
MIHOMO_TUN_IF="${MIHOMO_TUN_IF:-a2s_tun}"
MIHOMO_DIR="${MIHOMO_DIR:-/etc/mihomo}"
MIHOMO_DNS_PORT="${MIHOMO_DNS_PORT:-1053}"
PHONE_RT_TABLE="${PHONE_RT_TABLE:-200}"
NS_RT_TABLE="${NS_RT_TABLE:-201}"
VETH_H_IP="${VETH_H_IP:-10.66.10.1}"
VETH_N_IP="${VETH_N_IP:-10.66.10.2}"
AWG_DIR="/etc/amnezia"

# Stop running services and tear down namespaces, veth pairs, and TUN devices
echo "[1/7] Stopping services & cleaning ns/veth/tun..."
if [ -x /etc/init.d/awg-ns ]; then
    /etc/init.d/awg-ns stop 2>/dev/null || true
    /etc/init.d/awg-ns disable 2>/dev/null || true
fi
rm -f /etc/init.d/awg-ns

if [ -f "$AWG_DIR/ns_awg.env" ]; then
    . "$AWG_DIR/ns_awg.env"
fi

for ns in "$NS_NAME" "ns_awg"; do
    ip netns exec "$ns" ip link del dev "$AWG_NS_IF" 2>/dev/null || true
    ip netns exec "$ns" ip link del dev "awg_ns" 2>/dev/null || true
    ip netns del "$ns" 2>/dev/null || true
done
sleep 1

for vh in "$VETH_HOST" "veth_awg_h"; do
    ip link del dev "$vh" 2>/dev/null || true
done

if [ -x /etc/init.d/mihomo ]; then
    /etc/init.d/mihomo stop 2>/dev/null || true
    /etc/init.d/mihomo disable 2>/dev/null || true
fi
killall mihomo 2>/dev/null || true
rm -f /etc/init.d/mihomo /var/run/mihomo.pid

for tun in "$MIHOMO_TUN_IF" "utun"; do
    ip link set dev "$tun" down 2>/dev/null || true
    ip link del dev "$tun" 2>/dev/null || true
done

# Delete policy routing rules, custom routing tables, and return routes
echo "[2/7] Removing policy rules & routing tables..."
for ifc in "$AWG_IFACE" "awg0"; do
    while ip rule del iif "$ifc" lookup "$PHONE_RT_TABLE" priority 50 2>/dev/null; do :; done
    while ip rule del iif "$ifc" lookup 200 priority 50 2>/dev/null; do :; done
    while ip rule del iif "$ifc" 2>/dev/null; do :; done
done

for vh in "$VETH_HOST" "veth_awg_h"; do
    while ip rule del iif "$vh" to "${VETH_H_IP}/32" lookup main priority 54 2>/dev/null; do :; done
    while ip rule del iif "$vh" lookup "$NS_RT_TABLE" priority 55 2>/dev/null; do :; done
    while ip rule del iif "$vh" lookup 201 priority 55 2>/dev/null; do :; done
    while ip rule del iif "$vh" 2>/dev/null; do :; done
done

ip route flush table "$PHONE_RT_TABLE" 2>/dev/null || true
ip route flush table "$NS_RT_TABLE" 2>/dev/null || true
[ "$PHONE_RT_TABLE" != "200" ] && ip route flush table 200 2>/dev/null || true
[ "$NS_RT_TABLE" != "201" ] && ip route flush table 201 2>/dev/null || true

for iface in $(ip -o link show 2>/dev/null | awk -F': ' '/wgclient[0-9]+/{print $2}' | cut -d'@' -f1); do
    idx=$(printf '%s\n' "$iface" | sed 's/^wgclient//')
    case "$idx" in ''|*[!0-9]*) continue ;; esac
    tbl=$((1000 + idx))
    ip route del "${VETH_N_IP}/32" dev "$VETH_HOST" table "$tbl" 2>/dev/null || true
    ip route del "10.66.10.2/32" dev "veth_awg_h" table "$tbl" 2>/dev/null || true
done
ip route del "${VETH_N_IP}/32" dev "$VETH_HOST" 2>/dev/null || true
ip route del "10.66.10.2/32" dev "veth_awg_h" 2>/dev/null || true

# Remove runtime NAT, DNS redirect, and forwarding rules added for AWG and veth
echo "[3/7] Removing runtime iptables rules for AWG & veth..."
for ifc in "$AWG_IFACE" "awg0"; do
    for proto in udp tcp; do
        while iptables -w -t nat -D PREROUTING -i "$ifc" -p "$proto" --dport 53 -j DNAT --to-destination "127.0.0.1:${MIHOMO_DNS_PORT}" 2>/dev/null; do :; done
        while iptables -w -t nat -D PREROUTING -i "$ifc" -p "$proto" --dport 53 -j DNAT --to-destination "127.0.0.1:1053" 2>/dev/null; do :; done
    done
done

for vh in "$VETH_HOST" "veth_awg_h"; do
    for proto in udp tcp; do
        while iptables -w -t nat -D PREROUTING -i "$vh" -p "$proto" --dport 53 -j DNAT --to-destination "127.0.0.1:${MIHOMO_DNS_PORT}" 2>/dev/null; do :; done
        while iptables -w -t nat -D PREROUTING -i "$vh" -p "$proto" --dport 53 -j DNAT --to-destination "127.0.0.1:1053" 2>/dev/null; do :; done
    done
    while iptables -w -t nat -D POSTROUTING -s 10.66.10.0/30 -j MASQUERADE 2>/dev/null; do :; done
    while iptables -w -D FORWARD -i "$vh" -j ACCEPT 2>/dev/null; do :; done
    while iptables -w -D FORWARD -o "$vh" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null; do :; done
done

# Remove interface hotplug handlers installed by the setup script
echo "[4/7] Removing hotplug scripts..."
rm -f "/etc/hotplug.d/iface/50-${AWG_IFACE}-rule" \
      /etc/hotplug.d/iface/50-awg0-rule \
      /etc/hotplug.d/iface/51-awg-ns-wgclient

# Clean UCI network interfaces/routes, firewall sections, and script-managed WireGuard entries
echo "[5/7] Cleaning UCI (network, firewall, wireguard AWG2SUB/peer_9901/peer_9902)..."
for ifc in "$AWG_IFACE" "awg0"; do
    ifdown "$ifc" 2>/dev/null || true
    ip link del dev "$ifc" 2>/dev/null || true
    uci -q delete "network.${ifc}"
    uci -q delete "network.${ifc}_client"
done
uci -q delete network.awg0_router
for s in awg_mihomo_utun awg_mihomo_rt_peer_main awg_mihomo_rt_peer_200 awg_mihomo_rt_utun; do
    uci -q delete "network.$s"
done
uci commit network

for sec in $(uci show firewall 2>/dev/null | sed -n "s/^firewall\.\(awg_mihomo_[^=]*\)=.*/\1/p" | sort -u); do
    uci -q delete "firewall.$sec"
done
uci commit firewall

if [ -f /etc/config/wireguard ]; then
    awk '
        /^config .*peer_990[12]/ { skip=1; next }
        /^config '\''/ { skip=1; next }
        /^config / { skip=0 }
        !skip { print }
    ' /etc/config/wireguard > /tmp/wireguard.clean && mv /tmp/wireguard.clean /etc/config/wireguard
    uci -q delete wireguard.peer_9901
    uci -q delete wireguard.peer_9902
    uci -q delete wireguard.group_9901
    uci commit wireguard 2>/dev/null || true
fi

# Strip managed sysctl block and backup paths from sysupgrade persistence list
echo "[6/7] Cleaning /etc/sysctl.conf & /etc/sysupgrade.conf..."
if [ -f /etc/sysctl.conf ]; then
    sed -i '/# BEGIN MIHOMO_SYSCTL/,/# END MIHOMO_SYSCTL/d' /etc/sysctl.conf
    sed -i '/^$/N;/^\n$/D' /etc/sysctl.conf 2>/dev/null || true
fi

if [ -f /etc/sysupgrade.conf ]; then
    for item in \
        "$MIHOMO_DIR" \
        /etc/mihomo \
        "$AWG_DIR" \
        /etc/sysctl.conf \
        /etc/init.d/mihomo \
        /etc/init.d/awg-ns \
        "/etc/hotplug.d/iface/50-${AWG_IFACE}-rule" \
        /etc/hotplug.d/iface/50-awg0-rule \
        /etc/hotplug.d/iface/51-awg-ns-wgclient
    do
        sed -i "\#^${item}\$#d" /etc/sysupgrade.conf
    done
fi

# Delete directories, binary, and temporary files, then reload network and firewall
echo "[7/7] Removing Mihomo, AWG configs & temp files, reloading network/firewall..."
rm -rf "$MIHOMO_DIR" /etc/mihomo "$AWG_DIR" \
       /tmp/ns_srv.key /tmp/test_ns_awg.sh /tmp/firewall.bak /tmp/wireguard.bak /tmp/ui.tgz /tmp/mihomo.gz
rm -f /usr/bin/mihomo

timeout 30 /etc/init.d/network reload >/dev/null 2>&1 || true
sleep 2
timeout 40 /etc/init.d/firewall reload >/dev/null 2>&1 || true
sleep 2

echo "=== Uninstall complete ==="
echo "  netns left:  $(ip netns list 2>/dev/null | tr '\n' ' ' || echo 'none')"
echo "  awg links:   $(ip -o link show 2>/dev/null | awk -F': ' '/awg/{print $2}' | cut -d'@' -f1 | tr '\n' ' ' || echo 'none')"
echo "  tun links:   $(ip -o link show 2>/dev/null | awk -F': ' '/tun/{print $2}' | cut -d'@' -f1 | tr '\n' ' ' || echo 'none')"
echo "  mihomo dir:  $([ -d "$MIHOMO_DIR" ] && echo 'exists' || echo 'removed')"
