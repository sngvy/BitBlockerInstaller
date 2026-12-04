# BitBlockerInstaller

## Описание

Обнаружение BitTorrent-трафика через nDPId/nDPI и точечная блокировка выявленных сетевых потоков через nftables. Поддерживает IPv4/IPv6, блокировку DHT-адресов и автоматическое восстановление правил защиты.

Поддерживаемые системы: Debian/Ubuntu; root, systemd, nftables, Python 3.

## Установка

```bash
sudo bash -c 's=$(curl -fsSL https://raw.githubusercontent.com/sngvy/BitBlockerInstaller/main/BitBlockerInstaller.sh) && [[ -n $s ]] && bash <(printf "%s\n" "$s")'
```

Дополнительные параметры запуска:

- `NDPID_REF` — тег, ветка или коммит nDPId для выбора версии сборки (переменная окружения). Без неё исправный установленный бинарник используется повторно.

## Настройка

- **Основной файрвол:** UFW или iptables. Блокировка выполняется через nftables.
- **Область анализа:** все порты, только указанные или все, кроме указанных; поддерживаются числа и диапазоны.
- **Сетевой интерфейс:** предложенный автоматически или указанный вручную.

## Удаление

```bash
sudo bash -c 's=$(curl -fsSL https://raw.githubusercontent.com/sngvy/BitBlockerInstaller/main/BitBlockerInstaller.sh) && [[ -n $s ]] && bash <(printf "%s\n" "$s") --uninstall'
```

## Файлы и службы

| Путь | Назначение |
|---|---|
| `/etc/bitblocker/` | Конфигурация |
| `/var/lib/bitblocker/` | Состояние и кэш |
| `/usr/local/bin/bitblocker-ctl.sh` | Управление защитой |
| `/usr/local/bin/bitblocker-ndpid` | Анализ трафика |
| `/usr/local/bin/bitblocker-listener.py` | Обработка событий и блокировка |
| `/var/log/bitblocker.log` | Журнал работы |
| `/etc/logrotate.d/bitblocker` | Ротация журнала |

| Служба | Назначение |
|---|---|
| `bitblocker-ipset.service` | Восстановление правил при загрузке |
| `bitblocker-listener.service` | Обработка событий nDPId |
| `bitblocker-ndpid.service` | Захват и классификация трафика |
| `bitblocker-dht-block.service` | Обновление DHT-адресов |
| `bitblocker-dht-block.timer` | Обновление каждые 30 минут |
| `bitblocker-rules-check.service` | Проверка и восстановление защиты |
| `bitblocker-rules-check.timer` | Проверка каждые 2 минуты |

## Диагностика

```bash
# Правила блокировки
sudo nft list table inet bitblocker_v2

# Проверка целостности защиты
sudo /usr/local/bin/bitblocker-ctl.sh verify

# Проверка наличия DHT-адресов
sudo /usr/local/bin/bitblocker-ctl.sh dht-status

# Состояние служб
systemctl status bitblocker-listener.service bitblocker-ndpid.service

# Журнал работы
sudo tail -f /var/log/bitblocker.log
```
