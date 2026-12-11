#!/usr/bin/env bash
# One-time setup for a new Terraform-on-Azure project that uses the azure-iac-template workflows.
# The owner runs this, signed in with `az login` as someone who can create app registrations
# and role assignments. Safe to re-run: every step checks before it creates.
#
# Creates:
#   - the shared state account (only if missing) and one container per project
#   - the lab resource group
#   - 2 or 3 Entra app registrations with GitHub OIDC federated credentials, no secrets:
#       <project>-gh-ci        PR checks and plan   Reader + state blob access
#       <project>-gh-workload  apply/destroy        Contributor on the lab RG + state blob access
#       <project>-gh-platform  policy layer         Resource Policy Contributor on the subscription + state blob access
# Prints the GitHub variables and environments to set at the end; it does not touch GitHub.
#
# Usage:
#   bootstrap/bootstrap.sh -r hanqin-lyu/project-x -p projx -g rg-projx-aue \
#       [-l australiaeast] [-s <state storage account>] [-S rg-tfstate] [--no-platform]
set -euo pipefail

LOCATION="australiaeast"
STATE_RG="rg-tfstate"
STATE_SA=""
PLATFORM=1
REPO="" PROJECT="" LAB_RG=""

usage() { sed -n '2,20p' "$0"; exit 1; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    -r) REPO="$2"; shift 2 ;;
    -p) PROJECT="$2"; shift 2 ;;
    -g) LAB_RG="$2"; shift 2 ;;
    -l) LOCATION="$2"; shift 2 ;;
    -s) STATE_SA="$2"; shift 2 ;;
    -S) STATE_RG="$2"; shift 2 ;;
    --no-platform) PLATFORM=0; shift ;;
    *) usage ;;
  esac
done
[[ -n "$REPO" && -n "$PROJECT" && -n "$LAB_RG" ]] || usage
[[ "$PROJECT" =~ ^[a-z0-9-]{3,40}$ ]] || { echo "project: 3-40 chars, lowercase letters, digits, hyphens" >&2; exit 1; }
command -v az >/dev/null || { echo "az CLI not found" >&2; exit 1; }

log() { printf '\n== %s\n' "$*"; }

SUB_ID=$(az account show --query id -o tsv)
TENANT_ID=$(az account show --query tenantId -o tsv)
log "Subscription $(az account show --query name -o tsv) ($SUB_ID)"
read -r -p "Continue in this subscription? [y/N] " ok; [[ "$ok" == [yY] ]] || exit 1

# ---------------------------------------------------------------- GitHub subject format
# Repos created on/after 2026-07-15 (or opted in) use immutable subjects:
#   repo:OWNER@OWNER_ID/REPO@REPO_ID:...   older repos: repo:OWNER/REPO:...
log "GitHub repo $REPO"
REPO_JSON=$(curl -fsSL "https://api.github.com/repos/$REPO") || { echo "Cannot read $REPO from the GitHub API (does it exist and is it public? If private, set GH_TOKEN and use gh api)." >&2; exit 1; }
read -r OWNER_ID REPO_ID CREATED < <(python3 -c 'import json,sys;d=json.load(sys.stdin);print(d["owner"]["id"],d["id"],d["created_at"][:10])' <<<"$REPO_JSON")
OWNER=${REPO%%/*}; NAME=${REPO##*/}
if [[ "${SUBJECT_FORMAT:-auto}" == "immutable" || ( "${SUBJECT_FORMAT:-auto}" == "auto" && "$CREATED" > "2026-07-14" ) ]]; then
  SUBJ_PREFIX="repo:${OWNER}@${OWNER_ID}/${NAME}@${REPO_ID}"
else
  SUBJ_PREFIX="repo:${OWNER}/${NAME}"
fi
echo "created $CREATED -> subject prefix $SUBJ_PREFIX (override with SUBJECT_FORMAT=immutable|name)"

# ---------------------------------------------------------------- state
log "State: $STATE_RG"
az group create -n "$STATE_RG" -l "$LOCATION" -o none
if [[ -z "$STATE_SA" ]]; then
  STATE_SA=$(az storage account list -g "$STATE_RG" --query '[0].name' -o tsv)
fi
if [[ -z "$STATE_SA" ]]; then
  STATE_SA="sttfstate$(tr -dc 'a-z0-9' </dev/urandom | head -c 8)"
  echo "creating state account $STATE_SA"
  az storage account create -n "$STATE_SA" -g "$STATE_RG" -l "$LOCATION" \
    --sku Standard_LRS --kind StorageV2 --min-tls-version TLS1_2 \
    --allow-blob-public-access false --allow-shared-key-access false -o none
  az storage account blob-service-properties update -n "$STATE_SA" -g "$STATE_RG" \
    --enable-versioning true --enable-delete-retention true --delete-retention-days 14 -o none
fi
SA_ID=$(az storage account show -n "$STATE_SA" -g "$STATE_RG" --query id -o tsv)
CONTAINER="tfstate-$PROJECT"
ME=$(az ad signed-in-user show --query id -o tsv)
# Data-plane access for the person running this, so the container can be created with Entra auth.
az role assignment create --assignee-object-id "$ME" --assignee-principal-type User \
  --role "Storage Blob Data Contributor" --scope "$SA_ID" -o none 2>/dev/null || true
