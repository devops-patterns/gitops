# GitOps: Ansible + Docker Swarm

Шаблон инфраструктурного репозитория для управления production и staging серверами. Можно использовать как основу — копировать, дополнять, менять под свои нужды.

## Что делает

- **Провизионинг серверов с нуля** — deploy-юзер (CI) + именные админ-аккаунты, SSH hardening, firewall, fail2ban, Docker Swarm, Traefik + TLS, мониторинг
- **Шаблоны проектных стеков** — раскладывает `docker-compose.yml` в `/opt/stacks/<project>/`
- **Бэкапы** — cron-джобы по расписанию из `stacks/<project>/vars.yml`, архивы в S3/R2
- **Восстановление** — restore БД из S3-бэкапа на staging (`make restore-db`)
- **DNS** — обновление записей в Cloudflare через API

**Границы ответственности:**
- gitops знает про **инфру** (сервер, сеть, TLS, бэкапы) и **compose-шаблон** проектного стека.
- Проект сам знает про **свои образы, реестр, секреты, переменные окружения, деплой-пайплайн**.

## Flow деплоя проекта

gitops кладёт в `/opt/stacks/laravel/docker-compose.yml` инфра-скелет стека:
- **Инфра-константы** (имена сервисов, домены, traefik-лейблы, zero-downtime-политики) — шаблонизируются ansible.
- **`${VAR}`-переменные** (`IMAGE_TAG`, `APP_ENV`, `APP_URL`, ...) — подставляются из shell при `docker stack deploy`.
- **Секреты** (`app_key`, `db_password`, `redis_password`) — external Docker Swarm secrets с именами `<project>_<key>` (напр. `laravel_db_password`).

**Создание секретов и `docker stack deploy` — зона CI самого проекта, не gitops.** CI берёт значения из GitHub secrets/variables, создаёт Swarm-секреты и раскатывает стек.

**Первичный bootstrap** (руками на сервере, пока у проекта нет своего CI):
```bash
cd /opt/stacks/laravel

# 1. Swarm-секреты — один раз (CI делает то же из GitHub secrets).
#    external: true в compose => без них docker stack deploy упадёт.
printf '%s' "base64:$(openssl rand -base64 32)" | docker secret create laravel_app_key -
printf '%s' "$(openssl rand -base64 32)"        | docker secret create laravel_db_password -
printf '%s' "$(openssl rand -base64 32)"        | docker secret create laravel_redis_password -

# 2. Runtime-переменные, которые compose подставляет через ${VAR}.
#    IMAGE_TAG обязателен: пустой даст невалидный тег "...:" и деплой упадёт.
export IMAGE_TAG=latest APP_NAME=Laravel
export APP_ENV=staging APP_DEBUG=true APP_URL=https://laravel-staging.example.com LOG_LEVEL=debug

docker login ghcr.io                          # если образ приватный
docker stack deploy -c docker-compose.yml laravel
```

**Последующие деплои** — CI проекта: собирает образ, пушит, экспортирует env из GitHub variables и выполняет `docker stack deploy` (секреты уже созданы).

**Backup-контракт**: имя стека должно совпадать с `project_name` из `stacks/<project>/vars.yml`, а в compose обязательно присутствует сервис `db`. Иначе backup-скрипт не найдёт контейнер для `pg_dump`.

## Структура

