# Flint2 AWG2SUB + Mihomo

Нативный сервер AmneziaWG (`awg2sub`) + изолированный namespace (`ns_awg2sub` / `veth`) для клиентского профиля роутера + Mihomo (`Clash.Meta`) для GL.iNet Flint 2 (`GL-MT6000`).

Без Docker. Не конфликтует со штатным `wgserver` и существующими профилями/зонами GL.iNet.

---

## Требования

- GL.iNet Flint 2 (`GL-MT6000`) или другая модель на OpenWrt 21.02+ / `arm64`
- Пакеты `kmod-amneziawg`, `amneziawg-tools`, `/lib/netifd/proto/amneziawg.sh` *(скрипт поставит сам, если их нет)*
- Ссылка на подписку в формате Clash / Mihomo
- Резервная копия: **GL.iNet UI → System → Backup / Flash Firmware → Generate archive**

---

## Установка

### Одна команда

```sh
curl -fsSL https://raw.githubusercontent.com/notmoney-nothoney/Flint2-installer-awg2sub/main/setup_awg_sub.sh \
  -o /root/setup_awg_sub.sh && \
chmod +x /root/setup_awg_sub.sh && \
sh /root/setup_awg_sub.sh "https://your-provider.com/sub/YOUR_TOKEN" --auto
```

Замените `https://your-provider.com/sub/YOUR_TOKEN` на вашу ссылку подписки.

### Кастомизация и параметры

Скрипт поддерживает переопределение интерфейсов, namespace, портов, таблиц маршрутизации и подсетей через переменные окружения:

```sh
# другой порт основного интерфейса и ns-сервера
WGS_PORT=51830 AWG_NS_PORT=51831 \
  sh /root/setup_awg_sub.sh "URL" --auto

# другая подсеть телефона
AWG_SRV_IP=10.77.0.1 AWG_CLI_IP=10.77.0.2 \
  sh /root/setup_awg_sub.sh "URL" --auto

# кастомные имена интерфейсов (до 15 символов) и namespace
AWG_IFACE="awg2sub" NS_NAME="ns_awg2sub" VETH_HOST="veth_a2s_h" VETH_NS="veth_a2s_n" \
AWG_NS_IF="a2s_ns" MIHOMO_TUN_IF="a2s_tun" \
  sh /root/setup_awg_sub.sh "URL" --auto
```

> **Совет:** запускайте с флагом `--auto`, чтобы не останавливаться на интерактивных паузах.

### Проверка успеха

В конце скрипт выводит self-check. Ожидаемо:

```text
=== Self-check ===
  awg2sub:    UP (51821/udp, phone 10.66.0.2/32, tbl 200)
  ns/veth:    UP / UP (51822/udp, router 10.66.1.3/32, tbl 201)
  mihomo/tun: RUNNING / UP
  proxy IP:   <не ваш WAN>
  WebUI:      http://192.168.0.1:9090/ui/?hostname=192.168.0.1&port=9090
  configs:    /etc/amnezia/phone.conf | /etc/amnezia/phone-wan.conf | /etc/amnezia/router.conf
```

---

## После установки

### Профили в штатном веб-интерфейсе GL.iNet

Скрипт создаёт группу **`AWG2SUB`** (`group_9901`) с профилями **`phone`** (`peer_9901`) и **`router`** (`peer_9902`), сохраняя существующие группы и профили:

```text
VPN → WireGuard Client → группа "AWG2SUB" → профили "phone" и "router"
```

- **`phone`** (`10.66.0.2/32`) идёт через `awg2sub` → таблица `200` → `MIHOMO_TUN_IF` → `Mihomo`.
- **`router`** (`10.66.1.3/32`, endpoint `10.66.10.2:51822`) подключается к `a2s_ns` внутри `ns_awg2sub` и заворачивается через `veth` → таблица `201` → `MIHOMO_TUN_IF` → `Mihomo`. При подъёме любого `wgclientN` (`wgclient1`, `wgclient2`, `wgclient3` и т.д.) hotplug-скрипт `/etc/hotplug.d/iface/51-awg-ns-wgclient` автоматически прописывает маршрут до endpoint в таблицу `100N`.

### Клиент в домашней Wi-Fi

```sh
cat /etc/amnezia/phone.conf
```

Импортируйте в приложение **AmneziaWG** (не стандартный WireGuard).

### Подключение снаружи

```sh
cat /etc/amnezia/phone-wan.conf
```

Импортируйте как отдельный профиль. При динамическом внешнем IP укажите домен в поле `Endpoint`:

