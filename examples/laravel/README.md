# Эталон стека Laravel (Docker Swarm)

Референс проектного стека для инфраструктуры [gitops](../../README.md). **Копируешь
эту папку в репозиторий своего проекта — дальше стек твой.** gitops им не управляет,
за дрейфом не следит и не деплоит его: `docker stack deploy` делает CI проекта.

Файлы:
- `docker-compose.yml` — стек (app, worker, scheduler, db, redis) со всей
  zero-downtime-обвязкой.
- `.env.example` — единственный источник конфига приложения.
- `.github/workflows/deploy.yml` — пример CI (создание секретов + деплой).

---

## Контракт с gitops

gitops берёт на себя сервер, сеть, Traefik+TLS, DNS, бэкапы. Взамен стек обязан
соблюдать:

| Обязательство проекта | Почему | Что сломается при нарушении |
|---|---|---|
| имя стека == `project_name` из `stacks/<project>/vars.yml` в gitops | бэкап ищет контейнер `<stack>_db` | бэкап, restore |
| сервис БД называется `db` | то же | бэкап, restore |
| volume статики называется `storage` | бэкап архивирует `<stack>_storage` | бэкап файлов |
| `APP_DOMAIN` == `domains[env]` в gitops | gitops ставит A-запись, проект — `Host()`-роутер | 404 / нет TLS |
| стек входит во внешнюю сеть `traefik-ingress` | сеть создаёт gitops (`roles/docker`) | Traefik не видит стек |
| traefik-лейблы на `app`: `enable`, `swarm.network`, router `rule/entrypoints/tls/certresolver=letsencrypt`, retry-middleware, `loadbalancer.server.port` | маршрутизация и TLS | нет роутинга/TLS |
| роут `/up` без auth/CSRF/session/БД | Traefik healthcheck дёргает раз в секунду | флап реплик на деплое |

Что даёт gitops: сервер + Swarm, сеть `traefik-ingress`, Traefik + Let's Encrypt
(`refreshSeconds: 1` настроен глобально в `roles/traefik` — **не в этом compose**),
DNS через Cloudflare, мониторинг, бэкапы (borgmatic → borg, append-only).

**Восстановление на staging из CI проекта.** gitops кладёт на хост скрипт
`/opt/backups/bin/restore-latest.sh`. Проектный CI обновляет staging боевыми
данными своим же `deploy`-доступом (тем, которым катает стек):

```bash
ssh deploy@$STAGING_HOST "sudo /opt/backups/bin/restore-latest.sh laravel"
```

Он тянет последний бэкап (БД + том `storage`), восстанавливает БД (`psql`, креды
из контейнера) и media, гонит `artisan migrate`. Пароль/borg на стороне CI не нужны.

---

## Модель конфигурации

### Весь `.env` — один Docker secret

Конфиг приложения приходит **целым `.env`**, смонтированным в `/var/www/html/.env`.
Не дублируй Laravel-переменные в `environment:` compose: phpdotenv
(`Dotenv::createImmutable`) **не перетирает** уже существующие переменные окружения,
поэтому строка в `environment:` молча победит `.env`, и отладка «кто где выиграл»
превращается в ад. Один источник — `.env`.

Единственное исключение — `CADDY_GLOBAL_OPTIONS: "auto_https off"` на сервисе `app`:
его читает FrankenPHP/Caddy из OS env (про `.env` Caddy не знает), а не Laravel.
Конфликта нет.

`APP_KEY`, `DB_PASSWORD`, `REDIS_PASSWORD` тоже живут внутри `.env` — поэтому образу
**не нужен** entrypoint, читающий `/run/secrets/*`.

### Версионирование по git-sha

Swarm-секреты иммутабельны: поменять содержимое нельзя, только создать новый.
Поэтому имя `.env`-секрета версионируется — `laravel_env_<git-sha>`:

