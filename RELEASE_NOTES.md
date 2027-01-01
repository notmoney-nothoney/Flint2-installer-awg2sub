# Flint2 AWG2SUB + Mihomo v1.0.0

Первый стабильный релиз нативного установщика **AmneziaWG 2.0 + Mihomo (`Clash.Meta`)** для роутера **GL.iNet Flint 2 (`GL-MT6000`)**.

> Проверено на **GL.iNet Flint 2 (`GL-MT6000`) Stable 4.11.3** (`OpenWrt 21.02-SNAPSHOT r15812+1103-46b6ee7ffc`).

---

## Что внутри релиза

- **`setup_awg_sub.sh`** — автоматический установщик (интерактивный и `--auto` режимы):
  - Поднимает основной сервер **AmneziaWG 2.0** (`awg2sub`, `51821/udp`) с полными параметрами обфускации (`S1-S4`, `H1-H4`, `I1`) и профилями `phone.conf` / `phone-wan.conf`.
  - Создаёт изолированный network namespace (`ns_awg2sub`) с `veth`-парой и локальным AWG-сервером (`a2s_ns`, `51822/udp`) для работы со штатным **GL.iNet VPN Dashboard** (`router.conf`).
  - Разворачивает **Mihomo** (`v1.19.0`, `linux-arm64`) с TUN (`a2s_tun`, `MTU 1340`), `fake-ip` DNS (`:1053`) и WebUI **`metacubexd`** (`:9090`).
  - Добавляет группу `AWG2SUB` в интерфейс GL.iNet без конфликтов со штатным `wgserver`, Docker и существующими профилями.
  - Настраивает `sysctl`, hotplug-хуки, `sysupgrade.conf` и выполняет финальный `self-check`.
- **`uninstall_awg_sub.sh`** — полное и безопасное удаление всех компонентов без затрагивания стоковых настроек роутера.
- **`SHA256SUMS.txt`** — контрольные суммы файлов релиза.

---

## Быстрая установка

```sh
curl -fsSL https://raw.githubusercontent.com/notmoney-nothoney/Flint2-installer-awg2sub/main/setup_awg_sub.sh \
  -o /root/setup_awg_sub.sh && \
chmod +x /root/setup_awg_sub.sh && \
sh /root/setup_awg_sub.sh "https://your-provider.com/sub/YOUR_TOKEN"
```

Для запуска без пауз добавьте `--auto` в конец команды.

## Проверка контрольных сумм

```sh
sha256sum -c SHA256SUMS.txt
```

## Удаление

```sh
curl -fsSL https://raw.githubusercontent.com/notmoney-nothoney/Flint2-installer-awg2sub/main/uninstall_awg_sub.sh \
  -o /root/uninstall_awg_sub.sh && \
chmod +x /root/uninstall_awg_sub.sh && \
sh /root/uninstall_awg_sub.sh
```

---

## ☕ Поддержать проект

**Поддержи проект — купи мне кофе по ссылке ниже:**

[![Buy Me a Coffee](https://img.shields.io/badge/☕_Купить_кофе-choco.tips-FFDD00?style=for-the-badge)](https://choco.tips/qr/31432531)

👉 **https://choco.tips/qr/31432531**
