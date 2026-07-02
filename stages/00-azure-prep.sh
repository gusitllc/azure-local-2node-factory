#!/usr/bin/env bash
# Stage 00 - Azure prep (idempotent + repeatable): register resource providers, create the cluster
# resource group + cloud-witness storage account, create/refresh the Arc onboarding service principal
# and assign its roles. Writes the SP creds to config.env (gitignored - NEVER commit secrets).
#
# Run: source config.env && ./stages/00-azure-prep.sh
# Requires: az logged in as an identity that can create SPs + assign roles (e.g. a Global Admin).
set -euo pipefail
: "${AZ_SUBSCRIPTION:?}" "${RESOURCE_GROUP:?}" "${LOCATION:?}" "${WITNESS_STORAGE_ACCOUNT:?}" "${CLUSTER_NAME:?}"
AZ="${AZ:-az}"
# CRITICAL on Git Bash / MSYS: stops "/subscriptions/..." being rewritten to a Windows path,
# which silently breaks role-assignment scopes (MissingSubscription error).
export MSYS_NO_PATHCONV=1
HERE="$(cd "$(dirname "$0")/.." && pwd)"; CFG="$HERE/config.env"

echo "== register Arc + Azure Local resource providers =="
for rp in Microsoft.AzureStackHCI Microsoft.HybridCompute Microsoft.GuestConfiguration \
          Microsoft.HybridConnectivity Microsoft.Authorization Microsoft.KeyVault Microsoft.Storage \
          Microsoft.ResourceConnector Microsoft.ExtendedLocation Microsoft.Kubernetes Microsoft.KubernetesConfiguration; do
  "$AZ" provider register --namespace "$rp" >/dev/null 2>&1 || true
done

echo "== resource group + cloud-witness storage (idempotent) =="
"$AZ" group create -n "$RESOURCE_GROUP" -l "$LOCATION" -o none
"$AZ" storage account show -n "$WITNESS_STORAGE_ACCOUNT" -g "$RESOURCE_GROUP" -o none 2>/dev/null \
  || "$AZ" storage account create -n "$WITNESS_STORAGE_ACCOUNT" -g "$RESOURCE_GROUP" -l "$LOCATION" \
        --sku Standard_LRS --kind StorageV2 --allow-blob-public-access false -o none

echo "== Arc onboarding service principal (reuse app if present, reset its secret) =="
SPNAME="${ARC_SP_NAME:-arc-${CLUSTER_NAME}-onboard}"
TENANT="$("$AZ" account show --query tenantId -o tsv)"
APPID="$("$AZ" ad sp list --display-name "$SPNAME" --query '[0].appId' -o tsv 2>/dev/null)"
if [ -z "$APPID" ]; then
  OUT="$("$AZ" ad sp create-for-rbac --name "$SPNAME" --role Contributor --scopes "/subscriptions/$AZ_SUBSCRIPTION" --years 1 -o json)"
  APPID="$(printf '%s' "$OUT" | node -pe 'JSON.parse(require("fs").readFileSync(0)).appId')"
  SECRET="$(printf '%s' "$OUT" | node -pe 'JSON.parse(require("fs").readFileSync(0)).password')"
else
  SECRET="$("$AZ" ad app credential reset --id "$APPID" --years 1 --query password -o tsv)"
fi
OBJID="$("$AZ" ad sp show --id "$APPID" --query id -o tsv)"
for role in "Contributor" "Azure Connected Machine Onboarding" "Azure Connected Machine Resource Administrator"; do
  "$AZ" role assignment create --assignee-object-id "$OBJID" --assignee-principal-type ServicePrincipal \
    --role "$role" --scope "/subscriptions/$AZ_SUBSCRIPTION" -o none 2>/dev/null || true
done

# persist creds to config.env (gitignored)
sed -i '/^export ARC_SP_APPID=/d;/^export ARC_SP_SECRET=/d;/^export ARC_TENANT=/d' "$CFG" 2>/dev/null || true
{ echo "export ARC_SP_APPID='$APPID'"; echo "export ARC_SP_SECRET='$SECRET'"; echo "export ARC_TENANT='$TENANT'"; } >> "$CFG"
echo "Arc SP ready: appId=$APPID  (Contributor + Arc onboarding roles; creds -> config.env)"