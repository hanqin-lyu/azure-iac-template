# azure-iac-template

The Terraform-on-Azure pipeline I use for every lab, taken as-is from [project-Sentinel-SOC](https://github.com/hanqin-lyu/project-Sentinel-SOC), where it runs in practice. A new project copies `starter/`, runs `bootstrap/bootstrap.sh` once, and gets the same pipeline:

- **No secrets.** GitHub Actions signs in to Azure with OIDC workload identity federation; nothing long-lived exists to leak.
- **2 shared identities, used per job.** The CI identity (Reader on the project's resource groups) runs the PR checks; the CD identity (Contributor and a restricted RBAC Administrator, on the project's resource groups only) applies. Each new repo only gets its own federated credentials.
- **The CD identity only exists after approval.** Its IDs are environment secrets of `production-demo`, and its federated credential only matches that environment. Nothing applies until I approve the deployment.
- **4 checks on every PR.** fmt and validate, Checkov (Terraform and secrets, results in Code scanning), gitleaks over the whole working tree, then plan, with the plan in the job summary. "Terraform Plan Preview" is a required check; a `changes` job skips the heavy steps on docs-only PRs so the check still reports.
- **Apply on merge, destroy by hand.** Merging Terraform changes to `main` requests an apply; Actions -> Terraform -> Run workflow -> `destroy` removes the billable resources. Both wait for approval and share one state lock.
- **Governance stays out of the pipeline.** Azure Policy and exemptions live in `governance/`, applied by hand after `az login`, so the CD identity needs no policy rights.
- **State per project.** The shared account in `rg-tfstate`, one container per project (`tfstate-<project>`), Entra ID auth only.

## Layout

```
bootstrap/bootstrap.sh              one-time Azure setup per project (the owner runs it)
bootstrap/teardown.sh               undo bootstrap at the end of a lab, after the pipeline's destroy
starter/                            copy into a new repo
  .github/workflows/terraform.yml   the pipeline
  providers.tf                      azurerm + azapi, OIDC; backend holds only the key
  governance/providers.tf           separate root, applied by hand
  .gitignore  .gitleaks.toml  CLAUDE.md  .claude/settings.json
```

## New project

1. Create the repo and copy `starter/` into it. Fill in `CLAUDE.md`; delete `governance/` if there is no policy work.
2. `az login`, then:
   ```
   bootstrap/bootstrap.sh -r hanqin-lyu/<repo> -p <project> \
     -c <CI app id> -d <CD app id> -g <rg> [-g <rg> ...] -P <providers to register>
   ```
   It adds the federated credentials, the state container, the role assignments and the resource groups, then prints the GitHub secrets, variables and settings to add.
3. Add the Terraform inputs the code needs as `TF_VAR_*` lines in the workflow's `env:` (variables for plain values, secrets for sensitive ones).
4. Open the first PR. After CI has run once, protect `main`: require a PR and the "Terraform Plan Preview" check.

## End of a lab

1. Actions -> Terraform -> Run workflow -> `destroy`, and approve it.
2. `bootstrap/teardown.sh` with the same `-r -p -c -d -g` as bootstrap. Add `--delete-rgs` only for resource groups no other project uses.
3. Archive or delete the GitHub repo.

## Tested

End to end on 11 Dec 2026 in `iac-pipeline-smoke`: PR checks and plan; approved apply; a role assignment to Owner rejected by the RBAC condition (`AuthorizationFailed ... ABAC condition that is not fulfilled`); a docs-only PR skipping the heavy steps; approved destroy.

## Updating

Each project keeps its own copy of the workflow. When the template changes, copy the new `terraform.yml` into a project the next time you work on it, and say so in the commit.
