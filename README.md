# Развёртывание 3x-ui с HTTPS

Снаружи открыт только `49167/tcp` для SSH. Nginx принимает HTTPS на `127.0.0.1:8443` сервера. Для доступа к панели используйте SSH-туннель. Порты Xray и подписок наружу не публикуются.

## 1. Подготовить сервер

Подходит для чистого VPS с Ubuntu 22.04, 24.04 или 26.04 LTS либо Debian 12 или 13. На сервере должен быть установлен OpenSSH Server. Если у провайдера есть сетевой firewall, заранее разрешите входящий TCP-порт `49167` и сохраните доступ по текущему SSH-порту до проверки нового входа.

Скопируйте скрипт и **публичный** ключ на сервер. Запустите скрипт на сервере из интерактивной сессии.

```bash
sudo bash ./setup-server.sh ./id_ed25519.pub
```

Из-под `root` запустите команду без `sudo`. Скрипт обновит пакеты, установит Git, Docker и Compose, создаст `vekshin` с группами `sudo` и `docker` и включит автоматические обновления безопасности. Docker и Compose устанавливаются из репозитория Docker. Пароль, который предложит задать скрипт, нужен для `sudo`. Доступ к Docker даёт полномочия, эквивалентные root.

Когда скрипт попросит подтверждение, откройте вторую сессию с вашего компьютера и проверьте `sudo`.

```bash
ssh -p 49167 vekshin@SERVER_IP
sudo -v
```

Если вход и `sudo` работают, введите `yes` в первой сессии. Скрипт применит правила UFW для IPv4 и IPv6. При отмене или истечении времени ожидания прежние настройки SSH и UFW восстановятся. После подтверждения можно закрыть старый SSH-порт в firewall провайдера.

## 2. Выпустить сертификат и запустить стек

Скопируйте `compose.yaml`, `.env.example` и каталог `nginx` в один каталог на сервере, доступный пользователю `vekshin`. Для безопасной публикации на loopback нужен Docker Engine 28 или новее. Войдите под `vekshin` и выполните в каталоге проекта.

```bash
cp .env.example .env
```

Укажите в `DOMAIN` доменное имя в нижнем регистре без схемы, порта и пути. В `LE_EMAIL` укажите почту для Certbot.

Certbot использует DNS-01, поэтому для выпуска и продления сертификата достаточно доступа к API DNS-провайдера. Для Cloudflare создайте токен с правом `Zone:DNS:Edit` для зоны домена. Создайте каталог `certbot` и сохраните токен в файле `certbot/dns.ini` с правами `600`.

```ini
dns_cloudflare_api_token = ВАШ_ТОКЕН
```

Если DNS обслуживает другой провайдер, задайте в `.env` `CERTBOT_IMAGE` с его плагином Certbot, подготовьте файл учётных данных в формате плагина и подставьте его параметры в команды выпуска и миграции. Путь к файлу внутри контейнера `/run/secrets/certbot-dns.ini`.

Для нового сертификата выполните команды ниже. Если сертификат уже выпускался вручную, используйте команду из раздела [«Переход с ручного продления»](#переход-с-ручного-продления).

```bash
chmod +x nginx/40-reload-certificate.sh
docker compose run --rm -T --entrypoint /bin/sh certbot -c '
  exec certbot certonly --non-interactive --agree-tos --email "$LE_EMAIL" \
    --dns-cloudflare --dns-cloudflare-credentials /run/secrets/certbot-dns.ini \
    --dns-cloudflare-propagation-seconds 60 --keep-until-expiring \
    --cert-name "$DOMAIN" -d "$DOMAIN"
' &&
docker compose up -d --wait &&
docker compose logs 3x-ui
```

Certbot создаёт и удаляет TXT-записи автоматически. На новой базе 3x-ui записывает сгенерированные данные входа в журнал контейнера.

## 3. Открыть панель

На своём компьютере добавьте в файл `hosts` строку с доменом из `.env`.

```text
127.0.0.1 vpn.example.com
```

Запустите туннель и откройте в браузере `https://vpn.example.com:8443/`, подставив свой домен.

```bash
ssh -N -o ExitOnForwardFailure=yes -L 127.0.0.1:8443:127.0.0.1:8443 -p 49167 vekshin@SERVER_IP
```

## Переход с ручного продления

Обновите `compose.yaml` и каталог `nginx` в существующем каталоге проекта, чтобы использовать тот же том `letsencrypt`. Настройте DNS-токен как в разделе 2. Certbot проверит DNS через тестовый сервер Let's Encrypt и сохранит параметры продления для текущего сертификата.

```bash
chmod +x nginx/40-reload-certificate.sh
docker compose run --rm -T --entrypoint /bin/sh certbot -c '
  exec certbot reconfigure --non-interactive --agree-tos --email "$LE_EMAIL" \
    --dns-cloudflare --dns-cloudflare-credentials /run/secrets/certbot-dns.ini \
    --dns-cloudflare-propagation-seconds 60 --cert-name "$DOMAIN"
' &&
docker compose up -d --wait
```

Certbot проверяет срок действия при запуске и каждые 12 часов. После продления Nginx обнаруживает новый сертификат в течение 30 секунд и перечитывает конфигурацию. Журнал продления доступен через `docker compose logs certbot`.

База панели и сертификаты хранятся в Docker-томах `panel-data` и `letsencrypt`. Команда `docker compose down -v` удалит оба тома вместе с данными.
