# Project: <project name>

<One or two sentences: what this lab builds and what it proves.> The owner reads every change as a diff in VS Code and commits it himself.

## Hard rules (do not break, even if asked in passing)

1. **Never commit, push, stage, reset, clean or rebase.** Edit files only. The owner reviews the diff and commits.
2. **Never run `terraform apply`, `destroy`, `import` or `state`.** Apply runs only in GitHub Actions, after the owner approves the `production-demo` environment. The one exception is `governance/`, which the owner applies by hand after `az login`; never run it yourself. Allowed locally: `terraform fmt`, `terraform init -backend=false`, `terraform validate`. Do not run `terraform plan`; the PR's CI job posts the plan, and the owner pastes it.
3. **No Azure changes.** Do not run `az login`, and do not run any `az` command that creates, updates or deletes anything. Read-only `az ... show/list` is fine only if the owner is already logged in.
4. **No secrets.** Do not read or write `terraform.tfvars`, `*.tfstate`, `.env`, keys or `*.parameters.local.json`. Terraform inputs come from GitHub secrets and variables (`TF_VAR_*` in the workflow), never from files. Never put a subscription ID, tenant ID or key in a file.
5. **Never invent results.** Metrics, timestamps and screenshots come from real runs. Until then use `[placeholders]`.

## Keep it simple

- No variables, options or files "for later". If a value is not set by the owner, hard-code it.
- Everything is Terraform. Use an Azure Verified Module (AVM) where one exists, pinned to an exact version, with `enable_telemetry = false`; otherwise use the native `azurerm` resource.
- One root module at the repo root with one state (`providers.tf`, `variables.tf`, `outputs.tf`, plus one file per area). The only separate root is `governance/` (control plane, own state, outside the pipeline).
- Resource groups are made by `bootstrap.sh` and looked up with data sources. The CD identity has Contributor and a restricted RBAC Administrator on those groups only; anything subscription-level goes in `governance/`.

## Layout

- `.github/workflows/terraform.yml`: one pipeline (PR, CI identity: fmt, validate, Checkov, gitleaks, plan; merge to main, CD identity: apply after the owner approves `production-demo`; manual destroy, same gate)
- `governance/`: policy and exemptions; applied by hand by the owner
- `README.md`: the whole design. Record notable design changes in its Design notes.

## Writing

- Repo files are in English, short and plain. The owner writes to you in Chinese; reply in Chinese.
