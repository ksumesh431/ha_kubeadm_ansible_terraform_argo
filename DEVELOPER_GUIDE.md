# Developer Guide — poc_2_self_managed

Self-managed Kubernetes lab on AWS: external etcd, kubeadm control planes
behind an internal NLB, Cilium CNI, Argo CD, etcd quorum tests, and GPU nodes.

This guide is the operational companion to:

| Document | Purpose |
|---|---|
| `K8S_IAC_RUNBOOK.md` | The five numbered steps, their gates, and the stop rules |
| `TERRAFORM.md` | Terraform guardrails (state, pins, secrets, tagging) |
| `DEVELOPER_GUIDE.md` | This file: how to actually run, verify and change the stack |

**Status (verified 2026-12-30):** Steps 1-3 complete and validated on a live
build (Kubernetes 1.36.8, external etcd 3.7.4, Cilium 1.20.5 with kube-proxy
replacement, Argo CD 10.20.9 syncing `poc2-demo` from GitHub). Step 4 is
complete: 4A (etcd 3 -> 5), 4B (etcd-5 stopped, quorum held with 4 of 5) and 4C
(5 -> 3, etcd-4/5 removed) all passed their gates. The 2026-12-30 validation
used 3 control planes and t3.medium CP/worker. Current tfvars (budget
price/perf): 3 etcd (`t3a.small`), 1 control plane (`t3a.medium`, single /
non-HA), 1 worker (`t3a.medium`); `control_plane_count` accepts 1 or 3. On
2027-01-02 the single-control-plane t3a layout passed `site.yml` with both
gates green after the NLB self-hairpin fix (section 10). Step 5 is not
started.

---

## 1. Architecture at a glance

| Role | Count | Instance | Private IPs | Notes |
|---|---|---|---|---|
| etcd | 3 | `t3a.small` | `10.30.0.10`, `10.30.4.10`, `10.30.8.10` | systemd service, no kubelet/containerd |
| control plane | 1 (or 3) | `t3a.medium` | `10.30.1.10` (`10.30.5.10`, `10.30.9.10` when 3) | kubeadm, NLB targets on 6443; 1 = non-HA budget mode |
| worker | 1 | `t3a.medium` | `10.30.2.10` | Cilium, Argo CD, lab workloads. Runbook lists 2 workers; 1 is a deliberate cost deviation |

Budget price/perf sizing: `t3a.small` etcd / `t3a.medium` control plane and
worker, all burstable with standard CPU credits (`cpu_credits = standard`).

- VPC `10.30.0.0/16`, 9 private /24s (one per role per AZ) + 3 public /24s.
- Single NAT gateway; VPC flow logs off; SSM interface endpoints off (NAT suffices).
- Internal NLB, TCP passthrough on 6443, cross-zone enabled.
- **No SSH listener, no key pair.** All access is SSM Session Manager.
- Pod CIDR `10.244.0.0/16`, service CIDR `10.96.0.0/12`.

### Pinned versions

| Component | Version | Why |
|---|---|---|
| Terraform | >= 1.11 (1.17.3 in use) | S3 native state locking |
| AWS provider | `~> 6.0` (6.75.0 locked) | |
| Kubernetes | **1.36.8** | Cilium 1.20.5 e2e-tests 1.33–1.36; 1.37 is outside that matrix |
| containerd | 2.2.2 (Ubuntu 26.04) | `SystemdCgroup=true`, sandbox `pause:3.10.2` |
| etcd | **3.7.4** | kubeadm 1.36 bundles 3.7.0; same minor |
| Cilium | **1.20.5** | kube-proxy replacement, VXLAN |
| Helm | **4.3.3** | `--atomic` renamed to `--rollback-on-failure` |
| ansible-core | 2.22.1 | requires Python >= 3.13 |
| Collections | amazon.aws 12.2.0, ansible.posix 2.2.2, community.general 14.1.0, community.crypto 3.6.0, kubernetes.core 6.6.0 | |
| session-manager-plugin | 1.2.896.0 | RPM, required by the SSM connection plugin |

---

## 2. Prerequisites

On the controller (this machine, Azure Linux 4.0 under WSL):

- `terraform` (>= 1.11), `tflint`, `aws` CLI v2, `uv`, `python3` >= 3.13
- AWS credentials with permission to manage the stack (`cli-user` has
  `AdministratorAccess`)
- **session-manager-plugin** — required by `amazon.aws.aws_ssm`. Install once:

```bash
sudo scripts/install-session-manager-plugin.sh
```

Azure Linux has no `cpio`/`bsdtar`, so a userland RPM extraction is not
practical; the script installs the pinned RPM system-wide and verifies its
sha256.

---

## 3. Repository layout

