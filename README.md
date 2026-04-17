# GitOps: Ansible + Docker Swarm

Шаблон инфраструктурного репозитория для управления production и staging серверами. Можно использовать как основу — копировать, дополнять, менять под свои нужды.

## Что делает

- **Провизионинг серверов с нуля** — deploy-юзер, SSH hardening, firewall, fail2ban, Docker Swarm, Traefik + TLS, мониторинг
- **Шаблоны проектных стеков** — раскладывает `docker-compose.yml` + `.env.example` в `/opt/stacks/<project>/`
- **Бэкапы** — cron-джобы по расписанию из `stacks/<project>/vars.yml`, архивы в S3/R2
- **Восстановление** — restore БД из S3-бэкапа на staging (`make restore-db`)
- **DNS** — обновление записей в Cloudflare через API

**Границы ответственности:**
- gitops знает про **инфру** (сервер, сеть, TLS, бэкапы) и **скелет** проектного стека (compose, env template).
- Проект сам знает про **свои образы, реестр, финальные значения env, деплой-пайплайн**.

## Flow первого деплоя проекта

После `make provision` gitops положил в `/opt/stacks/laravel/`:
- `docker-compose.yml` — готовый стек (managed by gitops, обновляется при каждом `deploy-stacks`)
- `.env.example` — шаблон с пустыми `APP_KEY`, `DB_PASSWORD`, `REDIS_PASSWORD`

Первый раз руками на сервере:
```bash
cd /opt/stacks/laravel
cp .env.example .env
vi .env                                       # заполнить APP_KEY, DB_PASSWORD, REDIS_PASSWORD
docker login ghcr.io                          # если образ приватный
set -a; . ./.env; set +a                      # экспортнуть vars для stack deploy
docker stack deploy -c docker-compose.yml laravel
```

Как сгенерировать значения:
```bash
echo "base64:$(openssl rand -base64 32)"      # APP_KEY
openssl rand -base64 32                       # DB_PASSWORD / REDIS_PASSWORD
```

Последующие деплои — CI самого проекта (собрать образ → запушить → `docker service update --image ... laravel_app`).

**Backup-контракт**: имя стека должно совпадать с `project_name` из `stacks/<project>/vars.yml`, а в compose обязательно присутствует сервис `db`. Иначе backup-скрипт не найдёт контейнер для `pg_dump`.

## Структура

```
inventories/
  production/              # production-сервер
  staging/                 # staging-сервер

roles/
  common/                  # SSH, firewall, fail2ban, deploy user
  docker/                  # Docker CE + Swarm init + сеть traefik-ingress
  traefik/                 # Reverse proxy, Let's Encrypt
  monitoring/              # Uptime Kuma + Beszel hub (только staging)
  project/                 # Шаблонизация и деплой stack-файлов
  backup/                  # Cron-бэкапы, S3, restore
  cloudflare_dns/          # Обновление DNS через Cloudflare API

stacks/
  laravel/                 # Stack-файлы для Laravel-проекта
    vars.yml               # Настройки: домен, БД, расписание бэкапов
    templates/
      docker-compose.yml.j2
      .env.example.j2

playbooks/
  provision.yml            # Полная настройка сервера с нуля
  deploy-infra.yml         # Обновить Traefik, мониторинг
  deploy-stacks.yml        # Обновить stack-файлы проектов
  backup.yml               # Ручной запуск бэкапа
  restore-db.yml           # Восстановить БД на staging из S3
  update-dns.yml           # Обновить DNS в Cloudflare
  upgrade.yml              # apt dist-upgrade + reboot при необходимости
```

## Быстрый старт

### 1. Подготовить SSH-ключ

Один ключ для всего — указываешь его при создании VPS у хостера, он же используется для ansible.

```bash
# Сгенерировать (если ещё нет)
ssh-keygen -t ed25519 -C "gitops-deploy" -f ./deploy_key

# Приватный ключ одной строкой (для .env)
awk '{printf "%s\\n", $0}' deploy_key

# Публичный ключ
cat deploy_key.pub
```

