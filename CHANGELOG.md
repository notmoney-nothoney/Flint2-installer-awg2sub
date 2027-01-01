# Changelog

Все заметные изменения проекта фиксируются в этом файле.

## [v1.0.0] - 2026-12-05

### Добавлено
- Нативный установщик `setup_awg_sub.sh` для GL.iNet Flint 2 (`GL-MT6000`, OpenWrt 21.02+).
- Основной серверный интерфейс **AmneziaWG 2.0** (`awg2sub`, `51821/udp`) с полным набором параметров обфускации (`Jc/Jmin/Jmax`, `S1-S4`, `H1-H4`, `I1`) и профилями `phone.conf` / `phone-wan.conf`.
- Изолированный network namespace (`ns_awg2sub`) с `veth`-парой (`veth_a2s_h` / `veth_a2s_n`) и упрощённым AWG-интерфейсом (`a2s_ns`, `51822/udp`) для бесшовной интеграции со штатным **GL.iNet VPN Dashboard** (`router.conf`).
- Автоматическое добавление группы `AWG2SUB` (`group_9901`) и профилей `phone` (`peer_9901`) / `router` (`peer_9902`) в UCI `wireguard` без затрагивания существующих профилей.
- Установка и настройка **Mihomo** (`v1.19.0`, `linux-arm64`) в режиме TUN (`a2s_tun`, `gvisor`, единый `MTU=1340`) + `fake-ip` DNS (`1053`) + автоустановка WebUI (`metacubexd` на порту `9090`).
- Поддержка неинтерактивного режима `--auto` и переопределения параметров через переменные окружения.
- Hotplug-скрипты (`50-awg2sub-rule`, `51-awg-ns-wgclient`), оптимизация сокетных буферов `sysctl` (`rmem_max`/`wmem_max = 2621440`) и сохранение конфигурации в `/etc/sysupgrade.conf`.
- Скрипт полного и безопасного удаления `uninstall_awg_sub.sh`.
- Финальный `self-check` и опциональный вывод QR-кода для `phone.conf` в консоль.
