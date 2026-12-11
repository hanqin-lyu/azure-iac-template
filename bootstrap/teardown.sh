#!/usr/bin/env bash
# Undo bootstrap.sh for one project, after the pipeline's destroy has run.
# The owner runs this after `az login`. Safe to re-run: every step checks first.
#
# Removes what bootstrap added for this repo:
#   - the 2 federated credentials on the shared CI and CD identities
#   - the CI and CD role assignments on each project resource group
#   - the CI and CD access to the state container, then the container itself
#     (the state blob goes with it; versioning keeps nothing once the container is gone)
#   - with --delete-rgs: the resource groups (only for groups no other project uses)
# The shared identities, the state account and your own access to it stay.
#
# Usage:
#   bootstrap/teardown.sh -r hanqin-lyu/<repo> -p <project> -c <CI app id> -d <CD app id> \
#       -g <rg> [-g <rg> ...] [--delete-rgs] [-S rg-tfstate] [-s <state storage account>]
set -euo pipefail

STATE_RG="rg-tfstate"; STATE_SA=""; DELETE_RGS=0
REPO=""; PROJECT=""; CI_APP=""; CD_APP=""; RGS=()
ENV_NAME="production-demo"

usage() { sed -n '2,17p' "$0"; exit 1; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    -r) REPO="$2"; shift 2 ;;
    -p) PROJECT="$2"; shift 2 ;;
    -c) CI_APP="$2"; shift 2 ;;
    -d) CD_APP="$2"; shift 2 ;;
    -g) RGS+=("$2"); shift 2 ;;
    -S) STATE_RG="$2"; shift 2 ;;
    -s) STATE_SA="$2"; shift 2 ;;
    --delete-rgs) DELETE_RGS=1; shift ;;
    *) usage ;;
  esac
done
[[ -n "$REPO" && -n "$PROJECT" && -n "$CI_APP" && -n "$CD_APP" && ${#RGS[@]} -gt 0 ]] || usage
command -v az >/dev/null || { echo "az CLI not found" >&2; exit 1; }
log() { printf '\n== %s\n' "$*"; }

NAME=${REPO##*/}
SUB_ID=$(az account show --query id -o tsv)
CONTAINER="tfstate-$PROJECT"
[[ -n "$STATE_SA" ]] || STATE_SA=$(az storage account list -g "$STATE_RG" --query '[0].name' -o tsv)
log "Subscription $(az account show --query name -o tsv) ($SUB_ID)"
echo "Repo $REPO, container $CONTAINER in $STATE_SA, resource groups: ${RGS[*]}"
[[ $DELETE_RGS == 1 ]] && echo "The resource groups above will be DELETED with everything in them."
echo "Run the pipeline's destroy first: this removes the state, so Terraform loses track of anything still deployed."
read -r -p "Tear down? Type the project name to confirm: " ok; [[ "$ok" == "$PROJECT" ]] || { echo "Not confirmed."; exit 1; }

CI_SP=$(az ad sp show --id "$CI_APP" --query id -o tsv)
CD_SP=$(az ad sp show --id "$CD_APP" --query id -o tsv)

drop_fic() { # appId credName
  if az ad app federated-credential list --id "$1" --query "[?name=='$2'] | [0].name" -o tsv | grep -q .; then
    az ad app federated-credential delete --id "$1" --federated-credential-id "$2"
    echo "  removed federated credential $2"
  else
    echo "  federated credential $2 not found"
  fi
}
drop_role() { # principalObjectId role scope
  local ids
  ids=$(az role assignment list --assignee "$1" --role "$2" --scope "$3" --query '[].id' -o tsv)
  if [[ -n "$ids" ]]; then
    # shellcheck disable=SC2086  # several IDs, one per word
    az role assignment delete --ids $ids
    echo "  removed $2 @ ${3##*/}"
  else
    echo "  $2 @ ${3##*/} not found"
  fi
}

log "Federated credentials"
drop_fic "$CI_APP" "gh-$NAME-pull-request"
drop_fic "$CD_APP" "gh-$NAME-$ENV_NAME"

for rg in "${RGS[@]}"; do
  scope="/subscriptions/$SUB_ID/resourceGroups/$rg"
  log "Resource group $rg"
  if ! az group show -n "$rg" -o none 2>/dev/null; then echo "  not found"; continue; fi
  if [[ $DELETE_RGS == 1 ]]; then
    az group delete -n "$rg" --yes --no-wait
    echo "  deleting (role assignments at this scope go with it)"
  else
    drop_role "$CI_SP" "Reader" "$scope"
    drop_role "$CD_SP" "Contributor" "$scope"
    drop_role "$CD_SP" "Role Based Access Control Administrator" "$scope"
  fi
done

log "State container $CONTAINER"
SA_ID=$(az storage account show -n "$STATE_SA" -g "$STATE_RG" --query id -o tsv)
CONTAINER_SCOPE="$SA_ID/blobServices/default/containers/$CONTAINER"
drop_role "$CI_SP" "Storage Blob Data Contributor" "$CONTAINER_SCOPE"
drop_role "$CD_SP" "Storage Blob Data Contributor" "$CONTAINER_SCOPE"
if az storage container show -n "$CONTAINER" --account-name "$STATE_SA" --auth-mode login -o none 2>/dev/null; then
  az storage container delete -n "$CONTAINER" --account-name "$STATE_SA" --auth-mode login -o none
  echo "  container deleted"
else
  echo "  container not found"
fi

log "Check: credentials left on the shared identities that mention $NAME"
az ad app federated-credential list --id "$CI_APP" --query "[?contains(subject, '/$NAME')].name" -o tsv
az ad app federated-credential list --id "$CD_APP" --query "[?contains(subject, '/$NAME')].name" -o tsv
echo "(nothing above = clean). In GitHub, archive or delete the repo yourself."
