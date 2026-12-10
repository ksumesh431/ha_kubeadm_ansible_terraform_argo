# Argo CD with a private Git repository

The current setup pulls from the **public** repository
`https://github.com/ksumesh431/ha_kubeadm_ansible_terraform_argo`, so no
credential exists anywhere. This document is the procedure for switching to a
private repository later. It is not part of the current Step 3 deliverable.

Everything below stays declarative: the credential is stored in AWS Systems
Manager Parameter Store as a `SecureString`, fetched at run time by Ansible, and
written into an Argo CD repository Secret. Nothing is committed, and nothing is
hardcoded in Terraform or Ansible.

---

## 1. Generate a deploy key on the controller

An ed25519 key, no passphrase (the key is protected by SSM, not by a passphrase
that would have to be stored somewhere else):

```bash
cd ~/scripts_wsl/k8s_gpu_workloads_project/poc_2_self_managed
ssh-keygen -t ed25519 -N "" -C "argocd@poc2" -f .state/argocd-deploy-key
```

`.state/` is gitignored. The private key stays in `.state/argocd-deploy-key`,
the public key in `.state/argocd-deploy-key.pub`.

## 2. Store the private key in SSM

```bash
aws ssm put-parameter \
  --region ap-southeast-2 \
  --name /poc2/argocd/deploy-key \
  --type SecureString \
  --value "$(cat .state/argocd-deploy-key)" \
  --overwrite
```

`SecureString` is encrypted with the account's default KMS key for SSM. Supply
`--key-id` if the organization requires a customer-managed key.

## 3. Add the public key to GitHub

Repository → **Settings → Deploy keys → Add deploy key**:

- paste `.state/argocd-deploy-key.pub`
- leave **Allow write access** unchecked (Argo CD only reads)

One key per repository is enough. A key already attached elsewhere cannot be
reused, so use a per-cluster comment (`argocd@poc2`).

## 4. Configure Ansible

Add to `ansible/group_vars/all/00-static.yml`:

```yaml
argocd_repo_url: "git@github.com:<owner>/<repo>.git"
argocd_repo_is_private: true
argocd_deploy_key_parameter: "/poc2/argocd/deploy-key"
```

`argocd_repo_url` must match the Secret `url` exactly — the AppProject
`sourceRepos` entry is compared literally, and an `https://` Application against
an `ssh://` Secret will fail with `repository not permitted`.

Then add a task to `ansible/roles/argocd/tasks/main.yml`, after the Helm install
and before the project/application apply, guarded by
`when: argocd_repo_is_private | default(false)`:

```yaml
- name: Read the deploy key from Parameter Store
  amazon.aws.ssm_parameter:
    name: "{{ argocd_deploy_key_parameter }}"
    region: "{{ aws_region }}"
    decrypt: true
  register: argocd_deploy_key
  no_log: true
  when: argocd_repo_is_private | default(false)

- name: Create the Argo CD repository secret
  ansible.builtin.copy:
    dest: /etc/poc2/argocd-repo-secret.yaml
    mode: "0600"
    content: |
      apiVersion: v1
      kind: Secret
      metadata:
        name: poc2-repo
        namespace: {{ argocd_namespace }}
        labels:
          argocd.argoproj.io/secret-type: repository
      stringData:
        type: git
        url: {{ argocd_repo_url }}
        sshPrivateKey: |
      {{ argocd_deploy_key.value | indent(6) }}
  no_log: true
  when: argocd_repo_is_private | default(false)

- name: Apply the repository secret
  ansible.builtin.command:
    cmd: >-
      kubectl --kubeconfig /etc/kubernetes/admin.conf apply
      -f /etc/poc2/argocd-repo-secret.yaml
  no_log: true
  when: argocd_repo_is_private | default(false)
```

The `indent(6)` is load-bearing: `stringData` is a literal block scalar, so the
key must be indented as a block or the YAML is invalid.

## 5. Host key verification

Argo CD's `repo-server` image ships `known_hosts` entries for `github.com`,
`gitlab.com` and `bitbucket.org`, so no extra configuration is normally needed.
If the pod reports `Host key verification failed`, supply the key explicitly in
the Secret:

```yaml
stringData:
  sshKnownHosts: |
    github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl
```

Obtain the current value with `ssh-keyscan -t ed25519 github.com`. Do not disable
verification with `insecure: true` — that removes the protection entirely.

## 6. Verify

```bash
scripts/run-playbook.sh argocd.yml
scripts/run-playbook.sh validate-step3.yml
```

The gate already fails if `repo-server` logs contain an authentication or TLS
error, so a bad key surfaces as a gate failure rather than a silent
`ComparisonError`.

Manual check:

```bash
kubectl -n argocd logs deploy/argocd-repo-server --tail=100
kubectl -n argocd get application poc2-demo -o jsonpath='{.status.sync.status}'
```

## 7. HTTPS token alternative

If SSH is not acceptable, use a fine-grained PAT with read-only `Contents` on the
single repository and an HTTPS URL:

```yaml
stringData:
  type: git
  url: https://github.com/<owner>/<repo>.git
  username: <github-username>
  password: <token>
```

Store the token in Parameter Store the same way. A deploy key is preferred: it
grants read access to exactly one repository and is easy to revoke.

## 8. Rotation

1. Generate a new keypair, add the new public key to GitHub.
2. Update the SSM parameter (`--overwrite`).
3. Re-run `scripts/run-playbook.sh argocd.yml`.
4. Remove the old deploy key from GitHub.

No cluster rebuild and no Application change are required; Argo CD picks up the
new Secret on the next sync.

## 9. What must never happen

- The private key must never be committed, echoed in a task without `no_log`, or
  placed in Terraform (state would then contain it).
- The Application and the repository Secret must use the same URL form
  (`git@…` vs `https://…`).
- Do not enable `insecure: true` to "make it work"; fix host keys instead.
