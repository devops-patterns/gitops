#!/usr/bin/env bash
# One-time setup: create venv, install Ansible + Galaxy collections.
# Run from the project root:  ./scripts/install.sh
set -euo pipefail

VENV="${VENV:-.venv}"

# Check system prerequisites
command -v python3 >/dev/null 2>&1 || {
    echo "ERROR: python3 not found. Install: sudo apt install python3"
    exit 1
}

python3 -c 'import ensurepip, venv' 2>/dev/null || {
    PYVER=$(python3 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")')
    echo "ERROR: python3-venv/ensurepip missing."
    echo "Install: sudo apt install python${PYVER}-venv"
    exit 1
}

command -v ssh-agent >/dev/null 2>&1 || {
    echo "ERROR: ssh-agent not found. Install: sudo apt install openssh-client"
    exit 1
}

# Create venv if missing or broken
if [ ! -f "$VENV/bin/pip" ]; then
    rm -rf "$VENV"
    python3 -m venv "$VENV"
fi

# Install Ansible (+ ansible-lint for `make lint`)
"$VENV/bin/pip" install --quiet --upgrade pip ansible ansible-lint

# Install Galaxy collections
"$VENV/bin/ansible-galaxy" collection install -r requirements.yml

echo "Done. Next: source ./scripts/activate.sh"
