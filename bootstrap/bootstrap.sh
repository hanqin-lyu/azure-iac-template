#!/usr/bin/env bash
# One-time Azure setup for a new project that uses starter/.github/workflows/terraform.yml.
# Automates the "by hand" part of project-Sentinel-SOC's phase 0 checklist.
# The owner runs this after `az login`. Safe to re-run: every step checks first.
#
# Reuses the shared CI and CD identities (app registrations from project-IaC-Azconfig);
# a repo only gets its own federated credentials, state container and role assignments.
#
#   CI identity  Reader on the subscription; Storage Blob Data Contributor on the
#                project's state container (plan takes the state lease).
#                Federated credential: <subject>:pull_request
#   CD identity  On each project resource group only: Contributor, and Role Based
#                Access Control Administrator that cannot assign Owner, UAA or RBAC
#                Admin. Storage Blob Data Contributor on the state container.
#                Federated credential: <subject>:environment:production-demo
#
# It changes nothing in GitHub; it prints the secrets, variables and settings to add.
#
# Usage:
#   bootstrap/bootstrap.sh -r hanqin-lyu/<repo> -p <project> -c <CI app id> -d <CD app id> \
#       -g <rg> [-g <rg> ...] [-P Microsoft.Network,Microsoft.Compute] \
#       [-l australiaeast] [-S rg-tfstate] [-s <state storage account>]
set -euo pipefail

LOCATION="australiaeast"; STATE_RG="rg-tfstate"; STATE_SA=""; PROVIDERS=""
REPO=""; PROJECT=""; CI_APP=""; CD_APP=""; RGS=()
ENV_NAME="production-demo"

usage() { sed -n '2,24p' "$0"; exit 1; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    -r) REPO="$2"; shift 2 ;;
    -p) PROJECT="$2"; shift 2 ;;
    -c) CI_APP="$2"; shift 2 ;;
    -d) CD_APP="$2"; shift 2 ;;
    -g) RGS+=("$2"); shift 2 ;;
    -P) PROVIDERS="$2"; shift 2 ;;
    -l) LOCATION="$2"; shift 2 ;;
    -S) STATE_RG="$2"; shift 2 ;;
    -s) STATE_SA="$2"; shift 2 ;;
    *) usage ;;
  esac