```
inventories/
  production/              # production-сервер
  staging/                 # staging-сервер

roles/
  common/                  # SSH, firewall, fail2ban, deploy + admin users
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
2. Создаёт пользователя `deploy` (CI) + именные админ-аккаунты из `admin_users` (см. «Доступ к серверам»), прописывает SSH-ключи
3. Настраивает SSH (нестандартный порт из `SSH_PORT`, отключает root login и пароли)
4. Ставит Docker, инициализирует Swarm, создаёт сеть `traefik-ingress`
5. Разворачивает Traefik, мониторинг
6. Кладёт host-level AWS-креденшелы (чтобы restore-db работал без стеков)

Проектные стеки `make provision` **не запускает** — для этого отдельная команда `make deploy-stacks`, которая раскладывает compose в `/opt/stacks/<project>/`. Первый запуск стека — руками или из CI проекта.

### 5. Повторные запуски

После первого provision SSH-порт меняется и root закрывается. Это уже настроено в `inventories/*/hosts.yml` через переменные `DEPLOY_USER` и `SSH_PORT` из `.env`.

```bash
# Обновить конфигурацию сервера
make provision ENV=staging

# Обновить только stack-файлы
make deploy-stacks ENV=production PROJECT=laravel

# Обновить Traefik и мониторинг
make deploy-infra ENV=staging
```

## Доступ к серверам

Два типа аккаунтов, разделённых по назначению:

| Аккаунт | Для кого | Ключи | Права |
|---|---|---|---|
| `deploy` | CI/автоматизация (ansible, деплой-пайплайны) | только `DEPLOY_SSH_PUBLIC_KEY` (приватный — в GitHub secrets) | sudo NOPASSWD, docker |
| `ops` (и др. из `admin_users`) | живые операторы — ручные правки, дебаг | их личные ключи (`ADMIN_SSH_PUBLIC_KEY`) | sudo NOPASSWD, docker |

Зачем разделять: **изоляция blast radius ключей** (CI-ключ живёт в GitHub — широкая поверхность; личный ключ — на ноутбуке; утёк один — отзываешь его, не трогая другой) и **аудит** (в `auth.log`/`sudo` видно, кто это был — человек или CI).

> Членство в группе `docker` = фактически root на хосте (можно смонтировать host FS через контейнер). Поэтому разделение здесь про аудит и изоляцию ключей, **а не про урезание прав** — операторам docker всё равно нужен для дебага.

Все аккаунты — **только по ключу** (`PasswordAuthentication no`, root-логин запрещён, нестандартный SSH-порт, ufw, fail2ban). Имя аккаунта на безопасность не влияет — перебор паролей невозможен.

Настройка операторов — список `admin_users` в `inventories/*/group_vars/all.yml`
(`deploy` не получает человеческих ключей — только `DEPLOY_SSH_PUBLIC_KEY` — и остаётся CI-only):
```yaml
admin_users:
  - name: ops
    ssh_keys:
      - "{{ lookup('env', 'ADMIN_SSH_PUBLIC_KEY') }}"
      # - "ssh-ed25519 AAAA... second-admin@laptop"   # можно несколько ключей/юзеров
```
По умолчанию `admin_users: []` — тогда создаётся только `deploy` (обратная совместимость).

## Бэкапы

### Автоматические (production)

Настраиваются через `stacks/<project>/vars.yml`:
```yaml
backup_schedule: "0 2 * * *"  # ежедневно в 2:00
backup_retention_days: 30
```

Бэкап включает:
- PostgreSQL dump (`pg_dump -Fc --no-owner`)
- Laravel storage (tar.gz)
- Метаданные (JSON)

Хранение: локально `/opt/backups/<project>/` + S3. Последний успешный бэкап доступен через симлинк `latest` (локально) и фиксированный префикс `latest/` (S3).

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

Скачивает последний бэкап из S3 (`latest/db.dump`), останавливает приложение, восстанавливает БД, запускает миграции.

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
- `BASE_DOMAIN` — базовый домен (например `example.com`)
- `DEPLOY_USER` — `deploy`
- `SSH_PORT` — порт SSH
- `ACME_EMAIL` — email для Let's Encrypt
- `S3_BUCKET`, `S3_ENDPOINT` — настройки S3
- `TRAEFIK_DASHBOARD_USER` — `admin`

## Домены

### Вариант 1: базовый домен (рекомендуемый)

Указать `BASE_DOMAIN` в `.env` — все домены построятся автоматически:

```env
BASE_DOMAIN=example.com
```

| Сервис | Production | Staging |
|---|---|---|
| Laravel | `laravel.example.com` | `laravel-staging.example.com` |
| Traefik dashboard | `traefik.example.com` | `traefik-staging.example.com` |
| Uptime Kuma | — | `uptime.example.com` |
| Beszel | — | `beszel.example.com` |

### Вариант 2: кастомные домены

Не указывать `BASE_DOMAIN` (или оставить `example.com`), а прописать домены вручную:

| Что менять | Файл |
|---|---|
| Домен проекта | `stacks/<project>/vars.yml` → `domains.production` / `domains.staging` |
| Домен мониторинга | `roles/monitoring/defaults/main.yml` → `monitoring_domain_uptime` / `monitoring_domain_beszel` |
| Домен Traefik dashboard | Автоматически из шаблона, но можно переопределить в `inventories/*/group_vars/all.yml` |

### DNS (Cloudflare)

`make update-dns` автоматически собирает все домены из конфигов проектов, Traefik и мониторинга и создаёт/обновляет A-записи в Cloudflare. Ничего вручную прописывать не надо.

Если нужны дополнительные записи — `dns_records_extra` в `inventories/*/group_vars/all.yml`:
```yaml
dns_records_extra:
  - name: "custom.example.com"
    type: A
    content: "{{ ansible_host }}"
    proxied: true
