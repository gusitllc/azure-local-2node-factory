#!/usr/bin/env bash
# ============================================================================
# ext-version-sync.sh — DISCOVER + PIN the Arc extension versions the deployment currently requires.
#
# The mandatory Azure Local Arc extension versions (LcmController, DeviceManagementExtension,
# TelemetryAndDiagnostics, EdgeRemoteSupport) are a MOVING TARGET — Microsoft publishes new ones
# roughly weekly/monthly, and the cluster Validate requires an EXACT match ("installed version is
# not equal to required version"). So DON'T hardcode versions and DON'T clone a reference node
# (it drifts too). Instead: the VALIDATOR is the source of truth — it names the required version
# in its error. This script fires Validate, parses the required version per extension, pins exactly
# that on every node (enableAutomaticUpgrade=false so it can't overshoot to "latest"), refreshes the
# EdgeDevice, and re-Validates — looping until the versions match.
#
#   source config.env && ./lib/ext-version-sync.sh        # uses deploy/<CLUSTER_NAME>-deployment-settings.json
# ============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"; source "$HERE/config.env" 2>/dev/null || true
cd "$HERE"   # so spawned Windows tools (node/curl) resolve relative paths to the repo, not /e -> E:\e
AZ="${AZ:-/c/Program Files/Microsoft SDKs/Azure/CLI2/wbin/az}"; export MSYS_NO_PATHCONV=1
NODE="${NODE:-node}"; SUB="${AZ_SUBSCRIPTION:?}"; RG="${RESOURCE_GROUP:?}"; CL="${CLUSTER_NAME:?}"
APIV="${ARM_API_VERSION:-2026-04-30}"; EXTAPI="2024-07-10"
PAYLOAD="deploy/${CL}-deployment-settings.json"; [ -f "$PAYLOAD" ] || { echo "no payload $PAYLOAD"; exit 1; }
DSURL="https://management.azure.com/subscriptions/$SUB/resourceGroups/$RG/providers/Microsoft.AzureStackHCI/clusters/$CL/deploymentSettings/default?api-version=$APIV"
tok(){ "$AZ" account get-access-token --query accessToken -o tsv 2>/dev/null; }
mURL(){ echo "https://management.azure.com/subscriptions/$SUB/resourceGroups/$RG/providers/Microsoft.HybridCompute/machines/$1"; }
# extension TYPE (as the validator names it) -> "ResourceName Publisher"
typemap(){ case "$1" in
  LcmController) echo "AzureEdgeLifecycleManager Microsoft.AzureStack.Orchestration";;
  DeviceManagementExtension) echo "AzureEdgeDeviceManagement Microsoft.Edge";;
  TelemetryAndDiagnostics) echo "AzureEdgeTelemetryAndDiagnostics Microsoft.AzureStack.Observability";;
  EdgeRemoteSupport) echo "AzureEdgeRemoteSupport Microsoft.AzureStack.Observability";;
  *) echo "";; esac; }
# node names from the payload's arcNodeResourceIds
NODES=$("$NODE" -e 'const o=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));console.log((o.properties.arcNodeResourceIds||[]).map(x=>x.split("/").pop()).join(" "))' "$PAYLOAD")
echo "nodes: $NODES"

for attempt in 1 2 3 4 5; do
  echo "=== sync attempt $attempt: fire Validate, read required versions ==="
  T=$(tok)
  curl -s -X DELETE -H "Authorization: Bearer $T" "$DSURL" -o /dev/null; sleep 15
  curl -s -X PUT -H "Authorization: Bearer $T" -H "Content-Type: application/json" --data "@$PAYLOAD" "$DSURL" -D ".sync_hdr" -o /dev/null
  ASYNC=$(grep -i azure-asyncoperation ".sync_hdr" 2>/dev/null | tr -d '\r' | sed 's/.*: //' | head -1)
  for i in $(seq 1 30); do
    PS=$("$AZ" rest --method get --url "$DSURL" 2>/dev/null | "$NODE" -e 'try{console.log((JSON.parse(require("fs").readFileSync(0,"utf8")).properties||{}).provisioningState||"?")}catch(e){console.log("?")}')
    echo "  provisioningState=$PS"; echo "$PS" | grep -qiE "Succeeded|Failed|Canceled" && break; sleep 30
  done
  [ "$PS" = "Succeeded" ] && { echo "VALIDATE PASSED (extensions in sync)"; exit 0; }
  ERR=$(curl -s -H "Authorization: Bearer $(tok)" "$ASYNC" 2>/dev/null)
  # parse: Mandatory extension [TYPE] installed version [X] is not equal to required version [Y]
  PAIRS=$(echo "$ERR" | "$NODE" -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{const m=[...s.matchAll(/Mandatory extension \[([A-Za-z]+)\][^\]]*installed version \[[^\]]*\] is not equal to required version \[([^\]]+)\]/g)];const seen={};m.forEach(x=>seen[x[1]]=x[2]);console.log(Object.entries(seen).map(([t,v])=>t+"="+v).join(" "))})')
  if [ -z "$PAIRS" ]; then
    echo "no version-mismatch in error -> not a version problem. Error was:"; echo "$ERR" | "$NODE" -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{console.log(JSON.stringify(JSON.parse(s).error||"-").slice(0,500))}catch(e){console.log(s.slice(0,400))}})'
    exit 2
  fi
  echo "  REQUIRED versions discovered: $PAIRS"
  for pv in $PAIRS; do
    TYPE="${pv%%=*}"; VER="${pv##*=}"; read EXTNAME PUB <<<"$(typemap "$TYPE")"
    [ -z "$EXTNAME" ] && { echo "  (unknown type $TYPE, skip)"; continue; }
    "$NODE" -e 'require("fs").writeFileSync(process.argv[4],JSON.stringify({location:process.env.LOCATION||"eastus",properties:{publisher:process.argv[2],type:process.argv[1],typeHandlerVersion:process.argv[3],enableAutomaticUpgrade:false,autoUpgradeMinorVersion:false,settings:{}}}))' "$TYPE" "$PUB" "$VER" ".sync_body"
    for n in $NODES; do
      echo "  pin $n/$EXTNAME -> $VER"
      "$AZ" rest --method delete --url "$(mURL $n)/extensions/$EXTNAME?api-version=$EXTAPI" --output none 2>/dev/null
      "$AZ" rest --method put --url "$(mURL $n)/extensions/$EXTNAME?api-version=$EXTAPI" --body "@.sync_body" --headers "Content-Type=application/json" --output none 2>/dev/null
    done
  done
  echo "  wait for pinned extensions Succeeded on all nodes..."
  for i in $(seq 1 30); do
    bad=0; for n in $NODES; do c=$("$AZ" rest --method get --url "$(mURL $n)/extensions?api-version=$EXTAPI" 2>/dev/null | "$NODE" -e 'try{const v=(JSON.parse(require("fs").readFileSync(0,"utf8")).value||[]);console.log(v.filter(e=>(e.properties||{}).provisioningState!=="Succeeded").length)}catch(e){console.log(9)}'); bad=$((bad+c)); done
    [ "$bad" = "0" ] && break; sleep 30
  done
  # NOTE: re-pinning (delete+PUT) the DeviceManagement extension above re-runs its handler, which
  # recreates/refreshes the EdgeDevice resource the validator reads (the "create EdgeDevice again" hint).
  # We deliberately do NOT delete edgeDevices/default (recreation can lag and leave it missing).
  echo "  pinned; letting DeviceManagement refresh the EdgeDevice before re-Validate..."
  sleep 90
done
echo "ext-version-sync: did not converge after retries"; exit 2
