#!/bin/sh
# =============================================================================
# cleanup_native_awg.sh v1.0
# Полное удаление следов setup_native_awg.sh (v9.x)
#
# Usage:
#   sh cleanup_native_awg.sh                            # интерактивно
#   sh cleanup_native_awg.sh --auto                     # без пауз
#   sh cleanup_native_awg.sh --all                      # + purge пакетов и установщика
#   sh cleanup_native_awg.sh --purge-packages           # + удалить amneziawg-tools/kmod
#   sh cleanup_native_awg.sh --purge-installer          # + удалить /root/setup_*.sh
# =============================================================================

AUTO=0
PURGE_PKGS=0
PURGE_INSTALLER=0
for a in "$@"; do
    case "$a" in
        --auto) AUTO=1 ;;
        --purge-packages) PURGE_PKGS=1 ;;
        --purge-installer) PURGE_INSTALLER=1 ;;
        --all) AUTO=1; PURGE_PKGS=1; PURGE_INSTALLER=1 ;;
    esac
done

pause_step() {
    [ "$AUTO" = "1" ] && return 0
    printf "\n>>> [PAUSE] %s (Enter=continue, q=abort): " "$1"
    read -r a; case "$a" in q|Q) echo "Aborted."; exit 0 ;; esac
}

# =============================================================================
echo "[1/8] Stopping mihomo service..."
# =============================================================================
/etc/init.d/mihomo stop     2>/dev/null
/etc/init.d/mihomo disable  2>/dev/null
rm -f /etc/init.d/mihomo

# добиваем остатки процессов (procd respawn мог поднять новый)
for i in 1 2 3; do
    pkill -f '/usr/bin/mihomo' 2>/dev/null && sleep 1 || break
done
rm -f /var/run/mihomo.pid
echo "  mihomo stopped"

# =============================================================================
echo "[2/8] Removing ip rule 50 and bringing down awg0/utun..."
# =============================================================================
while ip rule show 2>/dev/null | grep -q '50:.*iif awg0'; do
    ip rule del iif awg0 lookup 200 priority 50 2>/dev/null || break
done

# корректно опускаем через netifd (пока UCI ещё на месте)
ifdown awg0 2>/dev/null || true
ifdown utun 2>/dev/null || true
sleep 1

# принудительно, если что-то осталось
ip link delete dev awg0 2>/dev/null || true
ip link delete dev utun 2>/dev/null || true
echo "  awg0/utun down, rule 50 removed"

# =============================================================================
echo "[3/8] Removing hotplug rule..."
# =============================================================================
rm -f /etc/hotplug.d/iface/50-awg0-rule
echo "  hotplug removed"

# =============================================================================
echo "[4/8] Cleaning UCI network..."
# =============================================================================
for s in awg0 awg0_client utun \
         mihomo_rt_peer_main mihomo_rt_peer_200 mihomo_rt_peer_205 \
         mihomo_rt_utun mihomo_rt_lan mihomo_rule_iif; do
    uci -q delete "network.$s"
done
uci commit network
echo "  network cleaned"

# =============================================================================
echo "[5/8] Cleaning UCI wireguard profiles (GL.iNet UI)..."
# =============================================================================
uci -q delete wireguard.group_9901
uci -q delete wireguard.peer_9901
uci commit wireguard
echo "  wireguard profiles cleaned"

# =============================================================================
echo "[6/8] Cleaning UCI firewall..."
# =============================================================================
for s in awg0 utun \
         mihomo_fwd_wan mihomo_fwd_utun mihomo_fwd_ret \
         mihomo_dns_udp mihomo_dns_tcp mihomo_lan_access; do
    uci -q delete "firewall.$s"
done

# Allow-AWG-WAN по имени (индексы могут быть любыми)
while uci show firewall 2>/dev/null | grep -q "\.name='Allow-AWG-WAN'"; do
    N=$(uci show firewall 2>/dev/null | grep -oE "firewall\.@rule\[[0-9]+\]\.name='Allow-AWG-WAN'" | head -1 | grep -oE '\[[0-9]+\]' | tr -d '[]')
    [ -z "$N" ] && break
    uci -q delete "firewall.@rule[$N]"
done
uci commit firewall
echo "  firewall cleaned"

# =============================================================================
echo "[7/8] Removing files & persistence entries..."
# =============================================================================
rm -rf /etc/mihomo /etc/amnezia
rm -f /usr/bin/mihomo /var/run/mihomo.pid /tmp/mihomo.gz /tmp/ui.tgz

# sysctl block внутри файла
sed -i '/# BEGIN MIHOMO_SYSCTL/,/# END MIHOMO_SYSCTL/d' /etc/sysctl.conf

# записи в sysupgrade.conf
if [ -f /etc/sysupgrade.conf ]; then
    for item in /etc/mihomo /etc/amnezia /etc/sysctl.conf \
                /etc/init.d/mihomo /etc/hotplug.d/iface/50-awg0-rule; do
        sed -i "\#^${item}\$#d" /etc/sysupgrade.conf
    done
