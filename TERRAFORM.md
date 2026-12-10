## Commands
- Validate: terraform fmt -check -recursive && terraform validate
- Lint: tflint --recursive
- Test: terraform test
- Plan: terraform plan -out=plan.tfplan

# Terraform Best Practices & Agent Guardrails

Follow these rules strictly when generating, modifying, or reviewing Terraform configurations.

## 1. State Management & Backend
- **Must use S3 native state locking (`use_lockfile = true`)**: Never provision or reference DynamoDB tables (`dynamodb_table`) for state locking, as DynamoDB locking is deprecated in Terraform 1.11+.
- **Enforce encryption and versioning**: Always set `encrypt = true` (preferably with `kms_key_id`) in the S3 backend block and require bucket versioning.
- **Isolate environments via separate state files**: Use separate directories/root modules per environment (`dev/`, `staging/`, `prod/`) with unique backend `key` paths. Avoid using Terraform workspaces to isolate long-lived environments.
- **Never use `terraform_remote_state` across domains**: Use native provider `data` sources or SSM Parameter Store/Secrets Manager to share outputs between independent stacks.

## 2. Versions & Dependencies
- **Pin Terraform and providers**: Always define `required_version` (minimum `>= 1.11` when using S3 native locking) and explicit version constraints (e.g., `~> 5.0`) in `required_providers`.
- **Track the dependency lock file**: Never ignore `.terraform.lock.hcl`; keep it committed and updated via `terraform providers lock`.
- **Pin external modules**: Reference modules by exact semantic version (`version = "x.y.z"`) or immutable Git commit SHA—never `main`, `master`, or floating branches.

## 3. Code Structure & Modern HCL
- **Use declarative refactoring blocks**: Use native `moved`, `import`, and `removed` blocks instead of instructing users to run manual `terraform state mv/rm` or `terraform import` CLI commands.
- **Keep modules shallow and focused**: Limit module nesting to 1–2 levels max. Modules must represent cohesive architectural units, not thin 1:1 wrappers around single resources.
- **Standard file layout**: Organize every root and child module consistently using `main.tf`, `variables.tf`, `outputs.tf`, `versions.tf`, and `locals.tf`.
- **Prefer `for_each` over `count`**: Always use `for_each` with maps or sets for multiple resource instances to avoid index-shifting destruction. Reserve `count` strictly for boolean toggles (`count = var.enabled ? 1 : 0`).

## 4. Variables, Outputs & Secrets
- **Never hardcode secrets or allow plaintext secrets in state**: Use ephemeral resources (`ephemeral` blocks, Terraform 1.10+) or write-only arguments (`*_wo` attributes) so secrets are neither stored in `.tfstate` nor persisted in plan files.
- **Mark sensitive data explicitly**: Set `sensitive = true` on all variables and outputs handling credentials, tokens, or keys.
- **Strict typing and validation**: Every `variable` must declare an explicit `type`, `description`, and `validation` block where inputs have constraints (e.g., CIDR formats, environment names, naming rules).

## 5. Security, Safety & CI/CD
- **Protect stateful resources**: Add `lifecycle { prevent_destroy = true }` to databases, KMS keys, S3 state/data buckets, and core networking resources.
- **Least-privilege IAM**: Never use wildcard (`*`) actions or resources in IAM policies unless strictly required by AWS service limitations.
- **No static credentials**: Never include `access_key` or `secret_key` in provider/backend blocks. Assume OIDC roles in CI/CD or standard environment profiles locally.
- **Tag everything**: Apply consistent `default_tags` at the `provider` block level rather than repeating tags on individual resources.
- **Pre-flight checks**: Always ensure code passes `terraform fmt -check`, `terraform validate`, and security/linting scans (e.g., `tflint`, `checkov`, or `trivy`) before completion.