for i in 1 2 3 4 5 6; do
  az storage container create -n "$CONTAINER" --account-name "$STATE_SA" --auth-mode login -o none 2>/dev/null && break
  echo "waiting for the data-plane role to take effect ($i/6)…"; sleep 20
done
az storage container show -n "$CONTAINER" --account-name "$STATE_SA" --auth-mode login -o none
CONTAINER_SCOPE="$SA_ID/blobServices/default/containers/$CONTAINER"
echo "container $CONTAINER ready"

# ---------------------------------------------------------------- lab resource group
log "Lab resource group: $LAB_RG"
az group create -n "$LAB_RG" -l "$LOCATION" --tags ManagedBy=terraform -o none
RG_SCOPE="/subscriptions/$SUB_ID/resourceGroups/$LAB_RG"

# ---------------------------------------------------------------- identities
ensure_app() { # name -> prints appId; also ensures a service principal
  local name="$1" app
  app=$(az ad app list --display-name "$name" --query '[0].appId' -o tsv)
  [[ -n "$app" ]] || app=$(az ad app create --display-name "$name" --query appId -o tsv)
  az ad sp show --id "$app" -o none 2>/dev/null || az ad sp create --id "$app" -o none
  echo "$app"
}
ensure_fic() { # appId credName subjectSuffix
  local app="$1" cname="$2" subject="$SUBJ_PREFIX:$3"
  if az ad app federated-credential list --id "$app" --query "[?name=='$cname'] | [0].name" -o tsv | grep -q .; then
    echo "  federated credential $cname exists"
  else
    az ad app federated-credential create --id "$app" -o none --parameters "{\"name\":\"$cname\",\"issuer\":\"https://token.actions.githubusercontent.com\",\"subject\":\"$subject\",\"audiences\":[\"api://AzureADTokenExchange\"]}"
    echo "  federated credential $cname -> $subject"
  fi
}
grant() { # appId role scope
  local sp; sp=$(az ad sp show --id "$1" --query id -o tsv)
  for i in 1 2 3 4 5; do
    az role assignment create --assignee-object-id "$sp" --assignee-principal-type ServicePrincipal \
      --role "$2" --scope "$3" -o none 2>/dev/null && { echo "  $2 @ ${3##*/providers/}"; return; }
    sleep 15
  done
  echo "  FAILED: $2 @ $3" >&2; return 1
}

log "Identity: $PROJECT-gh-ci (PR checks, read only)"
CI_ID=$(ensure_app "$PROJECT-gh-ci")
ensure_fic "$CI_ID" "github-pull-request" "pull_request"
if [[ $PLATFORM == 1 ]]; then grant "$CI_ID" "Reader" "/subscriptions/$SUB_ID"; else grant "$CI_ID" "Reader" "$RG_SCOPE"; fi
grant "$CI_ID" "Storage Blob Data Contributor" "$CONTAINER_SCOPE"   # plan takes the state lease

log "Identity: $PROJECT-gh-workload (apply and destroy, lab RG only)"
WL_ID=$(ensure_app "$PROJECT-gh-workload")
ensure_fic "$WL_ID" "github-env-workload" "environment:workload"
grant "$WL_ID" "Contributor" "$RG_SCOPE"
grant "$WL_ID" "Storage Blob Data Contributor" "$CONTAINER_SCOPE"

if [[ $PLATFORM == 1 ]]; then
  log "Identity: $PROJECT-gh-platform (Azure Policy, subscription)"
  PF_ID=$(ensure_app "$PROJECT-gh-platform")
  ensure_fic "$PF_ID" "github-env-platform" "environment:platform"
  grant "$PF_ID" "Resource Policy Contributor" "/subscriptions/$SUB_ID"
  grant "$PF_ID" "Storage Blob Data Contributor" "$CONTAINER_SCOPE"
fi

# ---------------------------------------------------------------- what to set in GitHub
log "Done. Set these in GitHub ($REPO). None of them is a secret."
cat <<OUT
gh variable set AZURE_TENANT_ID       -R $REPO -b $TENANT_ID
gh variable set AZURE_SUBSCRIPTION_ID -R $REPO -b $SUB_ID
gh variable set AZURE_CI_CLIENT_ID    -R $REPO -b $CI_ID
gh variable set AZURE_WORKLOAD_CLIENT_ID -R $REPO -b $WL_ID
gh variable set TFSTATE_RG            -R $REPO -b $STATE_RG
gh variable set TFSTATE_ACCOUNT       -R $REPO -b $STATE_SA
gh variable set TFSTATE_CONTAINER     -R $REPO -b $CONTAINER
gh variable set PROJECT_NAME          -R $REPO -b $PROJECT      # typed to confirm a destroy
OUT
[[ $PLATFORM == 1 ]] && echo "gh variable set AZURE_PLATFORM_CLIENT_ID -R $REPO -b $PF_ID"
cat <<OUT

Environments (Settings -> Environments): create "workload"$( [[ $PLATFORM == 1 ]] && echo ' and "platform"' ),
each with yourself as a Required reviewer and deployment branches limited to main.
OUT
