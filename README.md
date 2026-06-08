# Marzban SSL renewal

Скрипт `renew-marzban-ssl.sh` обновляет Let's Encrypt сертификат для Marzban и раскладывает файлы в имена, которые указаны в `/opt/marzban/.env`:

```env
UVICORN_SSL_CERTFILE = "/var/lib/marzban/fullchain.pem"
UVICORN_SSL_KEYFILE = "/var/lib/marzban/key.pem"
```

По умолчанию используется домен `nl.cloudmesh.ru`, Certbot lineage `/etc/letsencrypt/live/nl.cloudmesh.ru` и compose-файл `/opt/marzban/compose.yml`.

## Что копируется

Certbot хранит актуальные файлы в `/etc/letsencrypt/live/<cert-name>/`:

- `fullchain.pem` -> `/var/lib/marzban/fullchain.pem`
- `privkey.pem` -> `/var/lib/marzban/key.pem`

`fullchain.pem` обычно содержит несколько PEM-блоков: сертификат домена и промежуточную цепочку. Это нормально. Приватный ключ у Certbot называется `privkey.pem`, а Marzban в текущей конфигурации ждёт его как `key.pem`.

Перед заменой скрипт:

- проверяет сертификат и ключ через `openssl`;
- делает backup старых файлов рядом с ними, например `fullchain.pem.bak.20260608213000`;
- перезапускает сервис `marzban` через Docker Compose.

## Быстрый запуск

Сначала проверь зависимости:

```bash
command -v certbot openssl docker
docker compose version
```

Если хочешь запускать скрипт как `./renew-marzban-ssl.sh`, дай ему executable-bit:

```bash
chmod +x renew-marzban-ssl.sh
```

Если `certbot` не найден, установи его одним из способов.

Ubuntu/Debian из apt:

```bash
sudo apt update
sudo apt install certbot
```

Через snap:

```bash
sudo snap install core
sudo snap refresh core
sudo snap install --classic certbot
sudo ln -sf /snap/bin/certbot /usr/bin/certbot
```

После установки:

```bash
certbot --version
sudo certbot certificates
```

```bash
sudo ./renew-marzban-ssl.sh
```

Если сертификат истекает совсем скоро и нужно принудительно обновить его, даже если Certbot считает, что ещё рано:

```bash
sudo ./renew-marzban-ssl.sh --force
```

Проверить процесс обновления через Let's Encrypt staging, не записывая тестовые сертификаты:

```bash
sudo ./renew-marzban-ssl.sh --dry-run
```

Если Certbot пишет `No certificate found with name nl.cloudmesh.ru`, значит он не управляет этим сертификатом на сервере. В таком случае нужно сначала выпустить сертификат через Certbot:

```bash
sudo ./renew-marzban-ssl.sh --issue-standalone --dry-run
```

Если dry-run успешен:

```bash
sudo ./renew-marzban-ssl.sh --issue-standalone --email your-email@example.com
```

Режим `--issue-standalone` использует HTTP-01 challenge и временный standalone webserver Certbot. Для него домен должен указывать на этот сервер, а входящий порт `80/tcp` должен быть доступен с интернета.

Если порт 80 занят Caddy или другим Docker-контейнером, можно временно остановить только этот контейнер на время Certbot:

```bash
sudo ./renew-marzban-ssl.sh --issue-standalone --dry-run --stop-container vpn-platform-caddy-1
```

Если dry-run успешен:

```bash
sudo ./renew-marzban-ssl.sh --issue-standalone --email your-email@example.com --stop-container vpn-platform-caddy-1
```

Скрипт остановит контейнер перед запуском Certbot и запустит его обратно после завершения, даже если Certbot вернёт ошибку.

Только скопировать уже существующие live-файлы Certbot в `/var/lib/marzban` и перезапустить Marzban:

```bash
sudo ./renew-marzban-ssl.sh --deploy-only
```

Скопировать сертификаты без рестарта:

```bash
sudo ./renew-marzban-ssl.sh --deploy-only --no-restart
```

## Если имя сертификата отличается от домена

Посмотреть сертификаты, которыми управляет Certbot:

```bash
sudo certbot certificates
```

Если там cert name не `nl.cloudmesh.ru`, передай его явно:

```bash
sudo ./renew-marzban-ssl.sh --cert-name example-cert-name
```

## Настройки

Можно переопределять параметры через переменные окружения:

```bash
sudo DOMAIN=nl.cloudmesh.ru \
  CERT_NAME=nl.cloudmesh.ru \
  MARZBAN_DIR=/var/lib/marzban \
  COMPOSE_FILE=/opt/marzban/compose.yml \
  SERVICE=marzban \
  ./renew-marzban-ssl.sh
```

Доступные переменные:

- `DOMAIN` - домен, по умолчанию `nl.cloudmesh.ru`;
- `CERT_NAME` - имя сертификата в Certbot, по умолчанию равно `DOMAIN`;
- `LE_DIR` - директория live-сертификата Certbot;
- `MARZBAN_DIR` - директория Marzban, по умолчанию `/var/lib/marzban`;
- `CERT_DST` - итоговый путь сертификата, по умолчанию `/var/lib/marzban/fullchain.pem`;
- `KEY_DST` - итоговый путь ключа, по умолчанию `/var/lib/marzban/key.pem`;
- `COMPOSE_FILE` - compose-файл, по умолчанию `/opt/marzban/compose.yml`;
- `SERVICE` - compose-сервис, по умолчанию `marzban`.

## Проверка после запуска

Проверить дату истечения разложенного сертификата:

```bash
sudo openssl x509 -in /var/lib/marzban/fullchain.pem -noout -subject -issuer -enddate
```

Проверить состояние контейнера:

```bash
sudo docker compose -f /opt/marzban/compose.yml ps marzban
```

Проверить сертификат снаружи:

```bash
openssl s_client -connect nl.cloudmesh.ru:8000 -servername nl.cloudmesh.ru </dev/null 2>/dev/null \
  | openssl x509 -noout -subject -issuer -enddate
```

## Автоматизация

Certbot обычно уже ставит systemd timer или cron для автоматического обновления. Проверить timer:

```bash
systemctl list-timers | grep certbot
```

Скрипт передаётся в Certbot как `--deploy-hook`, поэтому при успешном обновлении сертификата Certbot вызовет раскладку файлов и рестарт Marzban. Для ручного запуска достаточно:

```bash
sudo ./renew-marzban-ssl.sh
```

Если хочешь сделать отдельный cron-запуск:

```cron
15 4 * * * /home/atkach/source/update-ssl/renew-marzban-ssl.sh >/var/log/renew-marzban-ssl.log 2>&1
```

Cron должен запускаться от root.

## ShellCheck

ShellCheck - это статический анализатор для shell-скриптов. Он находит типичные ошибки Bash: неправильное quoting, неочевидное word splitting, неиспользуемые переменные, хрупкие конструкции и т.п.

Установка на Ubuntu/Debian:

```bash
sudo apt update
sudo apt install shellcheck
```

Проверка скрипта:

```bash
shellcheck renew-marzban-ssl.sh
```

В текущей среде `shellcheck` не установлен, поэтому здесь была выполнена только проверка синтаксиса через `bash -n`.