```
poc_2_self_managed/
  versions.tf variables.tf locals.tf network.tf security_groups.tf nlb.tf
  iam.tf compute.tf outputs.tf ansible_transfer.tf
  poc_2.auto.tfvars            # single source of truth for Terraform
  tests/step1.tftest.hcl
  charts/poc2-demo/            # Helm chart Argo CD syncs from GitHub
  docs/argo-private-repo.md    # private-repo procedure, not used today
  scripts/
    validate-step1.sh          # read-only Step 1 gate
    install-session-manager-plugin.sh
    bootstrap-ansible.sh       # uv venv + pinned collections
    bootstrap-ssh.sh           # push the controller SSH key to all nodes (SSH-over-SSM)
    ssm-ssh-proxy.py           # strips the AWS CLI banner from the SSH-over-SSM stream
    render-terraform-vars.sh   # terraform output -> ansible vars
    run-playbook.sh            # activate venv, set collection path, run
  ansible/
    ansible.cfg
    site.yml                   # imports every phase in order
    prepare.yml kube-packages.yml etcd-pki.yml etcd.yml
    control-plane.yml workers.yml cilium.yml validate.yml
    argocd.yml validate-step3.yml
    etcd-scale-up.yml etcd-fault.yml etcd-scale-down.yml validate-step4.yml
    group_vars/all/00-static.yml   # pins, CIDRs, lifetimes, paths
    group_vars/poc2.yml            # SSM connection + become
    inventory/poc2.aws_ec2.yml     # dynamic inventory from tags
    roles/…                        # common, kube_packages, etcd_pki, etcd,
                                   # control_plane_init/join, worker_join,
                                   # wait_for_api, helm, cilium, argocd
```

Generated, gitignored, never committed:

| Path | Contents |
|---|---|
| `.pki/` | etcd CA and certificates (CA key lives only here) |
| `.state/` | kubeadm bootstrap token, `ca-cert-hash`, `cp-pki/` (reusable control-plane PKI), `ansible-ssh-key` (SSH-over-SSM key) |
| `.venv/`, `.ansible/` | controller tooling |
| `ansible/group_vars/all/10-terraform.yml` | NLB DNS, instance ids, etcd members |

---

## 4. Full run sequence

Run everything from the repository root with the local tooling on `PATH`.
Run only **one** Ansible playbook at a time; concurrent runs collide on
ControlMaster sockets and Helm locks.

```bash
cd ~/scripts_wsl/k8s_gpu_workloads_project/poc_2_self_managed
export PATH="$HOME/.local/bin:$PATH"
```

### 4.1 One-time controller setup

```bash
sudo scripts/install-session-manager-plugin.sh   # SSM plugin (sudo; idempotent)
scripts/bootstrap-ansible.sh                     # uv venv + pinned collections
terraform init                                   # first checkout only (S3 backend)
```

### 4.2 Fresh build from zero (Steps 1-3)

```bash
# 1. Infrastructure: VPC, SGs, NLB, 5 nodes (3 etcd + 1 CP + 1 worker), transfer bucket
terraform apply

# 2. Render AWS-derived Ansible variables (NLB DNS, instance ids, etcd members)
scripts/render-terraform-vars.sh

# 3. Step 1 gate: waits for all nodes SSM Online and cloud-init, then asserts
scripts/validate-step1.sh

# 4. Push the controller SSH key to all nodes (SSH-over-SSM transport)
scripts/bootstrap-ssh.sh

# 5. Build the cluster, install Cilium and Argo CD, run Step 2 + Step 3 gates
scripts/run-playbook.sh site.yml
```

`site.yml` runs, in order: `prepare` → `kube-packages` → `etcd-pki` → `etcd` →
`control-plane` → `workers` → `cilium` → `validate` → `argocd` →
`validate-step3`.

Argo CD can only sync once `charts/poc2-demo` is reachable in GitHub, so the
project must already be pushed (branch `main`) before `site.yml` runs; otherwise
Step 3 retries until it is pushed.

Every task is an SSH-over-SSM session (plus an S3 round trip for file
transfers), so a full run takes tens of minutes (about 20 min on 2026-12-30).
Run individual phases with `scripts/run-playbook.sh etcd.yml` while debugging.

### 4.3 Re-running the gates later

```bash
scripts/validate-step1.sh
scripts/run-playbook.sh validate.yml
scripts/run-playbook.sh validate-step3.yml
```

### 4.4 Step 4: etcd 3 -> 5 -> fault -> 3

```bash
# --- 4A: scale up 3 -> 5 ---
# edit poc_2.auto.tfvars: etcd_count = 5
terraform apply                              # 2 to add (etcd-4, etcd-5)
scripts/render-terraform-vars.sh
scripts/bootstrap-ssh.sh                     # new nodes need the Ansible SSH key
scripts/run-playbook.sh etcd-scale-up.yml
scripts/run-playbook.sh validate-step4.yml -e phase=4a

# --- 4B: fault injection (stops etcd on etcd-5) ---
scripts/run-playbook.sh etcd-fault.yml
scripts/run-playbook.sh validate-step4.yml -e phase=4b

# --- 4C: scale down 5 -> 3 ---
scripts/run-playbook.sh etcd-scale-down.yml
# edit poc_2.auto.tfvars: etcd_count = 3
terraform apply                              # 2 to destroy (etcd-4, etcd-5)
scripts/render-terraform-vars.sh
scripts/run-playbook.sh validate-step4.yml -e phase=4c

# Re-confirm the Step 2 and Step 3 gates at the final topology
scripts/run-playbook.sh validate.yml
scripts/run-playbook.sh validate-step3.yml
```

