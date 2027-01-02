#!/usr/bin/env bash
#
# Step 1 validation gate. READ-ONLY: it only describes resources and runs
# read-only checks over SSM. It never creates, changes or destroys anything.
#
# Usage: scripts/validate-step1.sh
#
# Exit code 0 means every check passed. Item 4 of the runbook gate (NLB targets
# healthy on 6443) is explicitly deferred to Step 2: nothing listens on 6443
# before kube-apiserver exists, so the script reports it as expected-unhealthy.

set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

need() {
  command -v "$1" >/dev/null 2>&1 || { printf 'missing required command: %s\n' "$1" >&2; exit 2; }
}
need aws
need terraform
need python3

fail=0
pass() { printf '  PASS  %s\n' "$*"; }
bad()  { printf '  FAIL  %s\n' "$*"; fail=$((fail + 1)); }
info() { printf '  INFO  %s\n' "$*"; }
head1() { printf '\n== %s\n' "$*"; }

REGION="$(terraform output -raw aws_region)"
NLB_ARN="$(terraform output -raw nlb_arn)"
TG_ARN="$(terraform output -raw target_group_arn)"
NODES_JSON="$(terraform output -json nodes)"
SG_JSON="$(terraform output -json security_group_ids)"

# NODES lines are: hostname role private_ip instance_id subnet_id
mapfile -t NODES < <(python3 -c '
import json, sys
for name, n in json.load(sys.stdin).items():
    print(name, n["role"], n["private_ip"], n["instance_id"], n["subnet_id"])
' <<<"$NODES_JSON")

SG_IDS="$(python3 -c 'import json,sys; print(" ".join(json.load(sys.stdin).values()))' <<<"$SG_JSON")"

NODE_IDS=()
for line in "${NODES[@]}"; do
  read -r _hostname _role _ip iid _subnet <<<"$line"
  NODE_IDS+=("$iid")
done
NODE_ID_CSV="$(IFS=,; echo "${NODE_IDS[*]}")"

read -r EXPECTED_CP EXPECTED_ETCD EXPECTED_WORKER < <(python3 -c '
import json, sys
roles = [n["role"] for n in json.load(sys.stdin).values()]
print(roles.count("control-plane"), roles.count("etcd"), roles.count("worker"))
' <<<"$NODES_JSON")

# ------------------------------------------------------------------------------
head1 "1. Terraform outputs"
# ------------------------------------------------------------------------------
EXPECTED="${#NODES[@]}"
if [ "$EXPECTED" -eq $((EXPECTED_CP + EXPECTED_ETCD + EXPECTED_WORKER)) ] && [ "$EXPECTED_ETCD" -ge 3 ] && [ "$EXPECTED_CP" -ge 1 ] && [ "$EXPECTED_WORKER" -ge 1 ]; then
  pass "outputs describe $EXPECTED nodes ($EXPECTED_CP control plane(s), $EXPECTED_ETCD etcd, $EXPECTED_WORKER worker(s))"
else
  bad "outputs describe $EXPECTED nodes ($EXPECTED_CP control plane(s), $EXPECTED_ETCD etcd, $EXPECTED_WORKER worker(s))"
fi

info "NLB DNS: $(terraform output -raw nlb_dns_name)"
info "API endpoint: $(terraform output -raw kubernetes_api_endpoint)"

# ------------------------------------------------------------------------------
head1 "2. Instances: running, private subnet, no public IP, planned address"
# ------------------------------------------------------------------------------
while read -r iid state ip pub sid; do
  hostname=""
  expected_ip=""
  expected_subnet=""
  for line in "${NODES[@]}"; do
    read -r h role planned_ip planned_iid planned_subnet <<<"$line"
    if [ "$planned_iid" = "$iid" ]; then
      hostname="$h"
      expected_ip="$planned_ip"
      expected_subnet="$planned_subnet"
      break
    fi
  done

  problems=""
  [ -n "$hostname" ] || problems="$problems not-in-outputs"
  [ "$state" = "running" ] || problems="$problems state=$state"
  [ "$pub" = "None" ] || problems="$problems public-ip=$pub"
  [ "$sid" = "$expected_subnet" ] || problems="$problems subnet=$sid"
  [ "$ip" = "$expected_ip" ] || problems="$problems ip=$ip"

  if [ -z "$problems" ]; then
    pass "$hostname running ip=$ip subnet=$sid public=none"
  else
    bad "$hostname:$problems"
  fi
done < <(aws --region "$REGION" ec2 describe-instances \
  --instance-ids "${NODE_IDS[@]}" \
  --query 'Reservations[].Instances[].[InstanceId,State.Name,PrivateIpAddress,PublicIpAddress,SubnetId]' \
  --output text)

# ------------------------------------------------------------------------------
head1 "3. Security groups: no 0.0.0.0/0 ingress, no SSH, expected ports present"
# ------------------------------------------------------------------------------
SG_REPORT="$(aws --region "$REGION" ec2 describe-security-groups \
  --group-ids $SG_IDS --output json | python3 -c '
import json, sys

by_id = {v: k for k, v in json.loads(sys.argv[1]).items()}
d = json.load(sys.stdin)
problems = []
seen = set()

for sg in d["SecurityGroups"]:
    key = by_id.get(sg["GroupId"], sg["GroupName"])
    for p in sg["IpPermissions"]:
        proto, frm, to = p.get("IpProtocol"), p.get("FromPort"), p.get("ToPort")
        seen.add((key, proto, frm))
        if any(r.get("CidrIp") == "0.0.0.0/0" for r in p.get("IpRanges", [])):
            problems.append(f"{key} {proto}/{frm} allows 0.0.0.0/0")
        if str(frm) == "22" or str(to) == "22":
            problems.append(f"{key} has an SSH (22) rule")

expected = [
    ("etcd", "tcp", 2380),
    ("cp", "tcp", 6443),
    ("cp", "udp", 8472),
    ("cp", "tcp", 4240),
    ("worker", "tcp", 10250),
    ("worker", "tcp", 4240),
]
for e in expected:
    if e not in seen:
        problems.append(f"missing {e[0]} {e[1]}/{e[2]}")

print("FAIL|" + " ; ".join(problems) if problems else "OK|no 0.0.0.0/0 ingress, no SSH rule, expected ports present")
' "$SG_JSON")"

case "$SG_REPORT" in
  OK\|*)   pass "${SG_REPORT#OK|}" ;;
  FAIL\|*) bad "${SG_REPORT#FAIL|}" ;;
  *)       bad "security group check produced no result" ;;