```yaml
secrets:
  app_env:
    external: true
    name: laravel_env_${ENV_VERSION}   # ENV_VERSION = git rev-parse --short HEAD
```

Новый sha → новое имя → Swarm видит изменение спеки таска → rolling update с новым
`.env`. Это и есть механизм доставки конфига.

### Три секрета

| Секрет | Версионируется | Кто читает |
|---|---|---|
| `laravel_env_<sha>` | да (по git-sha) | приложение (смонтирован как `/var/www/html/.env`) |
| `laravel_db_password` | нет | контейнер postgres (`POSTGRES_PASSWORD_FILE`) |
| `laravel_redis_password` | нет | контейнер redis (`requirepass`) |

**Ловушка консистентности:** `DB_PASSWORD` внутри `.env` и секрет
`laravel_db_password` — одно и то же значение (одно читает Laravel, другое —
postgres). То же для redis. CI выводит db/redis-секреты grep'ом из того же `.env`,
поэтому разъехаться они не могут — не создавай их вручную из разных источников.

**Важно про postgres:** `POSTGRES_PASSWORD` читается только при первичном `initdb`
(первый старт с пустым volume). Пересоздание секрета пароль в БД **не изменит** —
для смены нужен `ALTER USER ... PASSWORD` внутри контейнера, плюс новый `.env` с тем
же значением.

---

## Bootstrap (первый деплой руками, пока нет CI)

```bash
cd /path/to/project
cp .env.example .env && "$EDITOR" .env       # заполнить APP_KEY, пароли, домен

ENV_VERSION=$(git rev-parse --short HEAD)
docker secret create "laravel_env_${ENV_VERSION}" .env
grep '^DB_PASSWORD='    .env | cut -d= -f2- | tr -d '\n' | docker secret create laravel_db_password -
grep '^REDIS_PASSWORD=' .env | cut -d= -f2- | tr -d '\n' | docker secret create laravel_redis_password -

export IMAGE_TAG=latest ENV_VERSION
export APP_DOMAIN=laravel-staging.example.com
export DB_DATABASE=laravel DB_USERNAME=laravel   # == DB_* в .env
docker login ghcr.io                             # если образ приватный
docker stack deploy -c docker-compose.yml --with-registry-auth laravel
```

Последующие деплои — CI проекта (см. `.github/workflows/deploy.yml`).

---

## Zero-downtime

Rolling update в Swarm работает только при совпадении нескольких условий — часть на
стороне инфры (gitops), часть на стороне образа.

**В этом compose:**
- `update_config.order: start-first` на `app`/`worker` — новый контейнер поднимается
  до остановки старого.
- `update_config.order: stop-first` на `scheduler` — наоборот, чтобы на раскатке не
  крутились два `schedule:work` и задачи не запустились дважды.
- Traefik healthcheck (`/up`, `interval=1s`) — трафик не уходит в неготовую реплику.
- retry-middleware (`attempts=4`, `initialInterval=50ms`) — запрос, попавший в
  гасящуюся реплику, прозрачно повторяется на живой.
- `worker`/`scheduler` — `restart_policy.condition: any`: `queue:work --max-time` и
  `schedule:work` штатно выходят с кодом 0; при `on-failure` Swarm не перезапустил бы
  их и сервис деградировал бы в «однократный».
- `worker.stop_grace_period: 120s` — покрывает самый долгий job (подними выше самого
  большого `$timeout` среди job-классов).

**Должно быть в образе Laravel:**
- Роут `/up` без auth/CSRF/session/обращений к БД.
- `.env` монтируется файлом — entrypoint для чтения `/run/secrets/*` **не нужен**.
- Deploy-скрипт на время миграций включает режим обслуживания:
  `artisan down` → `docker stack deploy` → ждём готовности реплик → миграции →
  `artisan up`. Флаг обслуживания хранится в Redis (`MAINTENANCE_STORE=redis`), иначе
  новые реплики его не увидят.
