<div align="center">

# Flint2 AWG2SUB + Mihomo

**Нативный сервер AmneziaWG 2.0 + изолированный namespace + Mihomo (Clash.Meta) для GL.iNet Flint 2 (`GL-MT6000`)**

[![Device](https://img.shields.io/badge/Device-GL.iNet%20Flint%202%20(GL--MT6000)-0078D4?style=flat-square)](https://www.gl-inet.com/products/gl-mt6000/)
[![OpenWrt](https://img.shields.io/badge/OpenWrt-21.02%2B-00B5E2?style=flat-square)](https://openwrt.org/)
[![Protocol](https://img.shields.io/badge/AmneziaWG-2.0-6F42C1?style=flat-square)](https://github.com/amnezia-vpn/amneziawg-go)
[![Core](https://img.shields.io/badge/Core-Mihomo%20(Clash.Meta)-2EA44F?style=flat-square)](https://github.com/MetaCubeX/mihomo)
[![Lint](https://github.com/notmoney-nothoney/Flint2-installer-awg2sub/actions/workflows/lint.yml/badge.svg)](https://github.com/notmoney-nothoney/Flint2-installer-awg2sub/actions/workflows/lint.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow?style=flat-square)](LICENSE)

**🇷🇺 Русский** &nbsp;|&nbsp; [🇬🇧 English](README.en.md)

</div>

---

> [!NOTE]
> **05.12.2026 — Проверено, работает:** GL.iNet Flint 2 (`GL-MT6000`), Stable `4.11.3` (`OpenWrt 21.02-SNAPSHOT r15812+1103-46b6ee7ffc`).

## ✨ Особенности

- **Без Docker** — всё работает нативно в OpenWrt с минимальной нагрузкой на CPU и RAM.
- **Штатный GL.iNet VPN Dashboard** — вы по-прежнему выбираете в родном интерфейсе роутера, какие устройства пускать в туннель, а их трафик прозрачно уходит через подписку Mihomo.
- **Без конфликтов** — не трогает штатный `wgserver`, LAN, DHCP, DNS, Docker и существующие профили/зоны файрвола.
- **Бонусный сервер AmneziaWG 2.0** — отдельный интерфейс `awg2sub` с полным набором параметров обфускации (`S1–S4`, `H1–H4`, `I1`) для прямого подключения со смартфона (из локальной сети или снаружи через WAN).
- **Полное удаление** — отдельный скрипт `uninstall_awg_sub.sh` аккуратно откатывает все изменения.

---

## 🧭 Архитектура

```mermaid
flowchart LR
    Phone["📱 Смартфон<br/>phone.conf / phone-wan.conf"] -->|"AWG 2.0 (51821/udp)"| AWG["awg2sub<br/>10.66.0.1/32 · tbl 200"]
    Home["🏠 Домашние устройства<br/>GL.iNet VPN Dashboard"] -->|"router.conf"| NS["ns_awg2sub / a2s_ns<br/>51822/udp · veth · tbl 201"]
    AWG --> TUN["Mihomo TUN (a2s_tun)<br/>gvisor · MTU 1340 · DNS :1053"]
    NS --> TUN
    TUN -->|"Clash / Mihomo sub"| Proxy["🌐 Прокси-подписка"]
```

| Компонент | Интерфейс / Порт | Назначение |
| --- | --- | --- |
| **Основной AWG 2.0** | `awg2sub` · `51821/udp` · `10.66.0.1/32` · `tbl 200` | Прямое подключение смартфона (`phone.conf` / `phone-wan.conf`) с обфускацией AWG 2.0 (`Jc/Jmin/Jmax`, `S1–S4`, `H1–H4`, `I1`) |
| **Изолированный namespace** | `ns_awg2sub` / `a2s_ns` · `51822/udp` · `veth` `10.66.10.0/30` · `tbl 201` | Локальный AWG-сервер для штатного WireGuard-клиента роутера (`router.conf`) |
| **Mihomo (`Clash.Meta`)** | `a2s_tun` (TUN, `gvisor`, MTU `1340`) · DNS `:1053` · Mixed `:7890` · WebUI `:9090` | Маршрутизация через подписку, `fake-ip` DNS и веб-панель `metacubexd` |

---

## 📋 Требования

- Роутер **GL.iNet Flint 2 (`GL-MT6000`)** (прошивка Stable или Beta).
- Ссылка на подписку в формате **Clash / Mihomo**.
- **Резервная копия конфигурации** перед установкой:
  `GL.iNet UI → System → Backup / Flash Firmware → Generate archive`

---

## 🚀 Установка

> [!IMPORTANT]
> Перед применением любых изменений обязательно сделайте резервную копию конфигурации роутера.

### Интерактивная установка (одна команда)

```sh
curl -fsSL https://raw.githubusercontent.com/notmoney-nothoney/Flint2-installer-awg2sub/main/setup_awg_sub.sh \
  -o /root/setup_awg_sub.sh && \
chmod +x /root/setup_awg_sub.sh && \
sh /root/setup_awg_sub.sh "https://your-provider.com/sub/YOUR_TOKEN"
```

Замените `https://your-provider.com/sub/YOUR_TOKEN` на вашу ссылку подписки.

### Автоматический режим (без пауз и вопросов)

```sh
sh /root/setup_awg_sub.sh "https://your-provider.com/sub/YOUR_TOKEN" --auto
```

<details>
<summary>⚙️ Переопределение параметров через переменные окружения (опционально)</summary>

Любой базовый параметр можно задать перед запуском скрипта:

```sh
WGS_PORT=51830 AWG_MTU=1320 sh /root/setup_awg_sub.sh "https://your-provider.com/sub/YOUR_TOKEN" --auto
```

| Переменная | По умолчанию | Описание |
| --- | --- | --- |
| `AWG_IFACE` | `awg2sub` | Имя основного интерфейса AWG 2.0 |
| `WGS_PORT` | `51821` | UDP-порт основного сервера AWG 2.0 |
| `AWG_NS_PORT` | `51822` | UDP-порт локального сервера в namespace |
| `AWG_MTU` | `1340` | Единый MTU для туннелей и клиентских конфигов |
| `AWG_DNS` | `1.1.1.1` | DNS в клиентских профилях |
| `MIHOMO_MIXED_PORT` | `7890` | HTTP/SOCKS5 порт Mihomo |
| `MIHOMO_API_PORT` | `9090` | Порт API и WebUI (`metacubexd`) |
| `MIHOMO_DNS_PORT` | `1053` | Локальный DNS-порт Mihomo (`fake-ip`) |

</details>

### ✅ Проверка успеха

В конце скрипт выводит `self-check`. Ожидаемый результат:

```text
=== Self-check ===
  awg2sub:    UP (51821/udp, phone 10.66.0.2/32, tbl 200, AWG 2.0)
  ns/veth:    UP / UP (51822/udp, router 10.66.1.3/32, tbl 201, simplified AWG)
  mihomo/tun: RUNNING / UP
  proxy IP:   <не ваш WAN>
  WebUI:      http://<LAN_IP>:9090/ui/?hostname=<LAN_IP>&port=9090
  configs:    /etc/amnezia/phone.conf | /etc/amnezia/phone-wan.conf | /etc/amnezia/router.conf
```

---

## 🛠 После установки

### 🌐 Веб-панель Mihomo (`metacubexd`)

Откройте в браузере (подставьте LAN IP вашего роутера, например `192.168.8.1`):

```text
http://<LAN_IP>:9090/ui/?hostname=<LAN_IP>&port=9090
```

### 🧩 Профили в штатном интерфейсе GL.iNet

Скрипт добавляет группу **`AWG2SUB`** (`group_9901`) с профилями **`phone`** (`peer_9901`) и **`router`** (`peer_9902`), сохраняя все ваши существующие группы:

```text
VPN → WireGuard Client → группа "AWG2SUB" → профили "phone" и "router"
```

- **`router`** — выберите этот профиль в **VPN Dashboard**, чтобы направить домашние устройства через Mihomo.
- **`phone`** — добавлен для наглядности (для смартфона используйте конфиг или QR-код ниже).

### 📱 Конфиги и QR-код для смартфона

<details>
<summary>Показать команды для вывода конфигов и генерации QR-кода</summary>

Посмотреть конфиги (локальная сеть / WAN / роутер):

```sh
cat /etc/amnezia/phone.conf
cat /etc/amnezia/phone-wan.conf
cat /etc/amnezia/router.conf
```

Сгенерировать QR-код для локальной сети (`phone.conf`):

```sh
command -v qrencode >/dev/null 2>&1 || opkg install qrencode
qrencode -t ANSIUTF8 -m 1 < /etc/amnezia/phone.conf
```

Сгенерировать QR-код для подключения снаружи (`phone-wan.conf`):

```sh
qrencode -t ANSIUTF8 -m 1 < /etc/amnezia/phone-wan.conf
```

</details>

---

## 🗑 Удаление

```sh
curl -fsSL https://raw.githubusercontent.com/notmoney-nothoney/Flint2-installer-awg2sub/main/uninstall_awg_sub.sh \
  -o /root/uninstall_awg_sub.sh && \
chmod +x /root/uninstall_awg_sub.sh && \
sh /root/uninstall_awg_sub.sh
```

Скрипт полностью удаляет созданные интерфейсы, namespace/`veth`, правила и таблицы маршрутизации, службы (`mihomo`, `awg-ns`), hotplug-скрипты, записи UCI/`sysctl.conf`/`sysupgrade.conf`, каталоги `/etc/amnezia` и `/etc/mihomo` (включая конфиги и WebUI), а также бинарник `/usr/bin/mihomo`.

> [!TIP]
> **Не затрагивает:** штатный `wgserver`, LAN, DHCP, DNS, Docker, стоковые зоны/правила файрвола и ваши остальные профили VPN.

---

## ☕ Поддержать проект

**Поддержи проект — купи мне кофе по ссылке ниже:**

[![Buy Me a Coffee](https://img.shields.io/badge/☕_Купить_кофе-choco.tips-FFDD00?style=for-the-badge)](https://choco.tips/qr/31432531)

👉 **https://choco.tips/qr/31432531**

---

## ⚠️ Отказ от ответственности

Материалы и скрипты данного репозитория опубликованы исключительно в **ознакомительных, образовательных и научно-исследовательских целях** для изучения принципов маршрутизации, работы сетевых пространств имён (network namespaces) и настройки туннельных протоколов на собственном оборудовании.

Автор не призывает к нарушению законодательства каких-либо стран, не поощряет обход установленных ограничений и не несёт ответственности за любое прямое или косвенное использование представленной информации. Весь код предоставляется по принципу «как есть» (as-is) без каких-либо гарантий.

Проект распространяется под лицензией [MIT License](LICENSE).
