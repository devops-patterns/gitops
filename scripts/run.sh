#!/usr/bin/env bash
# Wrapper that loads .env and runs the given command with a dedicated SSH key.
# Writes DEPLOY_SSH_PRIVATE_KEY to a temp file and tells Ansible to use it
# exclusively — avoids "too many authentication failures" when the user's
# ~/.ssh/id_* files would otherwise be tried first.
#
# Used by Makefile targets as a prefix:
#   ./scripts/run.sh ansible-playbook playbooks/provision.yml -i ...
set -euo pipefail

VENV="${VENV:-.venv}"

if [ ! -f .env ]; then
    echo "ERROR: .env not found. Copy from .env.example and fill in."
    exit 1
fi

if [ ! -f "$VENV/bin/ansible-playbook" ]; then
    echo "ERROR: venv not initialized. Run: ./scripts/install.sh"
    exit 1
fi

set -a
. ./.env
set +a

KEY_FILE=$(mktemp)
trap 'rm -f "$KEY_FILE"' EXIT
chmod 600 "$KEY_FILE"
printf '%b\n' "$DEPLOY_SSH_PRIVATE_KEY" > "$KEY_FILE"

export PATH="$PWD/$VENV/bin:$PATH"
export ANSIBLE_HOST_KEY_CHECKING=false
export ANSIBLE_PRIVATE_KEY_FILE="$KEY_FILE"
# IdentitiesOnly=yes → ssh uses ONLY the key above, not ~/.ssh/id_* defaults.
# Prevents "too many authentication failures" on local machines with other keys.
# Set here (not in ansible.cfg) so CI runners keep using ssh-agent as usual.
export ANSIBLE_SSH_ARGS="-o ControlMaster=auto -o ControlPersist=60s -o StrictHostKeyChecking=no -o IdentitiesOnly=yes"

exec "$@"
