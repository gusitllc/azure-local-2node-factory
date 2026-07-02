#!/usr/bin/env bash
# ============================================================================
# track-deployment.sh — LIVE progress of the cluster Validate / Deploy.
# Polls the deploymentSettings and prints, each refresh: overall provisioningState, done/total steps,
# the step currently running, elapsed time, and any failed step (with its exception). Works for BOTH
# Validate (reportedProperties.validationStatus, ~25 steps/~15 min) and Deploy (deploymentStatus,
# ~55 steps/~2.5-3 h). Exits when the operation reaches a terminal state.
#
#   source config.env && ./lib/track-deployment.sh [intervalSeconds]
# ============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"; source "$HERE/config.env" 2>/dev/null || true
cd "$HERE"; AZ="${AZ:-/c/Program Files/Microsoft SDKs/Azure/CLI2/wbin/az}"; export MSYS_NO_PATHCONV=1
NODE="${NODE:-node}"; SUB="${AZ_SUBSCRIPTION:?}"; RG="${RESOURCE_GROUP:?}"; CL="${CLUSTER_NAME:?}"
URL="https://management.azure.com/subscriptions/$SUB/resourceGroups/$RG/providers/Microsoft.AzureStackHCI/clusters/$CL/deploymentSettings/default?api-version=${ARM_API_VERSION:-2026-04-30}"
INT="${1:-30}"
echo "tracking $CL deploymentSettings (every ${INT}s) — Ctrl-C to stop"
while true; do
  "$AZ" rest --method get --url "$URL" 2>/dev/null > "$HERE/.track.json" || { echo "[$(date +%H:%M:%S)] (transient get error)"; sleep "$INT"; continue; }
  LINE=$("$NODE" -e '
    const o=JSON.parse(require("fs").readFileSync(".track.json","utf8"));const p=o.properties||{};const rp=p.reportedProperties||{};
    const mode=p.deploymentMode||"?";
    const st=(mode==="Deploy"?(rp.deploymentStatus||{}):(rp.validationStatus||{}));
    // flatten leaf steps
    const leaves=[];(function w(s){(s||[]).forEach(x=>{if(x.steps&&x.steps.length)w(x.steps);else leaves.push(x)})})(st.steps);
    const done=leaves.filter(s=>/success/i.test(s.status||"")).length;
    const cur=leaves.find(s=>/inprogress|running|started/i.test(s.status||""));
    const failed=leaves.filter(s=>/error|fail/i.test(s.status||""));
    // elapsed from earliest start to now-ish (use last endTime as proxy)
    let out=p.provisioningState+" | "+mode+" "+(st.status||"-")+" | steps "+done+"/"+leaves.length;
    if(cur) out+=" | now: "+((cur.name||cur.description||"").slice(0,60));
    if(failed.length) out+=" | FAILED: "+failed.map(f=>(f.name||f.description||"").slice(0,40)).join("; ");
    console.log(out);
  ')
  echo "[$(date +%H:%M:%S)] $LINE"
  echo "$LINE" | grep -qiE "^(Succeeded|Failed|Canceled) " && break
  sleep "$INT"
done
echo "=== final step detail (non-success) ==="
"$NODE" -e '
  const o=JSON.parse(require("fs").readFileSync(".track.json","utf8"));const p=o.properties||{};const rp=p.reportedProperties||{};
  const st=(p.deploymentMode==="Deploy"?(rp.deploymentStatus||{}):(rp.validationStatus||{}));
  function w(s,d){(s||[]).forEach(x=>{const ok=/success/i.test(x.status||"");if(!ok)console.log("  ".repeat(d)+"["+(x.status||"?")+"] "+(x.name||x.description||"").slice(0,80)+(x.exception?(" :: "+String(x.exception).slice(0,220)):""));if(x.steps)w(x.steps,d+1)})}
  console.log("provisioningState="+p.provisioningState+"  "+(p.deploymentMode||"")+"="+(st.status||"-"));
  w(st.steps,1);
'
