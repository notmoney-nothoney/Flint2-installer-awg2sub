# Flint2 AWG2SUB + Mihomo

Скрипт устанавливает (рядом со штатным Glinet) Нативный сервер AmneziaWG (`awg2sub`) + Mihomo (`Clash.Meta`) для GL.iNet Flint 2 (`GL-MT6000`).

Без Docker. Не конфликтует со штатным `wgserver` и существующими профилями/зонами GL.iNet.

---

## Требования

- GL.iNet Flint 2 (`GL-MT6000`). Проверенно: Stable 4.11.3 (OpenWrt 21.02-SNAPSHOT r15812+1103-46b6ee7ffc)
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

## Отказ от ответственности

Проект предоставляется «как есть» для администрирования **собственных** сетевых устройств. Автор не несёт ответственности за последствия использования. Перед запуском сделайте резервную копию.
