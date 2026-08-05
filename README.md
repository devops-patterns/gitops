# GitOps: Ansible + Docker Swarm

Шаблон инфраструктурного репозитория для управления production и staging серверами. Можно использовать как основу — копировать, дополнять, менять под свои нужды.

## Что делает

- **Провизионинг серверов с нуля** — deploy-юзер (CI) + именные админ-аккаунты, SSH hardening, firewall, fail2ban, Docker Swarm, Traefik + TLS, мониторинг
- **Бэкапы** — borgmatic → local + remote borg (append-only, без шифрования), расписание per-project из `stacks/<project>/vars.yml`
- **Восстановление** — restore одного проекта на staging (`make restore-db`)
- **DNS** — обновление записей в Cloudflare через API

**Границы ответственности:**
- **gitops** = сервер, безопасность, сеть, Traefik + TLS, мониторинг, DNS, бэкапы.
- **Проект** = свои образы, весь конфиг (env + секреты), свой `docker-compose.yml`, свой `docker stack deploy` через собственный CI.

gitops не рендерит и не деплоит стеки проектов и не знает про их БД, redis и env. Из проекта ему нужны ровно три вещи (`stacks/<project>/vars.yml`): `project_name`, `domains`, `backup_schedule`. Эталон стека — [`examples/laravel/`](examples/laravel/): копируешь в репо проекта, дальше он твой.

## Flow деплоя проекта

Стек проекта живёт в репозитории проекта и катается его CI. gitops в этом не участвует.

1. Скопировать [`examples/laravel/`](examples/laravel/) в репо проекта (compose + `.env.example` + пример CI).
2. Завести `stacks/<project>/vars.yml` в gitops (`project_name`, `domains`, `backup_schedule`) и добавить проект в `active_projects` — это включит DNS и (Задача 2) бэкап.
3. `make update-dns ENV=<env>` — A-запись в Cloudflare.
4. CI проекта: собрать образ → создать/обновить swarm-секреты → `docker stack deploy`.

**Конфиг приложения** — целиком один Docker-секрет: весь `.env`, смонтированный в `/var/www/html/.env`. Имя секрета версионируется по git-sha (`laravel_env_<sha>`), потому что swarm-секреты иммутабельны: новый sha → новое имя → rolling update с новым конфигом. `APP_KEY` внутри `.env`, отдельного секрета под него нет.

**Отдельные секреты** — только `laravel_db_password` и `laravel_redis_password`: их читают сами postgres/redis, `.env` они не видят. CI выводит их значения из того же `.env`, поэтому разъехаться не могут.

**Контракт**, который проект обязан соблюдать (подробно — [`examples/laravel/README.md`](examples/laravel/README.md)): имя стека == `project_name`; сервис БД называется `db` (иначе бэкап не найдёт `<project>_db`); volume статики называется `storage`; стек входит во внешнюю сеть `traefik-ingress`; на `app` висят traefik-лейблы с `Host()` == `domains[env]`.

## Структура