### 2. Заполнить .env

```bash
cp .env.example .env
# Заполнить значения — см. комментарии в .env.example
```

### 3. Создать VPS

Создать серверы у хостера, указав публичный SSH-ключ. Прописать IP в `.env`:
```
PROD_HOST=203.0.113.10
STAGING_HOST=203.0.113.20
```

### 4. Провизионинг

```bash
# Свежий сервер — указываем INITIAL_USER, чтобы зайти как root на порт 22
make provision ENV=staging INITIAL_USER=root

# Если хостер даёт другого пользователя или порт:
make provision ENV=staging INITIAL_USER=ubuntu INITIAL_PORT=2200
```

Что произойдёт:
1. Ansible подключается как `root` (или указанный пользователь) на порт 22 (или указанный)
2. Создаёт пользователя `deploy`, прописывает публичный SSH-ключ
3. Настраивает SSH (нестандартный порт из `SSH_PORT`, отключает root login и пароли)
4. Ставит Docker, инициализирует Swarm, создаёт сеть `traefik-ingress`
5. Разворачивает Traefik, мониторинг
6. Кладёт host-level AWS-креденшелы (чтобы restore-db работал без стеков)

Проектные стеки `make provision` **не запускает** — для этого отдельная команда `make deploy-stacks`, которая раскладывает compose/env-шаблоны в `/opt/stacks/<project>/`. Первый запуск стека — ручной (см. выше "Flow первого деплоя проекта").

### 5. Повторные запуски

После первого provision SSH-порт меняется на 2222 и root закрывается. Для повторных запусков нужно указать пользователя `deploy` и новый порт. Это уже настроено в `inventories/*/hosts.yml` через переменные `DEPLOY_USER` и `SSH_PORT` из `.env`.

```bash
# Обновить конфигурацию сервера
make provision ENV=staging

# Обновить только stack-файлы
make deploy-stacks ENV=production PROJECT=laravel

# Обновить Traefik и мониторинг
make deploy-infra ENV=staging
```

## Бэкапы

### Автоматические (production)

Настраиваются через `stacks/<project>/vars.yml`:
```yaml
backup_schedule: "0 2 * * *"  # ежедневно в 2:00
backup_retention_days: 30
```

Бэкап включает:
- PostgreSQL dump (`pg_dump` → gzip)
- Laravel storage (tar.gz)
- Метаданные (JSON)

Хранение: локально `/opt/backups/<project>/` + S3.

### Pre-deploy (вызывается из CI проекта)

```bash
ssh deploy@prod "/opt/backups/scripts/backup-laravel.sh pre-deploy-v1.2.3"
```

### Ручной запуск

```bash
make backup ENV=production PROJECT=laravel
```

### Восстановление на staging

```bash
make restore-db ENV=staging PROJECT=laravel
```

Скачивает последний бэкап из S3, останавливает приложение, восстанавливает БД, запускает миграции.

## GitHub Actions

Все workflows запускаются вручную (`workflow_dispatch`) из вкладки Actions:

| Workflow | Что делает |
|---|---|
| **Provision Server** | Полная настройка сервера (есть опции `initial_user`/`initial_port` для свежих серверов) |
| **Deploy Infrastructure** | Обновить Traefik, мониторинг |
| **Deploy Stacks** | Обновить stack-файлы проектов |
| **Run Backup** | Запустить бэкап вручную |
| **Restore Database** | Восстановить БД на staging |
| **Update DNS** | Обновить записи в Cloudflare |
| **Upgrade OS Packages** | `apt dist-upgrade` + автоматический ребут при необходимости |

### Настройка GitHub

**Environments:** создать `production` и `staging`.

