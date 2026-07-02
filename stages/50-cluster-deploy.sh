#!/usr/bin/env bash
# Stage 50 — deploy the 2-node SWITCHLESS Azure Local cluster (Azure Stack HCI 23H2)
# from the cloud deploymentSettings ARM resource, driven via the raw ARM REST API (az rest).
#
# WHY az rest (not `az stack-hci cluster deployment-setting`):
#   The installed stack-hci CLI extension (1.1.0, the latest offered here) does NOT expose a
#   `deployment-setting` command group. The deploymentSettings/default resource that the Portal
#   deployment wizard creates is driven directly via the ARM REST PUT below — version-independent
#   and the canonical mechanism. Confirmed end-to-end on 2026-06-30 (Validate + Deploy of 2x-t4-fl).
#
# Prereqs (see deploy/README.md): RG + Key Vault (3 secrets) + cloud-witness storage account,
#   AD OU + deployment user, both nodes Arc-connected (stage 40), data disks SYMMETRIC across nodes,
#   and a rendered deploymentSettings template (lib/build-deployment-settings.js).
#
# Run: source config.env && ./stages/50-cluster-deploy.sh [--validate-only]
set -euo pipefail
: "${CLUSTER_NAME:?}" "${RESOURCE_GROUP:?}" "${AZ_SUBSCRIPTION:?}"
HERE="$(cd "$(dirname "$0")/.." && pwd)"
HEREW=$(echo "$HERE" | sed -E 's#^/([a-zA-Z])/#\1:/#')   # windows path for node/az file args
AZ="${AZ:-az}"; NODE="${NODE:-node}"
ONLY="${1:-}"
API="${ARM_API_VERSION:-2026-04-30}"
TMPL="${DEPLOY_SETTINGS_TEMPLATE:-$HERE/deploy/${CLUSTER_NAME}-deployment-settings.json}"
TMPLW=$(echo "$TMPL" | sed -E 's#^/([a-zA-Z])/#\1:/#')
BODYW="$HEREW/.ds_body.json"
URL="https://management.azure.com/subscriptions/$AZ_SUBSCRIPTION/resourceGroups/$RESOURCE_GROUP/providers/Microsoft.AzureStackHCI/clusters/$CLUSTER_NAME/deploymentSettings/default?api-version=$API"
export MSYS_NO_PATHCONV=1

echo "== Stage 50: 2-node switchless Azure Local deploy (REST) =="
echo "   cluster=$CLUSTER_NAME rg=$RESOURCE_GROUP api=$API"
[ -f "$TMPL" ] || { echo "MISSING $TMPL"; echo "render it: node lib/build-deployment-settings.js --template <sibling-deploymentSettings.json> --mode Deploy > $TMPL"; exit 2; }

# FOOTGUN: az can resolve a STALE per-extension default subscription. Pin it for every call.
"$AZ" account set --subscription "$AZ_SUBSCRIPTION"

# Both nodes must be Arc-connected (stage 40). Collect their resource ids for the PUT body.
# ONLY our two nodes, and only when Connected — an unfiltered [].id sweep would PUT any stray/stale
# Arc machine in the RG into arcNodeResourceIds and poison Validate (audit finding 2026-07-01).
ARCIDS=$("$AZ" connectedmachine list -g "$RESOURCE_GROUP" --subscription "$AZ_SUBSCRIPTION" \
  --query "[?(name=='${NODE1_NAME}'||name=='${NODE2_NAME}')&&status=='Connected'].id" -o tsv | tr '\n' ' ')
NARC=$(echo "$ARCIDS" | wc -w)
[ "$NARC" -eq 2 ] || { echo "expected 2 Connected Arc machines ($NODE1_NAME,$NODE2_NAME) in $RESOURCE_GROUP, found $NARC — run stage 40 / check az connectedmachine list"; exit 2; }