```
inventories/
  production/              # production-сервер
  staging/                 # staging-сервер
  backup/                  # backup-сервер (borg-хранилище)

roles/
  common/                  # SSH, firewall, fail2ban, deploy + admin users
  docker/                  # Docker CE + Swarm init + сеть traefik-ingress
  traefik/                 # Reverse proxy, Let's Encrypt
  monitoring/              # Uptime Kuma + Beszel hub (только staging)
  backup/                  # borgmatic на прод/стейдже (бэкап + restore)
  borg_server/             # настройка backup-сервера (borg, append-only, ретеншен)
  cloudflare_dns/          # Обновление DNS через Cloudflare API

stacks/
  laravel/                 # Контракт проекта для gitops (НЕ compose)
    vars.yml               # project_name, домены, расписание бэкапов

examples/
  laravel/                 # Эталон стека — копируется в репо проекта
    docker-compose.yml     # весь стек + zero-downtime-обвязка
    .env.example           # единственный источник app-конфига
    README.md              # контракт gitops ↔ проект

playbooks/
  provision.yml            # Полная настройка сервера с нуля
  provision-backup-server.yml  # Настройка backup-сервера (borg, аддитивно)
  deploy-infra.yml         # Обновить Traefik, мониторинг
  backup.yml               # Ручной запуск бэкапа
  restore-db.yml           # Восстановить проект (staging/prod)
  fetch-dump.yml           # Скачать plain-дамп проекта в ./dumps/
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
6. Ставит borgmatic и кладёт скрипты бэкапа/восстановления (прод) или только restore (staging)

> BACKUP-сервер настраивается отдельно: `make provision-backup-server` (см. «Бэкапы»).

Проектные стеки gitops не деплоит вообще — их раскатывает CI самого проекта (`docker stack deploy`). См. [`examples/laravel/`](examples/laravel/).

### 5. Повторные запуски

После первого provision SSH-порт меняется и root закрывается. Это уже настроено в `inventories/*/hosts.yml` через переменные `DEPLOY_USER` и `SSH_PORT` из `.env`.

```bash
# Обновить конфигурацию сервера
make provision ENV=staging

# Обновить Traefik и мониторинг
make deploy-infra ENV=staging
```

## Доступ к серверам

Два типа аккаунтов, разделённых по назначению:

| Аккаунт | Для кого | Ключи | Права |
|---|---|---|---|
| `deploy` | CI/автоматизация (ansible, деплой-пайплайны) | только `DEPLOY_SSH_PUBLIC_KEY` (приватный — в GitHub secrets) | sudo NOPASSWD, docker |
| `admin` (и др. из `admin_users`) | живые операторы — ручные правки, дебаг | их личные публичные ключи (прописаны прямо в `admin_users`) | sudo NOPASSWD, docker |

Зачем разделять: **изоляция blast radius ключей** (CI-ключ живёт в GitHub — широкая поверхность; личный ключ — на ноутбуке; утёк один — отзываешь его, не трогая другой) и **аудит** (в `auth.log`/`sudo` видно, кто это был — человек или CI).

> Членство в группе `docker` = фактически root на хосте (можно смонтировать host FS через контейнер). Поэтому разделение здесь про аудит и изоляцию ключей, **а не про урезание прав** — операторам docker всё равно нужен для дебага.

Все аккаунты — **только по ключу** (`PasswordAuthentication no`, root-логин запрещён, нестандартный SSH-порт, ufw, fail2ban). Имя аккаунта на безопасность не влияет — перебор паролей невозможен.

Настройка операторов — список `admin_users` в `inventories/*/group_vars/all.yml`
(`deploy` не получает человеческих ключей — только `DEPLOY_SSH_PUBLIC_KEY` — и остаётся CI-only).
Публичные ключи не секрет — прописываем их прямо в yml:
```yaml
admin_users:
  - name: admin
    ssh_keys:
      - "ssh-ed25519 AAAA... me@laptop"
      # - "ssh-ed25519 AAAA... second-admin@laptop"   # можно несколько ключей/юзеров
```
По умолчанию `admin_users: []` — тогда создаётся только `deploy` (обратная совместимость).
Backup-сервер провизится отдельно (`make provision-backup-server`), но операторов берёт из
того же `admin_users` в `inventories/backup/group_vars/all.yml`.

### Отзыв ключа

`authorized_keys` операторов управляется с `exclusive: true`, поэтому **отзыв ключа —
декларативный**: убери ключ из `ssh_keys` и прогони провизионинг заново — ключ вычистится
с сервера.
```bash
# отредактировал admin_users (убрал ключ), затем:
make provision ENV=staging
make provision ENV=production
make provision-backup-server          # если ключ был и на backup
```
Оставь у юзера хотя бы один ключ: с полностью пустым `ssh_keys` задача пропускается (guard),
и файл не трогается — чтобы случайно не обезоружить аккаунт. Чтобы убрать человека целиком,
см. «Удаление оператора».

### Удаление оператора

Убрать запись из `admin_users` **не удаляет** аккаунт — Ansible лишь перестаёт им управлять
(тот же принцип, что и с ключами: роли работают на добавление, не на снос). Аккаунт, его
`$HOME`, `~/.ssh/authorized_keys` и `/etc/sudoers.d/<name>` остаются. Чтобы реально закрыть
доступ, удали аккаунт **на каждом сервере, где он был** (web-сервера и/или backup):
```bash
# зайти админом с сохранённым доступом (или через deploy-ключ из CI)
ssh -p <SSH_PORT> admin@<HOST>