esac

# ------------------------------------------------------------------------------
head1 "4. SSM-only access channel"
# ------------------------------------------------------------------------------
# A freshly applied node installs the SSM agent with snap and registers within a
# few minutes, so wait for registration instead of failing the gate immediately.
ONLINE=0
for attempt in $(seq 1 40); do
  ONLINE="$(aws --region "$REGION" ssm describe-instance-information \
    --filters "Key=InstanceIds,Values=$NODE_ID_CSV" \
    --query "length(InstanceInformationList[?PingStatus=='Online'])" --output text)"
  [ "$ONLINE" -eq "$EXPECTED" ] && break
  [ "$attempt" -eq 1 ] && info "waiting for the SSM agent to register (this can take a few minutes after apply)"
  sleep 15
done

if [ "$ONLINE" -eq "$EXPECTED" ]; then
  pass "$ONLINE/$EXPECTED nodes registered Online with SSM"
else
  bad "$ONLINE/$EXPECTED nodes registered Online with SSM"
fi

ssm_send() {
  local command="$1"
  shift
  aws --region "$REGION" ssm send-command \
    --instance-ids "$@" \
    --document-name AWS-RunShellScript \
    --comment "poc2 step1 validation" \
    --parameters "commands=$command" \
    --query 'Command.CommandId' --output text
}

ssm_wait() {
  local cmd_id="$1" iid="$2" status
  for _ in $(seq 1 60); do
    status="$(aws --region "$REGION" ssm get-command-invocation \
      --command-id "$cmd_id" --instance-id "$iid" --query Status --output text 2>/dev/null || true)"
    case "$status" in
      Success)
        aws --region "$REGION" ssm get-command-invocation \
          --command-id "$cmd_id" --instance-id "$iid" \
          --query StandardOutputContent --output text
        return 0
        ;;
      Failed|Cancelled|TimedOut)
        info "SSM command $status on $iid"
        return 1
        ;;
    esac
    sleep 2
  done
  info "SSM command timed out on $iid"
  return 1
}

# NAT egress: one node per role must reach registries and GitHub over the NAT.
declare -A ROLE_SAMPLE=()
for line in "${NODES[@]}"; do
  read -r hostname role _ip iid _subnet <<<"$line"
  if [ -z "${ROLE_SAMPLE[$role]:-}" ]; then ROLE_SAMPLE[$role]="$hostname:$iid"; fi