# edgeDevices VALIDATE action FIRST (the step the portal runs as "validate selected machines").
# HARD-WON (2026-07-02): a fresh edge device's reported inventory has NO osVersion until this
# action runs — the deploymentSettings Validate then fails in ~60s with a misleading
# "Unsupported Azure Stack HCI OS Version" (it read null). POST the action with BARE RESOURCE IDS
# in the body (full https URLs -> 400 'not in a correct format') and poll the async operation.
EDGE_VALIDATE="${EDGE_VALIDATE:-yes}"
if [ "$EDGE_VALIDATE" = "yes" ]; then
  RID1="/subscriptions/$AZ_SUBSCRIPTION/resourceGroups/$RESOURCE_GROUP/providers/Microsoft.HybridCompute/machines/$NODE1_NAME/providers/Microsoft.AzureStackHCI/edgeDevices/default"
  RID2="/subscriptions/$AZ_SUBSCRIPTION/resourceGroups/$RESOURCE_GROUP/providers/Microsoft.HybridCompute/machines/$NODE2_NAME/providers/Microsoft.AzureStackHCI/edgeDevices/default"
  echo "+ edgeDevices validate action (populates OS inventory; portal parity)"
  OPURL=$("$AZ" rest --method post --url "https://management.azure.com$RID1/validate?api-version=$API" \
    --body "{\"edgeDeviceIds\":[\"$RID1\",\"$RID2\"]}" --verbose 2>&1 \
    | grep -o "https://management.azure.com/providers/Microsoft.AzureStackHCI/locations/[^']*" | head -1)
  [ -n "$OPURL" ] || { echo "edge validate POST failed"; exit 2; }
  t0=$(date +%s)
  while :; do
    EST=$("$AZ" rest --method get --url "$OPURL" --query status -o tsv 2>/dev/null)
    echo "  [$(date +%H:%M:%S)] edge validate: ${EST:-?}"
    [ "$EST" = "Succeeded" ] && break
    [ "$EST" = "Failed" ] && { echo "edge validate FAILED:"; "$AZ" rest --method get --url "$OPURL" -o json | head -c 1500; exit 2; }
    [ $(( ($(date +%s)-t0)/60 )) -ge 45 ] && { echo "edge validate TIMEOUT"; exit 2; }
    sleep 60
  done
fi

# deploymentSettings is a CHILD of the cluster resource — the parent must exist or the PUT 404s
# with ParentResourceNotFound (hit live 2026-07-02; previously created manually, another lifecycle
# gap). Create the empty cluster shell with a SystemAssigned identity if missing (idempotent).
CLURL="https://management.azure.com/subscriptions/$AZ_SUBSCRIPTION/resourceGroups/$RESOURCE_GROUP/providers/Microsoft.AzureStackHCI/clusters/$CLUSTER_NAME?api-version=$API"
if ! "$AZ" rest --method get --url "$CLURL" >/dev/null 2>&1; then
  echo "+ cluster resource $CLUSTER_NAME missing — creating shell (SystemAssigned identity)"
  "$AZ" rest --method put --url "$CLURL" \
    --body "{\"location\":\"${LOCATION:-eastus}\",\"identity\":{\"type\":\"SystemAssigned\"},\"properties\":{}}" >/dev/null \
    || { echo "cluster shell create FAILED"; exit 2; }
  sleep 20
fi

# Build the deploymentSettings PUT body for a given mode from the rendered template.
build_body(){ # <mode>
  "$NODE" -e '
    const fs=require("fs");
    const [tmpl,mode,out,ids]=process.argv.slice(1);
    const d=JSON.parse(fs.readFileSync(tmpl,"utf8"));
    const p=d.properties||d;
    p.deploymentMode=mode;
    p.arcNodeResourceIds=ids.split(/\s+/).filter(Boolean);
    fs.writeFileSync(out,JSON.stringify({properties:p}));
  ' "$TMPLW" "$1" "$BODYW" "$ARCIDS"
}

# Poll deploymentSettings/default to a terminal provisioningState. Echoes the final state.
poll(){ # <mode> <max-cycles> <sleep-secs>
  local mode="$1" max="${2:-180}" nap="${3:-60}" i j ps
  for i in $(seq 1 "$max"); do
    j=$("$AZ" rest --method GET --url "$URL" 2>/dev/null)
    ps=$(printf '%s' "$j" | "$NODE" -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{console.log((JSON.parse(s).properties||{}).provisioningState||"none")}catch(e){console.log("none")}})')
    echo "  [$(date +%H:%M:%S)] $mode provisioningState=$ps" >&2
    case "$ps" in Succeeded|Failed|Canceled) echo "$ps"; return 0;; esac
    sleep "$nap"
  done
  echo "Timeout"
}

put(){ "$AZ" rest --method PUT --url "$URL" --headers "Content-Type=application/json" --body @"$BODYW" >/dev/null; }

echo "+ VALIDATE (deploymentMode=Validate)"
build_body Validate; put
VRES=$(poll Validate 75 60)
[ "$VRES" = "Succeeded" ] || { echo "VALIDATE failed ($VRES). Inspect: az rest --method GET --url '$URL'"; exit 1; }
echo "  VALIDATE Succeeded."

[ "$ONLY" = "--validate-only" ] && { echo "validate-only: stopping after validation."; exit 0; }

echo "+ DEPLOY (deploymentMode=Deploy; cluster build runs ~1-3h)"
build_body Deploy; put
DRES=$(poll Deploy 180 120)
[ "$DRES" = "Succeeded" ] || { echo "DEPLOY ended in $DRES. Inspect deploymentStatus: az rest --method GET --url '$URL'"; exit 1; }
echo "CLUSTER $CLUSTER_NAME deployed. Witness (${WITNESS_TYPE:-cloud}) set via deployment settings."
echo "Proceed to stage 60 (custom location / AKS-Arc / GPU day-2)."