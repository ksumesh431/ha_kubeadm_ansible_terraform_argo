#!/usr/bin/env bash
#
# Controller bootstrap for Step 2: uv virtualenv, pinned Python dependencies and
# pinned Ansible collections. No infrastructure is touched.
#
# Usage: scripts/bootstrap-ansible.sh

set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
export PATH="$HOME/.local/bin:$PATH"

command -v uv >/dev/null || {
  echo "uv not found. Install it first (https://docs.astral.sh/uv/)." >&2
  exit 2
}

# Secrets and keys live here, never in git.
install -d -m 0700 .state .pki

uv venv .venv --python 3.14

# shellcheck disable=SC1091
source .venv/bin/activate

uv pip install --quiet -r ansible/requirements.txt
ansible --version | head -n 1

ansible-galaxy collection install -r ansible/requirements.yml -p .ansible/collections

echo
echo "Collections installed:"
ANSIBLE_COLLECTIONS_PATH="$PWD/.ansible/collections" ansible-galaxy collection list 2>/dev/null \
  | grep -E '^(amazon|ansible|community|kubernetes)\.' || true
