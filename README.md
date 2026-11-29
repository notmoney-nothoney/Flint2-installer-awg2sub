# Flint2 Native AWG + Mihomo

Нативный AmneziaWG-сервер (`awg0`) + Mihomo (Clash.Meta) для GL.iNet Flint 2 (GL-MT6000).

Без Docker. Не конфликтует со штатным `wgserver` GL.iNet.

---

## Требования

- GL.iNet Flint 2 (GL-MT6000) или другая модель на OpenWrt 21.02+ / `arm64`
- Пакеты `kmod-amneziawg`, `amneziawg-tools`, `/lib/netifd/proto/amneziawg.sh`  *(скрипт поставит сам, если их нет)*
- Ссылка на подписку в формате Clash / Mihomo
- Резервная копия: **GL.iNet UI → System → Backup / Flash Firmware → Generate archive**

---

## Установка

### Одна команда

```sh
curl -fsSL https://raw.githubusercontent.com/notmoney-nothoney/Flint2-installer-native-awg/main/setup_native_awg.sh \
  -o /root/setup_native_awg.sh && \
chmod +x /root/setup_native_awg.sh && \
sh /root/setup_native_awg.sh "https://your-provider.com/sub/YOUR_TOKEN" --auto
```

Заменить:
- `https://your-provider.com/sub/YOUR_TOKEN` → ваша ссылка подписки

### Опциональные параметры

```sh
# другой порт
WGS_PORT=51830 sh /root/setup_native_awg.sh "URL" --auto

# другая подсеть
AWG_SRV_IP=10.77.0.1 AWG_CLI_IP=10.77.0.2 sh /root/setup_native_awg.sh "URL" --auto

# всё вместе
WGS_PORT=51830 AWG_SRV_IP=10.77.0.1 AWG_CLI_IP=10.77.0.2 sh /root/setup_native_awg.sh "URL" --auto
```

> ⚠️ Всегда `--auto`. Без него скрипт останавливается на паузах. `q` на паузе выходит **без очистки** — потом нужен `cleanup_native_awg.sh --auto`.

### Проверка успеха

В конце скрипт выводит self-check. Ожидаемо:

```
awg0:            UP
listen port:    51821
peer:           1 peer(s)
mihomo:         RUNNING
utun:           UP
rule 50:        50: from all iif awg0 lookup 200
table 200:      default dev utun
                10.66.0.2 dev awg0
                192.168.0.0/24 dev br-lan
LAN route:      OK
proxy IP:       <не ваш WAN>
```

---

## После установки

## Что добавляется в штатную морду GL.iNet

Скрипт **добавляет профиль `phone` в штатный веб-интерфейс GL.iNet**, чтобы вы могли видеть и Добавь его в Штатные фильтры.

```
VPN → WireGuard Client → группа "AWG Clients" → профиль "phone"
```

### Клиенты в домашней Wi-Fi (Локальная сеть Доступна) .

```sh
cat /etc/amnezia/phone.conf
```

Скопируйте в приложение **AmneziaWG** (не vanilla WireGuard).

### Подключение снаружи

```sh
cat /etc/amnezia/phone-wan.conf
```

Импортируйте как второй профиль. Endpoint — публичный IP (`<WAN_IP>:51821`).

Если IP динамический:

```sh
vi /etc/amnezia/phone-wan.conf
# Endpoint = your-name.duckdns.org:51821
```

### Веб-панель Mihomo

```
http://192.168.0.1:9090/ui/
```

### Перевыпуск ключей (если `phone.conf` засветился)

```sh
NEW_PRIV=$(awg genkey)
NEW_PUB=$(echo "$NEW_PRIV" | awg pubkey)

uci set network.awg0_client.public_key="$NEW_PUB"
uci commit network
ifup awg0
sleep 2

uci set wireguard.peer_9901.private_key="$NEW_PRIV"
uci commit wireguard

PORT=$(awg show awg0 | awk '/listening port:/{print $3}')
SRV_PUB=$(awg show awg0 | awk '/public key:/{print $3}')
LAN=$(uci get network.lan.ipaddr)
WAN_IFACE=$(ip route show default | awk '/default/ {print $5; exit}')
WAN_IP=$(ip -4 addr show "$WAN_IFACE" | awk '/inet /{print $2; exit}' | cut -d/ -f1)
get_p() { awg show awg0 | grep -E "^[[:space:]]+$1:" | awk '{print $2}'; }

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

Импортируйте свежий `phone.conf` на телефон — старый перестанет работать.

---

## Удаление

```sh
curl -fsSL https://raw.githubusercontent.com/ВАШ_РЕПО/Flint2-installer-native-awg/main/cleanup_native_awg.sh \
  -o /root/cleanup_native_awg.sh && \
chmod +x /root/cleanup_native_awg.sh

# откат конфигурации
sh /root/cleanup_native_awg.sh --auto

# откат + удаление пакетов AWG
sh /root/cleanup_native_awg.sh --all
```

Не тронет: штатный `wgserver`, LAN, DHCP, DNS, Docker, ваши другие VPN.

---

## Если что-то упало

| Симптом | Что делать |
|---|---|
| `порт 51821/udp занят` | `sh /root/cleanup_native_awg.sh --auto`, потом заново |
| `peer 10.66.0.2 not registered` | `ls /lib/netifd/proto/amneziawg.sh`, `modprobe amneziawg`, `logread \| grep netifd \| tail` |
| `kmod-amneziawg не установлен` | `wget -qO- https://raw.githubusercontent.com/Slava-Shchipunov/awg-openwrt/refs/heads/master/amneziawg-install.sh \| sh` |
| `handshake: 0` | импортирован `phone.conf` (не `phone-wan.conf`), телефон в домашней Wi-Fi |
| `proxy IP: TIMEOUT` | `logread \| grep mihomo \| tail -20`, подождите 30–60 сек |
| Прервали на паузе | `sh /root/cleanup_native_awg.sh --auto`, потом заново |

---

## Отказ от ответственности

Проект предоставляется «как есть» для администрирования **собственных** сетевых устройств. Автор не несёт ответственности за последствия использования. Перед запуском сделайте резервную копию.