fi
echo "  files & sysupgrade.conf cleaned"

# =============================================================================
echo "[8/8] Reloading network & firewall..."
# =============================================================================
/etc/init.d/network reload  2>/dev/null
sleep 2
/etc/init.d/firewall reload 2>/dev/null
echo "  reloaded"

# =============================================================================
# Optional purge
# =============================================================================
if [ "$PURGE_PKGS" = "1" ]; then
    echo ""
    echo "[purge] Removing AmneziaWG packages..."
    opkg remove amneziawg-tools kmod-amneziawg 2>/dev/null
    rm -f /lib/netifd/proto/amneziawg.sh
    echo "  packages removed"
fi

if [ "$PURGE_INSTALLER" = "1" ]; then
    echo ""
    echo "[purge] Removing installer scripts..."
    rm -f /root/setup_awg_sub.sh /root/setup_native_awg.sh
    echo "  installer removed"
fi

# =============================================================================
# Verification
# =============================================================================
echo ""
echo "=== Verification ==="
LEFT=0

check_uci() {
    if uci -q get "$1" >/dev/null 2>&1; then
        echo "  LEFTOVER: $1"
        LEFT=1
    fi
}

for s in awg0 awg0_client utun \
         mihomo_rt_peer_main mihomo_rt_peer_200 mihomo_rt_peer_205 \
         mihomo_rt_utun mihomo_rt_lan mihomo_rule_iif; do
    check_uci "network.$s"
done
for s in awg0 utun mihomo_fwd_wan mihomo_fwd_utun mihomo_fwd_ret \
         mihomo_dns_udp mihomo_dns_tcp mihomo_lan_access; do
    check_uci "firewall.$s"
done
check_uci "wireguard.peer_9901"
check_uci "wireguard.group_9901"

uci show firewall 2>/dev/null | grep -q "\.name='Allow-AWG-WAN'" && { echo "  LEFTOVER: Allow-AWG-WAN"; LEFT=1; }

[ -d /etc/mihomo ] && { echo "  LEFTOVER: /etc/mihomo"; LEFT=1; }
[ -d /etc/amnezia ] && { echo "  LEFTOVER: /etc/amnezia"; LEFT=1; }
[ -f /etc/init.d/mihomo ] && { echo "  LEFTOVER: /etc/init.d/mihomo"; LEFT=1; }
[ -f /etc/hotplug.d/iface/50-awg0-rule ] && { echo "  LEFTOVER: /etc/hotplug.d/iface/50-awg0-rule"; LEFT=1; }
[ -x /usr/bin/mihomo ] && { echo "  LEFTOVER: /usr/bin/mihomo"; LEFT=1; }
ip link show awg0 2>/dev/null | grep -q . && { echo "  LEFTOVER: awg0 interface"; LEFT=1; }
ip link show utun 2>/dev/null | grep -q . && { echo "  LEFTOVER: utun interface"; LEFT=1; }
ip rule show 2>/dev/null | grep -q 'iif awg0' && { echo "  LEFTOVER: ip rule iif awg0"; LEFT=1; }
ip route show table 200 2>/dev/null | grep -q . && { echo "  LEFTOVER: routes в table 200"; LEFT=1; }
pgrep -f '/usr/bin/mihomo' >/dev/null && { echo "  LEFTOVER: mihomo process"; LEFT=1; }
grep -q '# BEGIN MIHOMO_SYSCTL' /etc/sysctl.conf 2>/dev/null && { echo "  LEFTOVER: MIHOMO_SYSCTL block"; LEFT=1; }

if [ "$LEFT" = "0" ]; then
    echo ""
    echo "  ✅ Полная очистка — следов не осталось"
else
    echo ""
    echo "  ⚠ Некоторые следы остались (см. LEFTOVER выше)."
    echo "    Возможно, требуется reboot для полного сброса маршрутов."
fi

echo ""
echo "============================================================"
echo "  CLEANUP COMPLETE"
echo "============================================================"
echo "  Stock GL.iNet WireGuard (wgserver) — не тронут"
echo "  LAN (192.168.x.x) — не тронута"
echo "  awg0, utun, rule 50, table 200 — удалены"
echo "  UCI network/wireguard/firewall — очищены"
echo "  /etc/mihomo, /etc/amnezia, /usr/bin/mihomo — удалены"
echo "  sysupgrade.conf — записи удалены"
if [ "$PURGE_PKGS" = "1" ]; then
    echo "  AmneziaWG packages — удалены"
fi
if [ "$PURGE_INSTALLER" = "1" ]; then
    echo "  Installer scripts — удалены"
fi
echo ""
echo "  ⚠ На телефоне конфиг AmneziaWG больше не подключится —"
echo "    удалите туннель из приложения вручную."
echo "============================================================"
