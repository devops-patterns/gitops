ENV ?= staging
PROJECT ?= laravel
INV := -i inventories/$(ENV)/hosts.yml
RUN := ./scripts/run.sh

# For fresh-server provisioning, prepend INITIAL_USER=root (and INITIAL_PORT if non-22):
#   INITIAL_USER=root make provision ENV=staging

install:
	./scripts/install.sh

provision:
	$(RUN) ansible-playbook playbooks/provision.yml $(INV)

# Настройка backup-сервера (свой VPS) — отдельный inventory, аддитивно.
provision-backup-server:
	$(RUN) ansible-playbook playbooks/provision-backup-server.yml -i inventories/backup/hosts.yml

deploy-infra:
	$(RUN) ansible-playbook playbooks/deploy-infra.yml $(INV)

backup:
	$(RUN) ansible-playbook playbooks/backup.yml $(INV) -e project=$(PROJECT)

# Восстановление ОДНОГО проекта (по умолчанию laravel): make restore-db ENV=staging PROJECT=<name>
restore-db:
	$(RUN) ansible-playbook playbooks/restore-db.yml $(INV) -e project=$(PROJECT)

# Восстановить ВСЕ проекты (только первичная раскатка) — цикл по active_projects.
restore-all:
	$(RUN) ansible-playbook playbooks/restore-db.yml $(INV) -e restore_all=true

# Скачать plain-дамп проекта (db.sql + storage.tar.gz) в ./dumps/ — без borg и пароля.
fetch-dump:
	$(RUN) ansible-playbook playbooks/fetch-dump.yml $(INV) -e project=$(PROJECT)

update-dns:
	$(RUN) ansible-playbook playbooks/update-dns.yml $(INV)

upgrade:
	$(RUN) ansible-playbook playbooks/upgrade.yml $(INV)

check:
	$(RUN) ansible-playbook playbooks/provision.yml $(INV) --check --diff

lint:
	$(RUN) ansible-lint playbooks/

.PHONY: install provision provision-backup-server deploy-infra backup restore-db restore-all fetch-dump update-dns upgrade check lint
