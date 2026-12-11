# Rules for AI agents (<project>)

## Layout
- `01-platform-policy/` — Azure Policy, the security team's layer. Do not edit unless asked.
- `02-workload/` — workload Terraform; the normal place to work.
- `.github/workflows/` — calls the shared pipeline in `hanqin-lyu/azure-iac-template`. Do not change without being asked.

## How changes reach Azure
Every change goes through a PR: checks and plan run on the PR, apply runs after merge and a human approval in the `workload` / `platform` environment. This machine holds no Azure credentials, on purpose.

## How to work
- Before proposing a change, in the layer you touched: `terraform fmt -check`, `terraform validate` (after `terraform init -backend=false`), `checkov -d .`.
- AVM modules are not native resources: read the module's `variables.tf` for input names; don't guess.
- No secrets in code or tfvars: use `random_password` plus Key Vault, or variables the pipeline supplies.
- Keep PRs small; say which Checkov findings were added or removed.
