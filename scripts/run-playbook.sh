#!/usr/bin/env bash
#
# Run an Ansible playbook from the uv virtualenv with the pinned collections.
#
# Usage: scripts/run-playbook.sh site.yml [extra ansible-playbook args]

set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../ansible"

export PATH="$HOME/.local/bin:$PATH"

if [ ! -x ../.venv/bin/ansible-playbook ]; then
  echo "ansible-playbook not found. Run scripts/bootstrap-ansible.sh first." >&2
  exit 2
fi

# shellcheck disable=SC1091
source ../.venv/bin/activate

export ANSIBLE_COLLECTIONS_PATH="$PWD/../.ansible/collections"
export POC2_REPO_ROOT="$(cd .. && pwd)"

exec ansible-playbook "$@"