# 1) прибить активные сессии/процессы юзера и удалить аккаунт вместе с home
sudo pkill -KILL -u <name> || true
sudo userdel -r <name>                 # -r удаляет home + ~/.ssh (authorized_keys)

# 2) убрать его sudo
sudo rm -f /etc/sudoers.d/<name>
```
Порядок: **сначала** убери запись из `admin_users` (чтобы следующий прогон её не воссоздал),
**потом** удали аккаунт на серверах. На backup-сервере `<SSH_PORT>` = `BACKUP_SERVER_SSH_PORT`
(там sshd не харденится).

## Бэкапы

Бэкапы через **borgmatic** (обёртка над borg): дедуп, ретеншен, защита от удаления. **Без шифрования** (`--encryption=none`) — пароля нет нигде.

### Участники

- **ПРОД** снимает бэкап (БД + media) и пишет в **два** репозитория: локально (`/opt/backups/borg/<project>`, быстрый откат) и на удалённый **BACKUP-сервер** (DR).
- **BACKUP-сервер** — свой VPS с borg-хранилищем. Настраивается аддитивно (`make provision-backup-server`) — на существующем сервере ставится borg, заводится юзер `borg` + его `authorized_keys` + cron ретеншена; чужое не трогается.
- **STAGING** бэкапы не снимает — только восстанавливает последнюю копию с BACKUP-сервера.

### Главное про безопасность: append-only

Ключи прод→BACKUP и staging→BACKUP работают в режиме **append-only**: писать/читать можно, **удалять — нельзя**. Даже полностью скомпрометированный прод не сотрёт удалённые копии. Ретеншен (удаление старого) делает **только сам BACKUP-сервер** локально — единственная точка с правом удаления. Кража/чтение копий из модели угроз исключены осознанно (данные и так лежат без шифрования), защищаемся только от удаления.

### Расписание и ретеншен

Частота бэкапа **у каждого проекта своя** — cron-строка в `stacks/<project>/vars.yml`:
```yaml
backup_schedule: "0 2 * * *"  # ежедневно в 2:00 (кто-то — "0 */3 * * *", раз в 3 часа)
```
Ретеншен общий, в `inventories/*/group_vars/all.yml` (`backup_keep_daily/weekly/monthly` на прод-хосте, `borg_server_keep_*` на backup-сервере, по умолчанию 7/4/6).

Что попадает в бэкап: дамп PostgreSQL (`pg_dump`, plain SQL; креды читаются из контейнера `<project>_db`, gitops их не хранит) + том `<project>_storage` (media).

### Настройка BACKUP-сервера

```bash
make provision-backup-server
```
Подключается под `BACKUP_SERVER_SSH_USER` тем же `DEPLOY_SSH_PRIVATE_KEY` — добавь `DEPLOY_SSH_PUBLIC_KEY` в его `authorized_keys` один раз заранее.

### Ручной запуск бэкапа

```bash
make backup ENV=production PROJECT=laravel
```

### Восстановление (по одному проекту)

```bash
make restore-db ENV=staging PROJECT=laravel      # один проект
make restore-all ENV=staging                     # все (только первичная раскатка)
```
Тянет последний архив проекта, останавливает приложение, восстанавливает БД (`psql`) и media, запускает миграции. Проектный CI может дёргать то же самое своим `deploy`-доступом:
```bash
ssh deploy@$STAGING_HOST "sudo /opt/backups/bin/restore-latest.sh laravel"
```

### Скачать дамп себе (без borg и пароля)

При каждом бэкапе прод держит plain-копию последнего дампа в `/opt/backups/latest/<project>/`. Скачать:
```bash
make fetch-dump ENV=production PROJECT=laravel    # → ./dumps/laravel/{db.sql,storage.tar.gz}
# или напрямую:
scp -r deploy@$PROD_HOST:/opt/backups/latest/laravel ./dumps/
psql mydb < ./dumps/laravel/db.sql                # локально, без borg и пароля
```

## GitHub Actions

Все workflows запускаются вручную (`workflow_dispatch`) из вкладки Actions:

| Workflow | Что делает |
|---|---|
| **Provision Server** | Полная настройка сервера (есть опции `initial_user`/`initial_port` для свежих серверов) |
| **Deploy Infrastructure** | Обновить Traefik, мониторинг |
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
- `BACKUP_SERVER_HOST` — IP backup-сервера
- `BACKUP_SERVER_SSH_HOSTKEY` — хост-ключ backup-сервера (для known_hosts)
- `BORG_APPEND_SSH_PRIVATE_KEY` — ключ прод→backup (append-only), в production
- `BORG_RESTORE_SSH_PRIVATE_KEY` — ключ staging→backup (append-only), в staging
- `CLOUDFLARE_API_TOKEN` — токен Cloudflare
- `TRAEFIK_DASHBOARD_PASSWORD` — пароль Traefik dashboard (plain, роль хеширует сама)

**Variables** (в каждом environment):
- `BASE_DOMAIN` — базовый домен (например `example.com`)
- `DEPLOY_USER` — `deploy`
- `SSH_PORT` — порт SSH
- `ACME_EMAIL` — email для Let's Encrypt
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
| Домен проекта | `stacks/<project>/vars.yml` → `domains.production` / `domains.staging` (должен совпадать с `APP_DOMAIN` в CI проекта) |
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

Весь конфиг приложения приходит **одним Docker-секретом** — целым `.env`, смонтированным в `/var/www/html/.env`. Имя секрета версионируется по git-sha (`laravel_env_<sha>`); `APP_KEY` внутри. Образу **не нужен** entrypoint, читающий `/run/secrets/*`. Отдельные секреты `laravel_db_password`/`laravel_redis_password` читают только postgres/redis. Детали и ловушки — в [`examples/laravel/README.md`](examples/laravel/README.md).

## Zero-downtime деплой

Rolling update в Docker Swarm работает только если совпадает несколько условий — часть на стороне инфры, часть на стороне самого приложения.

**На стороне инфры (в этом репо):**
- `providers.swarm.refreshSeconds: 1` в Traefik (`roles/traefik`) — при дефолтном `15s` Traefik узнаёт о новой реплике с задержкой, и на каждой раскатке получается ~6 секунд 503.

**На стороне стека проекта** ([`examples/laravel/`](examples/laravel/)): `order: start-first`/`stop-first`, Traefik healthcheck `/up`, retry-middleware, `restart_policy: any`, флаг обслуживания в Redis. Полный разбор с обоснованиями — в [`examples/laravel/README.md`](examples/laravel/README.md), раздел «Zero-downtime». gitops эти настройки не диктует — они едут вместе с эталоном.

## Disaster Recovery

1. Создать новый VPS, указать SSH-ключ
2. Обновить IP в `.env` / GitHub Secrets
3. `make provision ENV=production INITIAL_USER=root`
4. CI проекта: `docker stack deploy` (поднять стек — шаг на стороне проекта)
5. `make restore-db ENV=production PROJECT=laravel` (восстановить БД + media из бэкапа)
6. `make update-dns ENV=production`

Время восстановления: ~15 минут.

## Добавление нового проекта

1. Скопировать [`examples/laravel/`](examples/laravel/) в репо проекта, поправить имена/домен/образ.
2. Создать `stacks/<project>/vars.yml` (`project_name` + `domains` + `backup_schedule`).
3. Добавить `<project>` в `active_projects` в `inventories/*/group_vars/all.yml`.
4. `make update-dns ENV=<env>` — A-запись в Cloudflare.
5. Дальше — CI проекта: `docker stack deploy`. (Автобэкапы — после Задачи 2.)