The current membership check runs on `etcd-1` (certs live in `/etc/etcd/`,
not `/etc/kubernetes/pki/etcd/`):

```bash
ETCDCTL_API=3 /usr/local/bin/etcdctl \
  --endpoints=https://10.30.0.10:2379,https://10.30.4.10:2379,https://10.30.8.10:2379 \
  --cacert=/etc/etcd/ca.crt \
  --cert=/etc/etcd/healthcheck-client.crt \
  --key=/etc/etcd/healthcheck-client.key \
  member list -w table
```

For 5 members add `https://10.30.0.11:2379,https://10.30.4.11:2379` to
`--endpoints`.

### 4.5 Teardown

```bash
terraform destroy
```

If destroy fails on the Ansible transfer bucket with `BucketNotEmpty` (one
delete marker per object after a few runs), clear the versions and markers, then
re-run destroy:

```bash
.venv/bin/python - <<'S3CLEAN'
import boto3
s3 = boto3.client("s3", region_name="ap-southeast-2")
bucket = "poc2-ansible-transfer-163458440178-ap-southeast-2"
while True:
    page = s3.list_object_versions(Bucket=bucket, MaxKeys=1000)
    objs = [{"Key": o["Key"], "VersionId": o["VersionId"]}
            for o in page.get("Versions", []) + page.get("DeleteMarkers", [])]
    if not objs:
        break
    for i in range(0, len(objs), 1000):
        s3.delete_objects(Bucket=bucket, Delete={"Objects": objs[i:i+1000], "Quiet": True})
S3CLEAN
terraform destroy
```

The Terraform state bucket `tf-statefile-bucket-29111999-new` is the persistent
backend and is intentionally left in place.

### Recovering from a failed run

Every phase is idempotent, so after fixing the cause you can either re-run
`site.yml` from the start, or resume at the phase that failed and continue in
order:

```bash
scripts/run-playbook.sh kube-packages.yml
scripts/run-playbook.sh etcd-pki.yml
scripts/run-playbook.sh etcd.yml
scripts/run-playbook.sh control-plane.yml
scripts/run-playbook.sh workers.yml
scripts/run-playbook.sh cilium.yml
scripts/run-playbook.sh validate.yml
scripts/run-playbook.sh argocd.yml
scripts/run-playbook.sh validate-step3.yml
```

`prepare.yml` only needs re-running if it failed. Re-running it is harmless, just
slow.

### Ansible transport: SSH over SSM

Ansible speaks SSH to each instance; the SSH connection is tunnelled through SSM
Session Manager (`AWS-StartSSHSession`), so port 22 stays closed in every
security group and no bastion is needed. One SSM session is opened per host and
reused for the play (`ControlMaster`/`ControlPersist`), with `pipelining = True`.

- `scripts/bootstrap-ssh.sh` generates `.state/ansible-ssh-key` if missing and
  installs the public key on `ubuntu` on every node via SSM. **Re-run it after
  any `terraform apply` that creates nodes.**
- `group_vars/poc2.yml` holds the ProxyCommand and pins
  `KexAlgorithms=curve25519-sha256`; `scripts/ssm-ssh-proxy.py` strips the AWS CLI
  `Starting session with SessionId` banner from the stream.
- Pure SSM transport is kept commented in `group_vars/poc2.yml` as a fallback
  (it works without sshd or the key, but is ~2x slower).
- Run only one playbook at a time: concurrent runs share the ControlMaster
  sockets and ssh falls back to a direct connection (name resolution failure).

### What each phase does

| Playbook | Hosts | Effect |
|---|---|---|
| `prepare.yml` | all nodes | base packages, `overlay`/`br_netfilter`, bridge and forwarding sysctls, swap assertion |
| `kube-packages.yml` | cluster nodes (control planes + workers) | containerd 2.2.2 (`SystemdCgroup`, `pause:3.10.2`, asserted), kubeadm/kubelet/kubectl 1.36.8 (version-asserted, held) |
| `etcd-pki.yml` | controller | CA (RSA-4096, 10y) + per-member server/peer + client certs (5y) into `.pki/` |
| `etcd.yml` | the etcd members | systemd etcd 3.7.4, mTLS, `initial-cluster`, then waits for quorum health |
| `control-plane.yml` | `control_plane[0]`, then rest | `kubeadm init --skip-phases=addon/kube-proxy`, fetch reusable PKI to `.state/cp-pki/`, wait for the local API, joins with that PKI pre-placed, then wait for all NLB targets healthy from the controller |
| `workers.yml` | worker nodes | `kubeadm join` with the pinned token and CA hash |
| `cilium.yml` | `control_plane[0]` | Helm 4.3.3, Cilium 1.20.5, `kubeProxyReplacement=true`, `ipam.mode=kubernetes` (Helm uses `--kube-apiserver https://127.0.0.1:6443`) |
| `validate.yml` | `control_plane[0]` + controller | the Step 2 gate (below) |
| `argocd.yml` | `control_plane[0]` | Helm 4.3.3, Argo CD chart 10.20.9, AppProject + Application pointing at `charts/poc2-demo` |
| `validate-step3.yml` | `control_plane[0]` | the Step 3 gate (below) |

