# VPN на 3x-ui

nginx принимает VLESS на `443/TCP` и AmneziaWG 3.1 на `443/UDP`. Панель 3x-ui доступна на `127.0.0.1:2053` сервера и через SSH-туннель.

## 1. Подготовить сервер

Подготовь VPS с OpenSSH Server и systemd. Скрипт рассчитан на Ubuntu 22.04, 24.04 или 26.04 LTS либо Debian 12 или 13 без пользовательских правил UFW. Перенеси репозиторий и свой публичный SSH-ключ на VPS. Пока проверяешь новый вход, сохрани доступ по текущему SSH-порту.

Если у провайдера есть сетевой файрвол, разреши `49167/TCP` для SSH, `80/TCP` для проверки доменов Let’s Encrypt и `443/TCP` с `443/UDP` для VPN. Порт панели `2053` оставь закрытым. Docker публикует порты nginx через собственные правила фильтрации. [Docker и UFW](https://docs.docker.com/engine/network/packet-filtering-firewalls/#docker-and-ufw)

Из каталога проекта создай `.env` на основе примера, если файла ещё нет.

```bash
cp .env.example .env
```

Задай в `.env` свой домен, почту для Let’s Encrypt и размер swap. Размер указывается в МиБ целым числом. В примере `2048` означает 2 ГиБ. Значение `0` или отсутствие параметра пропускает настройку swap.

```dotenv
DOMAIN=vpn.example.com
EMAIL=admin@example.com
SWAP_SIZE_MB=2048
```

Из интерактивной SSH-сессии или консоли запусти скрипт. Он установит Docker, подготовит пользователя `vekshin`, настроит SSH и UFW. Когда скрипт попросит подтверждение, открой вторую SSH-сессию и проверь `sudo -v`. Введи `yes` в первой сессии после успешной проверки.

```bash
sudo bash ./setup_server.sh /путь/к/публичному-ключу.pub
```

```bash
ssh -p 49167 vekshin@IP_СЕРВЕРА
sudo -v
```

Скрипт создаёт `/swapfile-vpn` с правами `0600`, включает его и добавляет запись в `/etc/fstab`. Чтобы изменить размер, обнови `SWAP_SIZE_MB` и запусти скрипт повторно. Для замены потребуется свободное место под весь новый файл. Проверь результат командой `swapon --show`.

## 2. Выпустить сертификат и запустить стек

Направь `DOMAIN` и поддомены `assets.DOMAIN`, `media.DOMAIN`, `sync.DOMAIN` и `edge.DOMAIN` напрямую на IP VPS. Если DNS-провайдер предлагает проксирование, выбери режим DNS-only. После обновления DNS войди на VPS под пользователем `vekshin` и выполни в каталоге проекта:

```bash
bash ./init_certbot.sh
docker compose up -d
docker compose exec nginx nginx -t
```

На новой базе 3x-ui записывает данные первого входа в `docker compose logs 3x-ui`. Certbot продлевает сертификат через nginx, который автоматически применяет обновление.

## 3. Подключиться к панели и импортировать профили

На компьютере открой SSH-туннель и перейди в браузере на `http://127.0.0.1:2053/`. Если у панели задан свой базовый путь, добавь его к адресу.

```bash
ssh -N -o ExitOnForwardFailure=yes -L 127.0.0.1:2053:127.0.0.1:2053 -p 49167 vekshin@IP_СЕРВЕРА
```

На компьютере с Python 3 и OpenSSL запусти генератор из каталога проекта. Подставь тот же домен, который указан в `.env` на сервере.

```bash
python3 inbounds/generate.py vpn.example.com
```

В **Inbounds → Import** импортируй по одному пять JSON из `inbounds/generated/`. Генератор записывает туда приватные ключи и данные клиентов. Храни этот каталог как секрет.

| Профиль | Публичный адрес | Путь XHTTP |
| --- | --- | --- |
| VLESS XHTTP REALITY `packet-up` | `assets.DOMAIN:443/TCP` | `/assets/<id>/` |
| VLESS XHTTP REALITY `stream-up` | `media.DOMAIN:443/TCP` | `/media/<id>/` |
| VLESS XHTTP REALITY `stream-one` | `sync.DOMAIN:443/TCP` | `/sync/<id>/` |
| VLESS RAW REALITY Vision | `edge.DOMAIN:443/TCP` | — |
| AmneziaWG 3.1 | `DOMAIN:443/UDP` | — |

Скопируй клиентские ссылки VLESS из панели. Для клиента AmneziaWG скачай `.conf` у соответствующего пользователя.
