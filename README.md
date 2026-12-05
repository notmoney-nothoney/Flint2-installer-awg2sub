```sh
05.12.2026 - Проверено, работает. GL.iNet Flint 2 (`GL-MT6000`) Stable 4.11.3 (OpenWrt 21.02-SNAPSHOT r15812+1103-46b6ee7ffc)
```

# Flint2 AWG2SUB + Mihomo

Скрипт устанавливает (рядом со штатным Glinet) Нативный сервер AmneziaWG (`awg2sub`) + Mihomo (`Clash.Meta`) для GL.iNet Flint 2.

Без Docker. Не конфликтует со штатным `wgserver` и существующими профилями/зонами GL.iNet.

Идея была такая — сохранить привычное управление через штатный интерфейс роутера GL.iNet, не ломая родные настройки. Вы по-прежнему выбираете в VPN Dashboard, какие домашние устройства пускать в туннель, но вместо обычного VPN их трафик незаметно маршрутизируется через подписки Mihomo. Плюс бонусом поднимается отдельный сервер для прямого подключения со смартфона.

---

## Требования

- GL.iNet Flint 2 (`GL-MT6000`) stable or beta.
- Ссылка на подписку в формате Clash / Mihomo
- Резервная копия: **GL.iNet UI → System → Backup / Flash Firmware → Generate archive**

---

## Установка

Перед применением любых изменений на своём устройстве обязательно создайте резервную копию конфигурации.

### Одна команда

```sh
curl -fsSL https://raw.githubusercontent.com/notmoney-nothoney/Flint2-installer-awg2sub/main/setup_awg_sub.sh \
  -o /root/setup_awg_sub.sh && \
chmod +x /root/setup_awg_sub.sh && \
sh /root/setup_awg_sub.sh "https://your-provider.com/sub/YOUR_TOKEN"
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

### Веб-панель Mihomo

```text
http://192.168.0.1:9090/ui/?hostname=192.168.0.1&port=9090
```
---

### Профили в штатном веб-интерфейсе GL.iNet

Скрипт создаёт группу **`AWG2SUB`** (`group_9901`) с профилями **`phone`** (`peer_9901`) и **`router`** (`peer_9902`), сохраняя существующие группы и профили:

```text
VPN → WireGuard Client → группа "AWG2SUB" → профили "phone" и "router"
```
- **`router`** - Используем для штатной морды VPN DashBoards как файл конфига.
- **`phone`** - Импортирован для наглядности.

### Забрать конфиги руками

Клиент в локальной сети / клиент снаружи / роутер:

```sh
cat /etc/amnezia/phone.conf
```

```sh
cat /etc/amnezia/phone-wan.conf
```

```sh
cat /etc/amnezia/router.conf
```

### Сгенерировать QR-код для телефона

Для локальной сети (`phone.conf`):

```sh
command -v qrencode >/dev/null 2>&1 || opkg install qrencode
qrencode -t ANSIUTF8 -m 1 < /etc/amnezia/phone.conf
```

Для подключения снаружи (`phone-wan.conf`):

```sh
qrencode -t ANSIUTF8 -m 1 < /etc/amnezia/phone-wan.conf
```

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

Материалы и скрипты данного репозитория опубликованы исключительно в **ознакомительных, образовательных и научно-исследовательских целях** для изучения принципов маршрутизации, работы сетевых пространств имён (network namespaces) и настройки туннельных протоколов на собственном оборудовании.

Автор не призывает к нарушению законодательства каких-либо стран, не поощряет обход установленных ограничений и не несёт ответственности за любое прямое или косвенное использование представленной информации. Весь код предоставляется по принципу «как есть» (as-is) без каких-либо гарантий.

Проект распространяется под лицензией **MIT License**.
