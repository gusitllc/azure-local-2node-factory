#!/usr/bin/env bash
# ============================================================================
# assign-deploy-permissions.sh — assign the Azure RBAC + Key Vault permissions an Azure Local deployment
# REQUIRES (per MS doc: deploy/deployment-arc-register-server-permissions, "Assign required permissions
# for deployment"). WITHOUT these, cluster Validate fails late with:
#   "Failed to Execute RP Command ... Failed to download deployment settings file using edge Arm client"
# and/or Key Vault secret reads fail during deploy.
#
# The edge Arm client runs on the NODES and authenticates with each node's system-assigned managed identity,
# and the deployment is driven by the Arc service principal — so we assign to BOTH the SP and the node MIs,
# plus the deploying user. Idempotent (existing assignments are skipped).
#
#   source config.env && ./lib/assign-deploy-permissions.sh
# ============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"; source "$HERE/config.env" 2>/dev/null || true
cd "$HERE"; AZ="${AZ:-/c/Program Files/Microsoft SDKs/Azure/CLI2/wbin/az}"; export MSYS_NO_PATHCONV=1
NODE="${NODE:-node}"; SUB="${AZ_SUBSCRIPTION:?}"; RG="${RESOURCE_GROUP:?}"; KV="${KEYVAULT_NAME:?}"; SP_APP="${ARC_SP_APPID:?}"
PAYLOAD="deploy/${CLUSTER_NAME:?}-deployment-settings.json"
SUBSC="/subscriptions/$SUB"; RGSC="$SUBSC/resourceGroups/$RG"

SP_OID=$("$AZ" ad sp show --id "$SP_APP" --query id -o tsv 2>/dev/null)
ME_OID=$("$AZ" ad signed-in-user show --query id -o tsv 2>/dev/null || echo "")
# node managed-identity principalIds (the edge Arm client uses these)
NODENAMES=$([ -f "$PAYLOAD" ] && "$NODE" -e 'const o=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));console.log((o.properties.arcNodeResourceIds||[]).map(x=>x.split("/").pop()).join(" "))' "$PAYLOAD" || echo "${NODE1_NAME:-} ${NODE2_NAME:-}")
MIS=""
for n in $NODENAMES; do
  mi=$("$AZ" rest --method get --url "https://management.azure.com$RGSC/providers/Microsoft.HybridCompute/machines/$n?api-version=2024-07-10" 2>/dev/null | "$NODE" -e 'try{const i=(JSON.parse(require("fs").readFileSync(0,"utf8")).identity||{});console.log(i.principalId||"")}catch(e){console.log("")}')
  [ -n "$mi" ] && MIS="$MIS $mi"
done
SP_AND_MIS="$SP_OID$MIS"          # service-principal-type principals
echo "principals: SP=$SP_OID  nodeMIs=[$MIS]  user=$ME_OID"

ra(){ # ra <objectId> <principalType> <role> <scope>
  "$AZ" role assignment create --assignee-object-id "$1" --assignee-principal-type "$2" --role "$3" --scope "$4" -o none 2>&1 | grep -iqE "already exists" && echo "  = $3 (exists) $1" || echo "  + $3 -> $1"
}
echo "== subscription-scope: Azure Stack HCI Administrator + Reader =="
for oid in $SP_AND_MIS; do ra "$oid" ServicePrincipal "Azure Stack HCI Administrator" "$SUBSC"; ra "$oid" ServicePrincipal "Reader" "$SUBSC"; done
[ -n "$ME_OID" ] && { ra "$ME_OID" User "Azure Stack HCI Administrator" "$SUBSC"; ra "$ME_OID" User "Reader" "$SUBSC"; }
echo "== RG-scope: Storage Account Contributor + Key Vault Contributor =="
for oid in $SP_AND_MIS; do ra "$oid" ServicePrincipal "Storage Account Contributor" "$RGSC"; ra "$oid" ServicePrincipal "Key Vault Contributor" "$RGSC"; done
[ -n "$ME_OID" ] && { ra "$ME_OID" User "Storage Account Contributor" "$RGSC"; ra "$ME_OID" User "Key Vault Contributor" "$RGSC"; }

echo "== Key Vault data access (mode-aware) =="
RBAC=$("$AZ" keyvault show -n "$KV" --query "properties.enableRbacAuthorization" -o tsv 2>/dev/null)
if [ "$RBAC" = "true" ]; then
  echo "  KV in RBAC mode -> assign Key Vault Secrets User + Data Access Administrator + Secrets Officer @ RG"
  for role in "Key Vault Secrets User" "Key Vault Data Access Administrator" "Key Vault Secrets Officer"; do
    for oid in $SP_AND_MIS; do ra "$oid" ServicePrincipal "$role" "$RGSC"; done
    [ -n "$ME_OID" ] && ra "$ME_OID" User "$role" "$RGSC"
  done
else
  echo "  KV in access-policy mode -> add secret get/list policies"
  for oid in $SP_OID $MIS $ME_OID; do [ -n "$oid" ] && "$AZ" keyvault set-policy --name "$KV" --object-id "$oid" --secret-permissions get list -o none 2>/dev/null && echo "  + KV policy get/list -> $oid"; done
fi
echo "Done. NOTE: RBAC propagation takes ~3-5 min before Validate/Deploy will see the new roles."