---

## 5. Validation gates

### Step 1

```bash
scripts/validate-step1.sh
```

Asserts: all planned nodes (`etcd_count + control_plane_count + worker_count`;
5 with the current tfvars) running in their planned private subnet with no
public IP; no `0.0.0.0/0` ingress and no SSH rule; expected
8472/4240/10250/6443/2380 rules; every node `Online` in SSM (waits for
registration); NAT egress from one node per role; cloud-init marker on every
node; NLB internal, cross-zone, one listener on 6443, one registered target per
control plane.

The targets are `unhealthy` until Step 2 brings up kube-apiserver. The script
reports that as `INFO`, not a failure.

### Step 2

`validate.yml` asserts:

1. etcd membership matches the generated plan (etcd-1/2/3 at baseline), one
   elected leader, all endpoints healthy.
2. Every cluster node is `Ready` (read via the local API endpoint
   `127.0.0.1:6443` on the first control plane; the NLB path is checked
   separately from the workers).
3. Every `kube-system` pod `Running` (cilium, cilium-operator, coredns).
4. `cilium status --brief` reports OK.
5. A worker-1 pod pings a cp-1 pod (control-plane toleration) with 0% packet loss.
6. Every worker reaches `/readyz` through the NLB DNS name.
7. Every control-plane NLB target is `healthy` (closes Step 1's deferred item).

### Step 3

`validate-step3.yml` asserts:

1. Every Argo CD Deployment is available and every Argo CD pod is `Running`.
2. Application `poc2-demo` is `Synced` and `Healthy` with no `ComparisonError`
   condition (retried, because Argo CD polls Git every three minutes).
3. Both demo pods are `Running` on `worker-*` nodes and the Service has endpoints.
4. `repo-server` logs contain no authentication or TLS failure.

---

## 6. Accessing the cluster

**Shell on a node:**

```bash
aws ssm start-session --target <instance-id> --region ap-southeast-2
```

**kubectl on the nodes.** Only the control planes carry an admin credential:
`/root/.kube/config` is installed on every control plane from
`/etc/kubernetes/admin.conf`, then its server is rewritten to
`https://127.0.0.1:6443` (in both `control_plane_init` and `control_plane_join`;
the cluster entry is `{{ cluster_name }}` = `poc-2-k8s`, not `kubernetes`),
so plain `kubectl` works as root on any control plane. `admin.conf` itself keeps
the NLB DNS server; when using it directly on a node add
`--server=https://127.0.0.1:6443`. Workers have **no** admin kubeconfig by
design — their only kubeconfig is `/etc/kubernetes/kubelet.conf`, which
authenticates as `system:node:<name>` and cannot list cluster resources.

Running `kubectl` as root without a config falls back to the legacy endpoint
`http://localhost:8080` and fails with `connection refused`. That is expected.
Use one of:

```bash
kubectl get all -A                                              # as root on any control plane
kubectl --kubeconfig /etc/kubernetes/admin.conf --server=https://127.0.0.1:6443 get all -A
```

**kubectl from this laptop** (the NLB is internal-only). Forward 6443 from a
control-plane node, then use a kubeconfig whose server is `https://127.0.0.1:6443`
(`127.0.0.1` is in the apiserver certSANs):

```bash
aws ssm start-session --target <cp-instance-id> --region ap-southeast-2 \
  --document-name AWS-StartPortForwardingSessionToRemoteHost \
  --parameters '{"host":["127.0.0.1"],"portNumber":["6443"],"localPortNumber":["6443"]}'
```

Automation never uses this path: Ansible runs `kubectl` and `helm` on
`control_plane[0]` over SSM.

---

## 7. Secrets and state

| Material | Location | Never leaves |
|---|---|---|
| etcd CA private key | `.pki/etcd/ca.key` (0600) | the controller |
| etcd member/client certs | `.pki/etcd/**` | distributed per role |
| kubeadm bootstrap token | `.state/` (0600) | controller + API server |
| cluster CA (crt+key), front-proxy CA, SA key | `.state/cp-pki/` (fetched from the first control plane) | controller + control planes |
| CA discovery hash | `.state/ca-cert-hash` | controller + joining nodes |
| Terraform state | `s3://tf-statefile-bucket-29111999-new/poc_2/terraform.tfstate` | AWS |
| Ansible transfer objects | `poc2-ansible-transfer-…` | deleted after each run, 1-day expiry |

The current Git repository is public, so Argo CD holds **no** credential. The
procedure for a private repository (deploy key in SSM `SecureString`, Argo CD
repository Secret, host keys, rotation) is in `docs/argo-private-repo.md`.

The **etcd** CA private key never leaves the controller. Control planes receive
only `etcd/ca.crt` and `apiserver-etcd-client.{crt,key}`; kubeadm in external-etcd
mode never touches etcd certificates. The **cluster** CA private key is copied to
the control planes, which is exactly what `kubeadm --upload-certs` does.

---

## 8. Argo CD and GitOps

Argo CD runs in namespace `argocd` on the worker nodes, installed by
`ansible/argocd.yml` from chart **10.20.9** (Argo CD v3.6.4). dex and
notifications are disabled. The ApplicationSet controller has **no** `enabled`
toggle in this chart and always runs, so it is part of the footprint whether or
not it is used.

| Object | Name | Notes |
|---|---|---|
| AppProject | `poc2` | sources restricted to one repository, namespaced destinations, plus `Namespace` as the only cluster-scoped resource (needed by `CreateNamespace=true`) |
| Application | `poc2-demo` | `path: charts/poc2-demo`, branch `main`, automated prune + selfHeal |
| Destination namespace | `poc2-demo` | created by the sync (`CreateNamespace=true`) |

The Application syncs the chart that lives in this repository. To change the
demo, edit `charts/poc2-demo/values.yaml`, commit and push; Argo CD reconciles
within about three minutes and `kubectl -n poc2-demo get pods` shows the result.

### Accessing the UI and API

Argo CD keeps its TLS and is only reachable inside the cluster, so two
port-forwards are needed (the laptop cannot reach the internal NLB):

1. On the first control plane, in an SSM shell:

```bash
kubectl --kubeconfig /etc/kubernetes/admin.conf --server=https://127.0.0.1:6443 \
  -n argocd port-forward svc/argocd-server 8443:443
```

2. On this laptop:

```bash
aws ssm start-session --target <cp-instance-id> --region ap-southeast-2 \
  --document-name AWS-StartPortForwardingSessionToRemoteHost \
  --parameters '{"host":["127.0.0.1"],"portNumber":["8443"],"localPortNumber":["8443"]}'
```

3. Open `https://localhost:8443` and accept the self-signed certificate warning.
   For the CLI: `argocd login localhost:8443 --insecure`.

Admin password (username `admin`):

```bash
kubectl --kubeconfig /etc/kubernetes/admin.conf --server=https://127.0.0.1:6443 \
  -n argocd get secret argocd-initial-admin-secret \
  -o jsonpath='{.data.password}' | base64 -d; echo
```

Delete that Secret once a new password is set.

### Adding another application

Add another `Application` (or template it in `roles/argocd/templates/`), point
`path` at another chart in this repository, and extend the AppProject
`destinations` if it targets a new namespace. Keep `sourceRepos` restricted to
the single repository.

---

## 9. Changing things

| Change | Steps |
|---|---|
| Recreate infrastructure (`terraform destroy` + `apply`) | NLB DNS and instance ids change → **re-run `scripts/render-terraform-vars.sh`**, then `validate-step1.sh` |
| Change etcd member IPs | change the IP scheme in `locals.tf`, apply, **delete `.pki/`**, re-run `etcd-pki.yml` |
| Change Cilium version/values | edit `ansible/group_vars/all/00-static.yml` or `roles/cilium/templates/values.yaml.j2`, re-run `cilium.yml` |
| Change Kubernetes version | **not automated yet** — requires a node upgrade procedure; do not just bump the pin |
| Add an etcd member (Step 4) | set `etcd_count = 5`, apply, `bootstrap-ssh.sh`, render vars, `etcd-scale-up.yml` (certs, member add, start, apiserver endpoints) |
| Change control-plane count / node sizes | edit `control_plane_count` (`1` or `3`), `worker_count` (`1` or `2`), `etcd_count` (`3` or `5`) or `*_instance_type` in `poc_2.auto.tfvars`; `terraform apply`, then a fresh `site.yml` (recreate rather than in-place resize) |

Certificate lifetimes are set in `00-static.yml`: CA `+3650d`, leaves `+1825d`.
`kubeadm certs check-expiration` does **not** cover these; rotation is manual.

---

## 10. Known gotchas

- **NLB DNS is not stable across recreates.** Never hardcode it; that is why the
  Ansible vars are rendered from `terraform output`.
- **Helm 4 renamed flags**: `--atomic` → `--rollback-on-failure`,
  `--force` → `--force-replace`. `--wait` takes a strategy (`--wait=watcher`).
- **Cilium 1.20.5 defaults to `ipam.mode: cluster-pool` with `10.0.0.0/8`.**
  The values file pins `ipam.mode: "kubernetes"` so kubeadm's pod CIDR is used.
  `kubeProxyReplacement` is a **string** in this chart version.
- **containerd 2.2** uses `pinned_images.sandbox`, which overrides
  `sandbox_image`; the role patches both and asserts the result.
- **kubeadm cannot pin a certificate key when using `--config`.** It rejects
  mixing `--certificate-key` with `--config` on both `init` and
  `init phase upload-certs`, and the phase also skips entirely without
  `--upload-certs`. Rather than depend on the generated key or the two-hour TTL of
  the `kubeadm-certs` Secret, the role fetches the reusable control-plane PKI
  (`ca`, `front-proxy-ca`, `sa`) into `.state/cp-pki/` and places it on joining
  control planes. Joins therefore carry no `certificateKey`, and kubeadm skips
  the download (verified in `controlplaneprepare.go`: empty key means skip).
- **Never bootstrap etcd with `serial: 1`.** The unit is `Type=notify`, so a
  single member of a three-member cluster never signals readiness, and the SSM
  task times out. All members must start together.
- **Never run two playbook invocations at the same time.** Concurrent Helm
  operations fail with `another operation (install/upgrade/rollback) is in
  progress`; the second run also races the first over the same nodes.
- **`etcdctl` is only on the etcd nodes**, by design. The gate runs the etcd
  checks on `etcd[0]` and the cluster checks on `control_plane[0]`.
- **NLB self-hairpin breaks node-local API access on a control plane that is
  also an NLB target.** With client IP preservation, a connection from cp-1 to
  the NLB IP is forwarded back to cp-1 with `src=dst=cp-1's IP`; the kernel
  sends the SYN-ACK over loopback (bypassing the NLB), the client socket
  (connected to the NLB IP) sends RST, and the call fails after 30s with
  `dial tcp <nlb-ip>:6443: i/o timeout`. Workers are not targets, so they reach
  the NLB normally. With 1 control plane the self-hairpin is guaranteed; with
  3 CPs a local call can still hash to itself. Therefore:
  - node-local `kubectl` uses `--server=https://127.0.0.1:6443` and Helm uses
    `--kube-apiserver https://127.0.0.1:6443` (127.0.0.1 is in certSANs);
    `/root/.kube/config` on every control plane is rewritten to
    `https://127.0.0.1:6443` by `control_plane_init`/`control_plane_join` so
    plain root `kubectl` works (works the same for 1 or 3 CPs; `admin.conf`
    stays on the NLB);
  - `wait_for_api` polls the **local** endpoint at the end of
    `control_plane_init` and before Cilium/Argo CD Helm runs;
  - `control-plane.yml` waits for **all** NLB targets to report `healthy` via
    `elbv2 describe-target-health` from the controller before workers join
    (TCP health check interval 10s, healthy threshold 2);
  - `validate.yml`/`validate-step4.yml` check the NLB path by requesting
    `/readyz` through the NLB DNS name from the workers, and assert all
    `control_plane_count` targets are healthy;
  - Cilium's `k8sServiceHost` is the control-plane private IP when
    `control_plane_count = 1` (the NLB DNS name would make cp-1's Cilium agent
    hairpin and keep the DaemonSet at 1/2 until Helm rolls back), and the NLB
    DNS name when there are 3 control planes.
  AWS NLB DNS names still end in `.elb.<region>.amazonaws.com` (`*.elb` is
  shared by ALB and NLB; the type is `load_balancer_type = "network"`).
- **etcd `initial-cluster-state=existing` needs `--initial-cluster`** listing the
  cluster including the joining member's own name. Omitting it fails with
  `cannot fetch cluster info from peer urls`; listing only other members fails
  with `couldn't find local name "<name>" in the initial cluster configuration`.
  The template passes the full `etcd_initial_cluster` for `existing`.
- **Unstarted etcd members have no `name` in `member list -w json`** (only `ID`
  and `peerURLs`). Check membership by peer URL, not name, and use
  `map(attribute='name', default='')` / `selectattr('name', 'defined')`.
- **Node-local kubectl must use `--server=https://127.0.0.1:6443`** and Helm
  `--kube-apiserver https://127.0.0.1:6443` (127.0.0.1 is in the certSANs).
  Going through the NLB from a control plane hits the NLB self-hairpin above;
  it is deterministic when that node is the only target.
- **SSH-over-SSM quirks**: AWS CLI v2 prints its session banner to stdout
  (`ssm-ssh-proxy.py` strips it), and the default `mlkem768x25519-sha256` KEX
  reply is corrupted through the SSM port session — pin
  `KexAlgorithms=curve25519-sha256`.
- **Never let `kube_packages` stop kubelet.** The role enables kubelet but must
  not manage its runtime state: re-running it on joined nodes with
  `state: stopped` takes them NotReady. kubeadm starts kubelet during init/join.
- **`grep -q` inside a `pipefail` pipeline returns 141** (SIGPIPE) when grep
  exits early. Version assertions use `grep -F … >/dev/null` instead.
- **Argo CD polls Git every three minutes**, so a pushed change is not instant and
  the Step 3 gate retries instead of failing on the first look.
- **The Application cannot sync until the chart is in GitHub.** Argo CD reports a
  comparison error and retries; push this project (repo root) first.
- **Argo CD UI access needs two port-forwards**: `kubectl port-forward` on a
  control plane plus an SSM remote-host forward from the laptop. One alone is not
  enough.
- **The repository is public today**, so Argo CD holds no credential. For a
  private repo, follow `docs/argo-private-repo.md` and keep the Application URL
  and the repository Secret URL in the same form (`git@…` vs `https://…`).
- **Inventory hostnames are not Terraform node keys.** The inventory names hosts
  from the `Name` tag (`poc2-cp-1`), while Terraform keys nodes as `cp-1`. Node
  metadata is therefore resolved by instance id through the generated
  `nodes_by_instance` map and the `poc2_node` variable — never by hostname.
- **`amazon.aws` emits a `tags` hostvar deprecation warning.** Group conditions
  use `ec2_tags`; the warning itself comes from the plugin, not from our config.
- **Ubuntu 26.04's `containerd` package does not create `/etc/containerd`**
  until first use. The role creates the directory explicitly before writing
  `config.toml`; without it the patch task fails with
  `Destination directory /etc/containerd does not exist`.
- **No `openssl` on this controller.** Certificate work uses `community.crypto`;
  the `openssl` calls in `control_plane_init` run on the node, where `common`
  installs it.
- **`group_vars` must be adjacent to the playbooks** — that is why playbooks
  live at `ansible/` root, not in a `playbooks/` subdirectory.
- **SSM is slow.** Prefer few, coarse tasks; `forks` is set to 8.
- **vCPU quota**: every node is 2 vCPU. Current tfvars has 5 nodes (3 etcd +
  1 CP + 1 worker) = 10 vCPU; 3 CP = 14 vCPU; Step 4 with 5 etcd + 3 CP +
  1 worker = 18 vCPU. The Standard On-Demand quota (`L-1216C47A`,
  `ap-southeast-2`) is 24; any other instances in the region count against it.
- **Single control plane is non-HA.** `control_plane_count = 1` is a budget-mode
  deviation from the 3-CP design: one NLB target and API downtime during
  control-plane maintenance. The gates derive node and target counts from
  tfvars.
- **Burstable types get standard CPU credits** through the regex
  `^t[234][a-z]?\.` in `compute.tf` (t2/t3/t3a/t4g). Keep that regex in sync
  if you add another T family; non-T types (c7g, m7g, m6i) have no credit
  specification.
- **ARM/Graviton types (t4g/c7g/m7g) are not wired**: the AMI validation only
  allows `amd64` and the helm/etcd roles download `linux-amd64` tarballs.
  `t3a` (AMD x86) is the budget price/perf choice that needs no other changes.

---

- **`terraform destroy` fails on the Ansible transfer bucket (`BucketNotEmpty`)**:
  versioning-suspended deletes leave one delete marker per object (1866 after a
  few runs), and `aws s3 rb --force` does not remove versions or markers. The
  final `terraform destroy` retries the bucket; clear it with
  `s3.list_object_versions` + `s3.delete_objects` (boto3, 1000 per batch), then
  re-run `terraform destroy`.

## 11. Keeping this guide current

This file is part of the deliverable, not an afterthought.

- Update it in the same change that alters a pin, a command, a path, a gate
  check, or the run order.
- When a step's gate passes, update the status line in section 1 and record the
  verified versions.
- When a new gotcha costs time, add it to section 10 immediately.
- `AGENTS.md` points here, so future agent runs are expected to maintain it.

---

## 12. Step 4: etcd quorum 3 -> 5 -> fault -> 3

Step 4 is three phases, each with its own validation. Node scaling is driven by
one number: `etcd_count` in `poc_2.auto.tfvars` (3 or 5). Names, AZs and static
IPs are derived in `locals.tf`, so `etcd_count = 5` adds `etcd-4`
(10.30.0.11, az0) and `etcd-5` (10.30.4.11, az1), and `etcd_count = 3` removes
them.

| Phase | What happens | Playbooks |
|---|---|---|
| 4A scale up | `etcd_count = 5`, apply; issue certs for etcd-4/5, `member add`, start with `initial-cluster-state=existing`, point kube-apiserver at five endpoints | `etcd-scale-up.yml`, `validate-step4.yml -e phase=4a` |
| 4B fault | stop etcd on `etcd-5` (4 of 5 remain, quorum is 3), prove API writes and Argo CD still work | `etcd-fault.yml`, `validate-step4.yml -e phase=4b` |
| 4C scale down | stop `etcd-4`, `member remove` both extras, point kube-apiserver back at three endpoints, `etcd_count = 3` and apply | `etcd-scale-down.yml`, `terraform apply`, `validate-step4.yml -e phase=4c` |

### Commands

```bash
# --- 4A: 3 -> 5 ---
# set etcd_count = 5 in poc_2.auto.tfvars
terraform apply                              # 2 to add (etcd-4, etcd-5)
scripts/render-terraform-vars.sh
scripts/bootstrap-ssh.sh                     # new nodes need the Ansible SSH key
scripts/run-playbook.sh etcd-scale-up.yml
scripts/run-playbook.sh validate-step4.yml -e phase=4a

# --- 4B: fault injection ---
scripts/run-playbook.sh etcd-fault.yml
scripts/run-playbook.sh validate-step4.yml -e phase=4b

# --- 4C: 5 -> 3 ---
scripts/run-playbook.sh etcd-scale-down.yml
# set etcd_count = 3 in poc_2.auto.tfvars
terraform apply                              # 2 to destroy (etcd-4, etcd-5)
scripts/render-terraform-vars.sh
scripts/run-playbook.sh validate-step4.yml -e phase=4c
```

### What changes in the code

- `etcd_count` validation accepts 3 or 5 (and `worker_count` 1 or 2);
  `locals.tf` derives the node map (names, AZs, static IPs) from those counts;
  `tests/step1.tftest.hcl` accepts 7-10 nodes.
- `etcd.service.j2` takes `etcd_initial_cluster_state` (default `new`). Bootstrap
  members always render `--initial-cluster` from the fixed
  `etcd_bootstrap_initial_cluster`, so adding members never rewrites or restarts
  etcd-1/2/3. New members render `--initial-cluster-state=existing` only.
- `etcd.yml` is guarded to bootstrap members; **never use it for etcd-4/5**.
- `etcd-scale-up.yml` runs `etcd-pki` for the five members, `member add`s the
  missing ones on `poc2-etcd-1`, starts them one at a time, waits for health, then
  patches kube-apiserver on each control plane (serial) and the `kubeadm-config`
  ConfigMap.
- `etcd-scale-down.yml` stops etcd-4/5, `member remove`s them, waits for the
  three bootstrap members to be healthy, then patches kube-apiserver back to the
  three bootstrap endpoints.
- `roles/kube_apiserver_etcd_endpoints` rewrites the `--etcd-servers=` line in
  `/etc/kubernetes/manifests/kube-apiserver.yaml`, waits for local `/readyz`, and
  (on the first control plane) updates the ConfigMap with a single `kubectl patch`
  argv (JSON built on the controller; no shell/heredoc on the node).
- **Step 4 is complete (2026-12-30).** Gate evidence (recorded on the 3-CP
  t3.medium build; the gates now derive node/target counts from tfvars):
  - 4A: 5 etcd members, single leader, 5 healthy endpoints, kube-apiserver on
    5 endpoints, API write OK, Argo CD `Synced`/`Healthy`, 3/3 NLB targets.
  - 4B: etcd-5 stopped, 4 of 5 endpoints healthy, leader elected, API write OK,
    Argo CD `Synced`/`Healthy`, 3/3 NLB targets.
  - 4C: back to etcd-1/2/3, 3 healthy endpoints, kube-apiserver on 3 endpoints,
    4/4 nodes Ready, API write OK, Argo CD `Synced`/`Healthy`, 3/3 NLB targets.
  - `etcdctl member remove` takes the member ID in **hex** (`'%x' | format(ID)`).
  - The count-based model (`etcd_count` 3 -> 5 -> 3) was exercised end to end on
    2026-12-30: 4A and 4C gates both pass with no manual node edits.

### Gotchas

- **vCPU quota**: adding the two etcd nodes takes the current 5-node layout
  (10 vCPU) to 14 vCPU, or a 3-CP layout from 14 to 18 vCPU. The Standard
  On-Demand quota (`L-1216C47A`, `ap-southeast-2`) is 24, so the scale-up fits;
  any other instances in the region count against it.
- **Host names in playbooks are inventory names** (`poc2-etcd-1`, `poc2-etcd-5`),
  not Terraform keys (`etcd-1`, `etcd-5`).
- **Do not run `etcd.yml` after scaling up.** It is guarded to the bootstrap
  members, but running it on etcd-4/5 would rewrite their units as `new`.
- kube-apiserver restarts when its manifest changes; the role does that one
  control plane at a time so the NLB keeps serving.
- `validate-step4.yml` needs `-e phase=4a|4b|4c`. Membership and leader are read
  from the three bootstrap endpoints; health is counted across the phase's
  endpoint set (5 for 4a, 5 with 4 healthy for 4b, 3 for 4c).

---

## 13. Next steps

- **Step 2**: done. Gate evidence: 3-member etcd with one leader, 4/4 nodes Ready
  through the NLB, all kube-system pods Running, `cilium status` OK, cross-node
  ping with 0% loss, 3/3 healthy NLB targets.
- **Step 3**: done (2026-12-29). Gate evidence: Argo CD 4/4 deployments
  available and 5/5 pods Running, Application `poc2-demo` `Synced`/`Healthy` with
  0 comparison errors from commit `169002e`, 2/2 demo pods Running on `worker-*`,
  2 Service endpoints, no repo-server auth/TLS errors.
- **Step 4**: done (2026-12-30) — 4A, 4B and 4C gates all passed; topology back
  at 3 etcd / 3 control planes / 1 worker.
- **Step 5**: GPU worker plus the `cloud-native-ai-lab` adaptations.