```

## Docker-образ проекта

Конфигурация передаётся двумя путями:
- **Переменные окружения** (`APP_ENV`, `APP_URL`, `LOG_LEVEL`, ...) — через `environment:` в compose, значения `${VAR}` подставляются из shell при `docker stack deploy`. CI экспортирует их из GitHub variables.
- **Секреты** (`app_key`, `db_password`, `redis_password`) — Docker Swarm secrets, монтируются в `/run/secrets/` внутри контейнера. CI создаёт их из GitHub secrets при первом деплое. Postgres читает `POSTGRES_PASSWORD_FILE` нативно. Laravel-образ должен иметь entrypoint, читающий файлы из `/run/secrets/`.

Шаблон стека несёт только **инфра-константы**. Всё app-специфичное (`MAIL_*`, сторонние API-ключи и пр.) и любые секреты задаёт **CI проекта** — их намеренно нет в `x-app-env` шаблона.

## Zero-downtime деплой

Rolling update в Docker Swarm работает только если совпадает несколько условий — часть на стороне инфры, часть на стороне самого приложения.

**На стороне инфры (настроено в этом репо):**
- `providers.swarm.refreshSeconds: 1` в Traefik — при дефолтном `15s` Traefik узнаёт о новой реплике с задержкой, и на каждой раскатке получается ~6 секунд 503.
- `update_config.order: start-first` на `app` и `worker` — новый контейнер поднимается до остановки старого.
- `update_config.order: stop-first` на `scheduler` — наоборот, чтобы на раскатке не было двух одновременно работающих циклов `schedule:work` и задачи не запустились дважды.
- Traefik healthcheck в labels (`/up`, `interval=1s`) — трафик не уходит в реплику, которая ещё не готова принимать запросы.
- Retry middleware (`attempts=4`, `initialInterval=50ms`) — если запрос попал в реплику, которую Swarm прямо сейчас останавливает, Traefik прозрачно повторяет его на живой.
- `MAINTENANCE_DRIVER=cache` + `MAINTENANCE_STORE=redis` — флаг режима обслуживания лежит в Redis. При дефолтном file-драйвере новая реплика после `stack deploy` поднималась бы без этого флага и пускала пользователей в приложение, пока идут миграции.
- `worker` и `scheduler` — `restart_policy.condition: any`. `queue:work --max-time` и `schedule:work` штатно завершаются с кодом 0; при `on-failure` Swarm не стал бы их перезапускать и сервис деградировал бы в «однократный».

**На стороне приложения (должно быть в образе Laravel):**
- Роут `/up` без auth/CSRF/session/обращений в БД — Traefik дёргает его раз в секунду.
- Entrypoint в образе читает `/run/secrets/*` и экспортирует как переменные окружения (Laravel работает только с `env()`, файлы секретов он сам не читает).
- Deploy-скрипт проекта на время миграций включает режим обслуживания (`artisan down` → `docker stack deploy` → ждём готовности реплик → миграции → `artisan up`).

## Disaster Recovery

1. Создать новый VPS, указать SSH-ключ
2. Обновить IP в `.env` / GitHub Secrets
3. `make provision ENV=production INITIAL_USER=root`
4. `make restore-db ENV=production PROJECT=laravel`
5. `make update-dns ENV=production`

Время восстановления: ~15 минут.

## Добавление нового проекта

1. Создать `stacks/<project>/vars.yml` и `stacks/<project>/templates/docker-compose.yml.j2`
2. Добавить проект в `active_projects` в `inventories/*/group_vars/all.yml`
3. `make deploy-stacks ENV=staging PROJECT=<project>`
