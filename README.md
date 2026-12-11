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

## Known issues in earlier projects

Both projects are finished and stay as they are. This template fixes these issues; a new project should not copy their workflows.

**[project-IaC-Azconfig](https://github.com/hanqin-lyu/project-IaC-Azconfig)** (Shift-left and cloud guardrails)
- The backend names resource group `rg-tfstate-holder`, which no longer exists; the state account `sttfstateexpense001` is in `rg-tfstate`. A new CI run would fail at `terraform init`.
- Identities, federated credentials and the state account were made by hand in the portal. Here: `bootstrap.sh`.
- `01-platform-policy` sits beside the workload with no pipeline and no note that it is applied by hand. Here: `governance/`, documented as manual.
- Apply runs on every push to `main` with no manual destroy. Here: a `destroy` mode behind the same approval.
- All projects' state shares one `tfstate` container. Here: one container per project, with access granted per container.

**[project-Sentinel-SOC](https://github.com/hanqin-lyu/project-Sentinel-SOC)** (Closed-loop SOC; this template's source)
- **A failed Checkov or gitleaks job does not block the merge.** The required "Terraform Plan Preview" job is skipped when a job it needs fails, and GitHub reports a skipped job as success. Here: the plan job runs with `always()` and fails if any gate failed.
- `docs/phase0-checklist.md` says the CI identity is Reader on the subscription; it is actually Reader on the resource groups. Here: resource groups only.
- `actions/checkout@v4`, `setup-terraform@v3` and `upload-sarif@v3` run on the deprecated Node 20. Here: v7, v4 and v4.
- On docs-only PRs the Checkov job still pulls its image (about 35 s). Here: the whole job is skipped.

## Updating

Each project keeps its own copy of the workflow. When the template changes, copy the new `terraform.yml` into a project the next time you work on it, and say so in the commit.