**Secrets** (в каждом environment):
- `DEPLOY_SSH_PRIVATE_KEY` — приватный SSH-ключ
- `DEPLOY_SSH_PUBLIC_KEY` — публичный SSH-ключ
- `PROD_HOST` / `STAGING_HOST` — IP серверов
- `S3_ACCESS_KEY`, `S3_SECRET_KEY` — доступ к S3
- `CLOUDFLARE_API_TOKEN` — токен Cloudflare
- `TRAEFIK_DASHBOARD_PASSWORD` — пароль Traefik dashboard (plain, роль хеширует сама)

**Variables** (в каждом environment):
- `BASE_DOMAIN` — базовый домен (например `nighthtr.ru`)
- `DEPLOY_USER` — `deploy`
- `SSH_PORT` — `2222`
- `ACME_EMAIL` — email для Let's Encrypt
- `S3_BUCKET`, `S3_ENDPOINT` — настройки S3
- `CLOUDFLARE_ZONE_ID` — ID зоны
- `TRAEFIK_DASHBOARD_USER` — `admin`

## Домены

### Вариант 1: базовый домен (рекомендуемый)

Указать `BASE_DOMAIN` в `.env` — все домены построятся автоматически:

```env
BASE_DOMAIN=nighthtr.ru
```

| Сервис | Production | Staging |
|---|---|---|
| Laravel | `laravel.nighthtr.ru` | `staging.laravel.nighthtr.ru` |
| Traefik dashboard | `traefik.nighthtr.ru` | `staging.traefik.nighthtr.ru` |
| Uptime Kuma | — | `uptime.nighthtr.ru` |
| Beszel | — | `beszel.nighthtr.ru` |

Паттерн: `<сервис>.<BASE_DOMAIN>`, staging добавляет префикс `staging.`.

### Вариант 2: кастомные домены

Не указывать `BASE_DOMAIN` (или оставить `example.com`), а прописать домены вручную:

| Что менять | Файл |
|---|---|
| Домен проекта | `stacks/<project>/vars.yml` → `domains.production` / `domains.staging` |
| Домен мониторинга | `roles/monitoring/defaults/main.yml` → `monitoring_domain_uptime` / `monitoring_domain_beszel` |
| Домен Traefik dashboard | Автоматически из шаблона, но можно переопределить в `inventories/*/group_vars/all.yml` |

Пример кастомных доменов в `stacks/laravel/vars.yml`:
```yaml
domains:
  production: "myapp.com"
  staging: "staging.myapp.com"
```

### DNS (Cloudflare)

`make update-dns` автоматически собирает все домены из конфигов проектов, Traefik и мониторинга и создаёт/обновляет A-записи в Cloudflare. Ничего вручную прописывать не надо.

Если нужны дополнительные записи — `dns_records_extra` в `inventories/*/group_vars/all.yml`:
```yaml
dns_records_extra:
  - name: "custom.nighthtr.ru"
    type: A
    content: "{{ ansible_host }}"
    proxied: true
```

## Docker-образ Laravel

Образ читает секреты из env-переменных (`APP_KEY`, `DB_PASSWORD`, `REDIS_PASSWORD`), которые compose подтягивает через `env_file: .env` + variable substitution. Никакого кастомного entrypoint под Docker Swarm secrets не нужно — достаточно стандартной Laravel-конвенции.

## Zero-downtime деплой

Docker Swarm обеспечивает zero-downtime через `update_config.order: start-first` — новый контейнер поднимается до остановки старого. Настроено в stack-файле для app, worker и scheduler.

## Disaster Recovery

1. Создать новый VPS, указать SSH-ключ
2. Обновить IP в `.env` / GitHub Secrets
3. `make provision ENV=production INITIAL_USER=root`
4. `make restore-db ENV=production PROJECT=laravel`
5. `make update-dns ENV=production`

Время восстановления: ~15 минут.

## Добавление нового проекта

1. Создать `stacks/<project>/vars.yml` и `stacks/<project>/templates/`
2. Добавить проект в `active_projects` в `inventories/*/group_vars/all.yml`
3. `make deploy-stacks ENV=staging PROJECT=<project>`
