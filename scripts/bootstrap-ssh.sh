#!/usr/bin/env bash
#
# Install the controller's Ansible SSH public key on every node via SSM.
#
# Needed once per node (and again after any fresh terraform apply) before the
# SSH-over-SSM transport can be used. Safe to re-run. Port 22 stays closed in
# the security groups: the SSM agent reaches sshd on localhost.
#
# Usage: scripts/bootstrap-ssh.sh

set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
export PATH="$HOME/.local/bin:$PATH"

KEY=".state/ansible-ssh-key"
mkdir -p .state && chmod 700 .state

if [ ! -f "$KEY" ]; then
  ssh-keygen -t ed25519 -N "" -C "ansible@poc2" -f "$KEY" >/dev/null
  chmod 600 "$KEY"
  echo "generated $KEY"
fi

PUB="$(cat "$KEY.pub")"
REGION="$(terraform output -raw aws_region)"

mapfile -t NODES < <(terraform output -json nodes | python3 -c '
import json, sys
for name, n in json.load(sys.stdin).items():
    print(n["instance_id"], name)
')

ok=0
for pair in "${NODES[@]}"; do
  iid="${pair%% *}"
  name="${pair##* }"
  cmd="install -d -m 700 -o ubuntu -g ubuntu /home/ubuntu/.ssh
touch /home/ubuntu/.ssh/authorized_keys
chown ubuntu:ubuntu /home/ubuntu/.ssh/authorized_keys
chmod 600 /home/ubuntu/.ssh/authorized_keys
grep -qxF '$PUB' /home/ubuntu/.ssh/authorized_keys || echo '$PUB' >> /home/ubuntu/.ssh/authorized_keys
echo key-installed"
  params=$(python3 -c 'import json,sys; print(json.dumps({"commands":[sys.argv[1]]}))' "$cmd")
  cid=$(aws --region "$REGION" ssm send-command --instance-ids "$iid" \
        --document-name AWS-RunShellScript --parameters "$params" \
        --query Command.CommandId --output text)
  s="pending"
  for _ in $(seq 1 30); do
    s=$(aws --region "$REGION" ssm get-command-invocation --command-id "$cid" \
        --instance-id "$iid" --query Status --output text 2>/dev/null || echo pending)
    case "$s" in Success|Failed|Cancelled|TimedOut) break ;; esac
    sleep 2
  done
  if [ "$s" = "Success" ]; then
    echo "$name: key installed"
    ok=$((ok + 1))
  else
    echo "$name: FAILED ($s)"
  fi
done

echo "$ok/${#NODES[@]} nodes have the Ansible SSH key"
[ "$ok" -eq "${#NODES[@]}" ]
