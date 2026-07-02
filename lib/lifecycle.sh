#!/usr/bin/env bash
# ============================================================================
# lifecycle.sh — RESOURCE RECYCLE & MAINTAIN for VMs / hosts. Surfaces stale, unused, or
# unhealthy machines (Arc status Expired/Disconnected, or out-of-cluster) as RECYCLE candidates,
# with a recommended action. Emits lifecycle.json for the Data Center tab. NON-destructive:
# the actual recycle action is a separate, CONFIRM-gated subcommand (recover.sh recycle-arc).
#
#   source config.env && ./lib/lifecycle.sh [--publish]
# ============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"; source "$HERE/config.env" 2>/dev/null || true
[ -f /e/tmp/_cf.env ] && source /e/tmp/_cf.env 2>/dev/null || true
cd "$HERE"; AZ="${AZ:-/c/Program Files/Microsoft SDKs/Azure/CLI2/wbin/az}"; export MSYS_NO_PATHCONV=1
NODE="${NODE:-node}"; PUBLISH=0; [ "${1:-}" = "--publish" ] && PUBLISH=1
SUB="${AZ_SUBSCRIPTION:?}"
PAGES_DIR="${PAGES_DIR:-/e/apps/Luca-express-prod/cloudflare-pages/livedeployment-azurestack-nyc}"
WPAGES=$(echo "$PAGES_DIR" | sed -E 's#^/([a-zA-Z])/#\1:/#'); CF_PROJECT="${CF_PROJECT:-livedeployment-azurestack-nyc}"

"$AZ" rest --method get --url "https://management.azure.com/subscriptions/$SUB/providers/Microsoft.HybridCompute/machines?api-version=2024-07-10" 2>/dev/null > "$HERE/.lc_arc.json"
"$AZ" rest --method get --url "https://management.azure.com/subscriptions/$SUB/providers/Microsoft.AzureStackHCI/clusters?api-version=2026-04-30" 2>/dev/null > "$HERE/.lc_cl.json"
ARCW=$(echo "$HERE/.lc_arc.json" | sed -E 's#^/([a-zA-Z])/#\1:/#'); CLW=$(echo "$HERE/.lc_cl.json" | sed -E 's#^/([a-zA-Z])/#\1:/#')

"$NODE" -e '
const fs=require("fs"),path=require("path");
function rd(f){try{return JSON.parse(fs.readFileSync(f,"utf8"))}catch(e){return{}}}
const arc=(rd(process.argv[1]).value||[]);
const clusters=(rd(process.argv[2]).value||[]);
const clusterNodes=new Set(); clusters.forEach(c=>((c.properties||{}).reportedProperties||{}).nodes?.forEach(n=>clusterNodes.add((n.name||"").toLowerCase())));
function rg(id){return (String(id).split("/resourceGroups/")[1]||"").split("/")[0];}
const cands=[];
arc.forEach(m=>{const p=m.properties||{};const st=p.status||"";const nm=m.name||"";const inCl=clusterNodes.has(nm.toLowerCase());
  const last=p.lastStatusChange||p.lastHeartbeat||"";
  let reason="", action="", sev="ok";
  if(/expired/i.test(st)){reason="Arc agent EXPIRED — host gone or decommissioned"; action="deregister stale Arc machine (recover.sh recycle-arc "+nm+" "+rg(m.id)+" --confirm)"; sev="fail";}
  else if(/disconnect/i.test(st)){reason="Arc DISCONNECTED — host down or agent stopped"; action="investigate; if decommissioned, deregister"; sev="warn";}
  else if(!inCl && /Virtual Machine/i.test((p.detectedProperties||{}).model||"") ){reason="standalone VM (not a cluster node)"; action="review for consolidation / decommission"; sev="todo";}
  if(reason) cands.push({type:/Virtual Machine/i.test((p.detectedProperties||{}).model||"")?"VM":"host", name:nm, rg:rg(m.id), status:st, lastSeen:last, reason, action, severity:sev});
});
cands.sort((a,b)=>({fail:0,warn:1,todo:2}[a.severity]-{fail:0,warn:1,todo:2}[b.severity]));
const out={updated:new Date().toISOString().replace("T"," ").slice(0,19)+"Z",
  summary:{candidates:cands.length, expired:cands.filter(c=>/expired/i.test(c.status)).length, disconnected:cands.filter(c=>/disconnect/i.test(c.status)).length},
  candidates:cands};
fs.writeFileSync(path.join(process.argv[3],"lifecycle.json"), JSON.stringify(out,null,1));
console.log("[lifecycle] "+cands.length+" recycle candidates ("+out.summary.expired+" expired, "+out.summary.disconnected+" disconnected)");
' "$ARCW" "$CLW" "$WPAGES"

if [ "$PUBLISH" = 1 ] && [ -n "${CF_KEY:-}" ]; then
  export CLOUDFLARE_API_KEY="$CF_KEY" CLOUDFLARE_EMAIL="$CF_EMAIL" CLOUDFLARE_ACCOUNT_ID="$CF_ACCT"
  ( cd "$(dirname "$PAGES_DIR")" && npx wrangler@4 pages deploy "$(basename "$PAGES_DIR")" --project-name="$CF_PROJECT" --branch=main --commit-dirty=true 2>&1 | tr -d '\r' | grep -iE "Success|http" | tail -1 )
fi