done
[[ -n "$REPO" && -n "$PROJECT" && -n "$CI_APP" && -n "$CD_APP" && ${#RGS[@]} -gt 0 ]] || usage
[[ "$PROJECT" =~ ^[a-z0-9-]{3,50}$ ]] || { echo "project: 3-50 chars, lowercase letters, digits, hyphens" >&2; exit 1; }
command -v az >/dev/null || { echo "az CLI not found" >&2; exit 1; }
log() { printf '\n== %s\n' "$*"; }

SUB_ID=$(az account show --query id -o tsv)
TENANT_ID=$(az account show --query tenantId -o tsv)
log "Subscription $(az account show --query name -o tsv) ($SUB_ID)"
read -r -p "Continue in this subscription? [y/N] " ok; [[ "$ok" == [yY] ]] || exit 1

# ---------------------------------------------------------------- GitHub subject
# Repos created on/after 2026-07-15 (or opted in) send immutable subjects:
#   repo:OWNER@OWNER_ID/REPO@REPO_ID:...   older repos: repo:OWNER/REPO:...
# The portal's GitHub template only builds the old form, which is why it failed
# with AADSTS700213 for project-Sentinel-SOC.
log "GitHub repo $REPO"
REPO_JSON=$(curl -fsSL "https://api.github.com/repos/$REPO") || {
  echo "Cannot read $REPO from the GitHub API. For a private repo: gh api repos/$REPO, then set SUBJECT_FORMAT." >&2; exit 1; }
read -r OWNER_ID REPO_ID CREATED < <(python3 -c 'import json,sys;d=json.load(sys.stdin);print(d["owner"]["id"],d["id"],d["created_at"][:10])' <<<"$REPO_JSON")
OWNER=${REPO%%/*}; NAME=${REPO##*/}
FORMAT=${SUBJECT_FORMAT:-auto}
if [[ "$FORMAT" == "immutable" || ( "$FORMAT" == "auto" && "$CREATED" > "2026-07-14" ) ]]; then
  SUBJ="repo:${OWNER}@${OWNER_ID}/${NAME}@${REPO_ID}"
else
  SUBJ="repo:${OWNER}/${NAME}"
fi
echo "repo created $CREATED -> subject prefix $SUBJ (override: SUBJECT_FORMAT=immutable|name)"

# ---------------------------------------------------------------- identities exist?
CI_SP=$(az ad sp show --id "$CI_APP" --query id -o tsv)
CD_SP=$(az ad sp show --id "$CD_APP" --query id -o tsv)
echo "CI: $(az ad app show --id "$CI_APP" --query displayName -o tsv)   CD: $(az ad app show --id "$CD_APP" --query displayName -o tsv)"

ensure_fic() { # appId credName subject
  if az ad app federated-credential list --id "$1" --query "[?name=='$2'] | [0].name" -o tsv | grep -q .; then
    echo "  federated credential $2 exists"
  else
    az ad app federated-credential create --id "$1" -o none --parameters \
      "{\"name\":\"$2\",\"issuer\":\"https://token.actions.githubusercontent.com\",\"subject\":\"$3\",\"audiences\":[\"api://AzureADTokenExchange\"]}"
    echo "  federated credential $2 -> $3"
  fi
}
grant() { # principalObjectId role scope [condition]
  local args=(--assignee-object-id "$1" --assignee-principal-type ServicePrincipal --role "$2" --scope "$3" -o none)
  [[ -n "${4:-}" ]] && args+=(--condition "$4" --condition-version 2.0)
  if az role assignment list --assignee "$1" --role "$2" --scope "$3" --query '[0].id' -o tsv | grep -q .; then
    echo "  $2 @ ${3##*/} exists"; return
  fi
  for i in 1 2 3 4 5; do
    az role assignment create "${args[@]}" 2>/dev/null && { echo "  $2 @ ${3##*/}"; return; }
    echo "  retrying ($i/5)…"; sleep 15
  done
  echo "  FAILED: $2 @ $3" >&2; return 1
}

log "Federated credentials"
ensure_fic "$CI_APP" "gh-$NAME-pull-request" "$SUBJ:pull_request"
ensure_fic "$CD_APP" "gh-$NAME-$ENV_NAME" "$SUBJ:environment:$ENV_NAME"

# ---------------------------------------------------------------- state container
log "State: $STATE_RG"
[[ -n "$STATE_SA" ]] || STATE_SA=$(az storage account list -g "$STATE_RG" --query '[0].name' -o tsv)
[[ -n "$STATE_SA" ]] || { echo "No storage account in $STATE_RG; pass -s" >&2; exit 1; }
SA_ID=$(az storage account show -n "$STATE_SA" -g "$STATE_RG" --query id -o tsv)
CONTAINER="tfstate-$PROJECT"
ME=$(az ad signed-in-user show --query id -o tsv)
az role assignment create --assignee-object-id "$ME" --assignee-principal-type User \
  --role "Storage Blob Data Contributor" --scope "$SA_ID" -o none 2>/dev/null || true
for i in 1 2 3 4 5 6; do
  az storage container create -n "$CONTAINER" --account-name "$STATE_SA" --auth-mode login -o none 2>/dev/null && break
  echo "  waiting for data-plane access ($i/6)…"; sleep 20
done
az storage container show -n "$CONTAINER" --account-name "$STATE_SA" --auth-mode login -o none
echo "  container $CONTAINER in $STATE_SA"
CONTAINER_SCOPE="$SA_ID/blobServices/default/containers/$CONTAINER"
grant "$CI_SP" "Storage Blob Data Contributor" "$CONTAINER_SCOPE"
grant "$CD_SP" "Storage Blob Data Contributor" "$CONTAINER_SCOPE"

# ---------------------------------------------------------------- roles
log "CI: Reader on the subscription"
grant "$CI_SP" "Reader" "/subscriptions/$SUB_ID"

# RBAC Admin, but never Owner (8e3af657…), User Access Administrator (18d7d88d…)
# or RBAC Administrator (f58310d9…). Condition from Microsoft Learn,
# "Allow most roles, but don't allow others to assign roles".
NOPRIV='{8e3af657-a8ff-443c-a75c-2fe8c4bcb635, f58310d9-a9f6-439a-9e8d-f62e7b41a168, 18d7d88d-d35e-4fb5-a5c3-7773c20a72d9}'
COND="((!(ActionMatches{'Microsoft.Authorization/roleAssignments/write'})) OR (@Request[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAllValues:GuidNotEquals $NOPRIV)) AND ((!(ActionMatches{'Microsoft.Authorization/roleAssignments/delete'})) OR (@Resource[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAllValues:GuidNotEquals $NOPRIV))"
for rg in "${RGS[@]}"; do
  log "Resource group $rg (Terraform looks it up as a data source)"
  az group show -n "$rg" -o none 2>/dev/null || az group create -n "$rg" -l "$LOCATION" -o none
  scope="/subscriptions/$SUB_ID/resourceGroups/$rg"
  grant "$CD_SP" "Contributor" "$scope"
  grant "$CD_SP" "Role Based Access Control Administrator" "$scope" "$COND"
done

# ---------------------------------------------------------------- resource providers
if [[ -n "$PROVIDERS" ]]; then
  log "Resource providers (the pipeline has no subscription rights to register them)"
  IFS=',' read -ra PS <<<"$PROVIDERS"
  for p in "${PS[@]}"; do az provider register -n "$p" -o none; echo "  $p"; done
fi

# ---------------------------------------------------------------- GitHub
log "Done in Azure. Now in GitHub ($REPO):"
cat <<OUT
1. Settings -> Environments -> New "$ENV_NAME": yourself as Required reviewer,
   "Prevent self-review" off, Deployment branches limited to main. Then:
     gh secret set AZURE_CD_CLIENT_ID --env $ENV_NAME -R $REPO -b $CD_APP
     gh secret set AZURE_CD_TENANT_ID --env $ENV_NAME -R $REPO -b $TENANT_ID
   (no repository secrets with these names)
2. Repository secrets (used by the PR jobs, outside the environment):
     gh secret set AZURE_SUBSCRIPTION_ID -R $REPO -b $SUB_ID
     gh secret set AZURE_CI_CLIENT_ID    -R $REPO -b $CI_APP
     gh secret set AZURE_CI_TENANT_ID    -R $REPO -b $TENANT_ID
3. Variables:
     gh variable set TFSTATE_RESOURCE_GROUP  -R $REPO -b $STATE_RG
     gh variable set TFSTATE_STORAGE_ACCOUNT -R $REPO -b $STATE_SA
     gh variable set TFSTATE_CONTAINER       -R $REPO -b $CONTAINER
4. After the first PR has run CI once: branch protection on main, require a PR
   (no required approvals) and the status check "Terraform Plan Preview".
OUT
