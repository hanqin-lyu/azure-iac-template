# azure-iac-template

The identity and CI/CD pattern from [Shift-left and cloud guardrails on Azure](https://hanqinlyu.com/Projects/Shift-Left-Cloud-Guardrails.html), made reusable: every Terraform project on Azure gets the same secret-free pipeline instead of a copy-pasted one.

- **No secrets anywhere.** GitHub Actions signs in to Azure with OIDC workload identity federation. The repo holds only IDs, as plain variables.
- **One identity per job, least privilege.** CI can read and plan; it cannot change anything. The workload identity is Contributor on one resource group. The policy identity can only manage Azure Policy.
- **3 gates before a plan.** `terraform fmt` / `validate`, Checkov (Terraform and secrets, results in Code scanning) and gitleaks over the whole working tree run in parallel; plan runs only if all 3 pass.
- **Apply needs a human.** You review the plan on the PR. Merging to `main` starts apply, which waits in a GitHub environment for your approval, then plans the merged code again and applies that plan. Destroy is manual and asks you to type the project name.
- **State is isolated per project.** One shared state account in `rg-tfstate`, one container per project, Entra-only access (shared keys off), versioning and soft delete on.

## Layout

```
bootstrap/bootstrap.sh            one-time setup per project (you run it)
.github/workflows/tf-ci.yml       reusable: PR gates + plan for one layer
.github/workflows/tf-apply.yml    reusable: apply or destroy one layer behind an environment
starter/                          copy into a new project repo
  .github/workflows/infra-workload.yml   calls tf-ci / tf-apply for 02-workload
  .github/workflows/infra-platform.yml   same for 01-platform-policy
  01-platform-policy/providers.tf        empty azurerm backend, filled at init
  02-workload/providers.tf
  .gitignore  .gitleaks.toml  CLAUDE.md  .claude/settings.json
```

## New project

1. Create the GitHub repo (public, or private with access to this template allowed) and copy `starter/` into it. Replace `<project>` in `CLAUDE.md`. Drop `01-platform-policy/` and `infra-platform.yml` if the project has no policy layer.
2. `az login`, then run:
   ```
   bootstrap/bootstrap.sh -r hanqin-lyu/<repo> -p <project> -g <lab resource group>
   ```
   Add `--no-platform` when there is no policy layer. It prints the `gh variable set …` commands to run and the environments to create.
3. In the repo: run the printed commands; create the `workload` (and `platform`) environments with yourself as required reviewer, deployment branch `main` only.
4. Open a PR that adds the first resource. The 3 gates and plan should go green; merge, approve, check the apply.

## Versioning

Projects call `@v1`. Compatible changes move the `v1` tag; breaking changes (new required inputs, renamed variables) become `v2`, and each project moves when it is next touched.

## What this template does not do

- Remote state migration for existing projects: run `terraform init -migrate-state` with the new backend settings when you next work on them.
- Role assignments inside the workload (for example Key Vault RBAC). Contributor cannot create them; grant `Role Based Access Control Administrator` on the lab resource group, with a condition limiting the roles, only to projects that need it.
- Secrets for the workload. Generate them in Terraform (`random_password`) and store them in Key Vault.
