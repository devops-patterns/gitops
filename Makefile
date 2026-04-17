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

deploy-infra:
	$(RUN) ansible-playbook playbooks/deploy-infra.yml $(INV)

deploy-stacks:
	$(RUN) ansible-playbook playbooks/deploy-stacks.yml $(INV) -e project=$(PROJECT)

backup:
	$(RUN) ansible-playbook playbooks/backup.yml $(INV) -e project=$(PROJECT)

restore-db:
	$(RUN) ansible-playbook playbooks/restore-db.yml $(INV) -e project=$(PROJECT)

update-dns:
	$(RUN) ansible-playbook playbooks/update-dns.yml $(INV)

upgrade:
	$(RUN) ansible-playbook playbooks/upgrade.yml $(INV)

check:
	$(RUN) ansible-playbook playbooks/provision.yml $(INV) --check --diff

lint:
	$(RUN) ansible-lint playbooks/

.PHONY: install provision deploy-infra deploy-stacks backup restore-db update-dns upgrade check lint