```sh
vi /etc/amnezia/phone-wan.conf
# Endpoint = your-name.duckdns.org:51821
```

### Веб-панель Mihomo

```text
http://192.168.0.1:9090/ui/?hostname=192.168.0.1&port=9090
```

### Перевыпуск ключей для `phone`

```sh
AWG_IFACE="awg2sub"
NEW_PRIV=$(awg genkey)
NEW_PUB=$(printf '%s\n' "$NEW_PRIV" | awg pubkey)

uci set "network.${AWG_IFACE}_client.public_key=$NEW_PUB"
uci commit network
ifup "$AWG_IFACE"
sleep 2

uci set wireguard.peer_9901.private_key="$NEW_PRIV"
uci commit wireguard

PORT=$(awg show "$AWG_IFACE" | awk '/listening port:/{print $3}')
SRV_PUB=$(awg show "$AWG_IFACE" | awk '/public key:/{print $3}')
LAN=$(uci get network.lan.ipaddr)
WAN_IFACE=$(ip route show default | awk '/default/ {print $5; exit}')
WAN_IP=$(ip -4 addr show "$WAN_IFACE" | awk '/inet /{print $2; exit}' | cut -d/ -f1)
get_p() { awg show "$AWG_IFACE" | grep -E "^[[:space:]]+$1:" | awk '{print $2}'; }

cat > /etc/amnezia/phone.conf << EOF
[Interface]
Address = 10.66.0.2/32
PrivateKey = $NEW_PRIV
DNS = 1.1.1.1
MTU = 1340
Jc = $(get_p jc)
Jmin = $(get_p jmin)
Jmax = $(get_p jmax)
S1 = $(get_p s1)
S2 = $(get_p s2)
H1 = $(get_p h1)
H2 = $(get_p h2)
H3 = $(get_p h3)
H4 = $(get_p h4)

[Peer]
AllowedIPs = 0.0.0.0/0
Endpoint = ${LAN}:${PORT}
PersistentKeepalive = 25
PublicKey = $SRV_PUB
EOF
chmod 600 /etc/amnezia/phone.conf

sed "s|^Endpoint = .*|Endpoint = ${WAN_IP}:${PORT}|" /etc/amnezia/phone.conf > /etc/amnezia/phone-wan.conf
chmod 600 /etc/amnezia/phone-wan.conf
```

Импортируйте обновлённый `phone.conf` на телефон — старый ключ перестанет работать.

---

## Удаление

```sh
curl -fsSL https://raw.githubusercontent.com/notmoney-nothoney/Flint2-installer-awg2sub/main/uninstall_awg_sub.sh \
  -o /root/uninstall_awg_sub.sh && \
chmod +x /root/uninstall_awg_sub.sh && \
sh /root/uninstall_awg_sub.sh
```

Скрипт удаляет созданные интерфейсы, namespace/`veth`, правила/таблицы маршрутизации, службы (`mihomo`, `awg-ns`), hotplug-скрипты, записи UCI/sysctl/sysupgrade.conf, каталоги `/etc/amnezia` и `/etc/mihomo` (вместе с конфигами и WebUI), а также бинарник `/usr/bin/mihomo`.

Не трогает: штатный `wgserver`, LAN, DHCP, DNS, Docker, стоковые зоны/правила файрвола и ваши другие профили VPN.

---

## Если что-то упало

| Симптом | Что делать |
|---|---|
| `peer 10.66.0.2 not registered` | Проверьте `/lib/netifd/proto/amneziawg.sh`, выполните `modprobe amneziawg` и посмотрите `logread \| grep netifd \| tail` |
| `kmod-amneziawg not installed` | Установите через `amneziawg-install.sh` или запустите `setup_awg_sub.sh` и подтвердите установку |
| `handshake: 0` | Убедитесь, что в домашней Wi-Fi используется `phone.conf` (а при внешнем подключении — `phone-wan.conf` с актуальным Endpoint) |
| `proxy IP: TIMEOUT` | Проверьте `logread \| grep -i mihomo \| tail -n 20` и дождитесь обновления подписки/health-check (30–60 сек) |
| Сбой при пересоздании `awg_ns` | Перезапустите `/etc/init.d/awg-ns restart` — в сервисе учтена задержка освобождения `r-<iface>` в `sysfs` |

---

## Отказ от ответственности

Проект предоставляется «как есть» для администрирования **собственных** сетевых устройств. Автор не несёт ответственности за последствия использования. Перед запуском сделайте резервную копию.