done

EGRESS_CMD="curl -sS -m 10 -o /dev/null https://registry.k8s.io/v2/ && curl -sS -m 10 -o /dev/null https://github.com && echo POC2_EGRESS_OK"
for role in "${!ROLE_SAMPLE[@]}"; do
  hostname="${ROLE_SAMPLE[$role]%%:*}"
  iid="${ROLE_SAMPLE[$role]##*:}"
  cmd_id="$(ssm_send "$EGRESS_CMD" "$iid")"
  result="$(ssm_wait "$cmd_id" "$iid" | tr -d '\r' || true)"
  if grep -q 'POC2_EGRESS_OK' <<<"$result"; then
    pass "NAT egress works from $hostname ($role)"
  else
    bad "NAT egress failed from $hostname ($role)"
  fi
done

# Readiness marker on every node.
READY_CMD="test -f /etc/poc2/step1-ready && echo POC2_READY_OK"
READY_CMD_ID="$(ssm_send "$READY_CMD" "${NODE_IDS[@]}")"
READY_OK=0
for line in "${NODES[@]}"; do
  read -r hostname _role _ip iid _subnet <<<"$line"
  result="$(ssm_wait "$READY_CMD_ID" "$iid" | tr -d '\r' || true)"
  if grep -q 'POC2_READY_OK' <<<"$result"; then
    READY_OK=$((READY_OK + 1))
  else
    bad "cloud-init readiness marker missing on $hostname"
  fi
done
if [ "$READY_OK" -eq "$EXPECTED" ]; then
  pass "cloud-init completed on $READY_OK/$EXPECTED nodes"
fi

# ------------------------------------------------------------------------------
head1 "5. NLB configuration and target registration"
# ------------------------------------------------------------------------------
SCHEME="$(aws --region "$REGION" elbv2 describe-load-balancers --load-balancer-arns "$NLB_ARN" \
  --query 'LoadBalancers[0].Scheme' --output text)"
if [ "$SCHEME" = "internal" ]; then
  pass "NLB scheme is internal"
else
  bad "NLB scheme is $SCHEME, expected internal"
fi

CZ="$(aws --region "$REGION" elbv2 describe-load-balancer-attributes --load-balancer-arn "$NLB_ARN" \
  --query "Attributes[?Key=='load_balancing.cross_zone.enabled'].Value | [0]" --output text)"
if [ "$CZ" = "true" ]; then
  pass "cross-zone load balancing enabled"
else
  bad "cross-zone load balancing is $CZ"
fi

LISTENER_PORTS="$(aws --region "$REGION" elbv2 describe-listeners --load-balancer-arn "$NLB_ARN" \
  --query 'Listeners[].Port' --output text)"
if [ "$LISTENER_PORTS" = "6443" ]; then
  pass "exactly one listener on 6443"
else
  bad "listener ports are: $LISTENER_PORTS"
fi

TARGET_STATES="$(aws --region "$REGION" elbv2 describe-target-health --target-group-arn "$TG_ARN" \
  --query 'TargetHealthDescriptions[].[Target.Id,TargetHealth.State]' --output text)"
TARGET_COUNT="$(grep -c . <<<"$TARGET_STATES" || true)"
if [ "$TARGET_COUNT" -eq "$EXPECTED_CP" ]; then
  pass "$EXPECTED_CP targets registered in the API target group"
else
  bad "$TARGET_COUNT targets registered, expected $EXPECTED_CP"
fi

TARGET_HEALTHY=0
while read -r tid tstate; do
  [ -n "$tid" ] || continue
  if [ "$tstate" = "healthy" ]; then
    pass "target $tid healthy"
    TARGET_HEALTHY=$((TARGET_HEALTHY + 1))
  else
    info "target $tid is $tstate (expected before Step 2: kube-apiserver does not exist yet)"
  fi
done <<<"$TARGET_STATES"

if [ "$TARGET_HEALTHY" -eq "$EXPECTED_CP" ]; then
  info "Runbook gate item 4 satisfied: all $EXPECTED_CP API targets are healthy."
else
  info "Runbook gate item 4 (healthy 6443 targets) is deferred to Step 2 by design."
fi

# ------------------------------------------------------------------------------
printf '\n'
if [ "$fail" -eq 0 ]; then
  printf 'STEP 1 VALIDATION PASSED\n'
  exit 0
fi
printf 'STEP 1 VALIDATION FAILED: %d check(s) failed\n' "$fail"
exit 1
