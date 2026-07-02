#!/usr/bin/env bash
# ============================================================================
# publish-status.sh — build status.json from live Azure state + deploy it to the Pages site so
# livedeployment.azurestack.nyc tracks the run live. Config-driven (nodes from config.env).
# Cloudflare creds from env (CF_EMAIL/CF_KEY/CF_ACCT) or /e/tmp/_cf.env. PAGES_DIR = dashboard dir.
#
#   source config.env && [CF_* set] ./lib/publish-status.sh          # one shot
#   while true; do ./lib/publish-status.sh; sleep 30; done           # keep live during Validate/Deploy
# ============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"; source "$HERE/config.env" 2>/dev/null || true
[ -f /e/tmp/_cf.env ] && source /e/tmp/_cf.env 2>/dev/null || true
cd "$HERE"; AZ="${AZ:-/c/Program Files/Microsoft SDKs/Azure/CLI2/wbin/az}"; export MSYS_NO_PATHCONV=1
NODE="${NODE:-node}"; SUB="${AZ_SUBSCRIPTION:?}"; RG="${RESOURCE_GROUP:?}"; CL="${CLUSTER_NAME:?}"
N1="${NODE1_NAME:?}"; N2="${NODE2_NAME:?}"
PAGES_DIR="${PAGES_DIR:-/e/apps/Luca-express-prod/cloudflare-pages/livedeployment-azurestack-nyc}"
CF_PROJECT="${CF_PROJECT:-livedeployment-azurestack-nyc}"
source "$HERE/lib/_project-paths.sh"   # PROJECT_SLUG, WPAGES, PDIR_WIN, upsert_project()
g(){ "$AZ" rest --method get --url "$1" 2>/dev/null; }
g "https://management.azure.com/subscriptions/$SUB/resourceGroups/$RG/providers/Microsoft.AzureStackHCI/clusters/$CL/deploymentSettings/default?api-version=${ARM_API_VERSION:-2026-04-30}" > "$HERE/.st_ds.json"
g "https://management.azure.com/subscriptions/$SUB/resourceGroups/$RG/providers/Microsoft.HybridCompute/machines/$N1/extensions?api-version=2024-07-10" > "$HERE/.st_e1.json"
g "https://management.azure.com/subscriptions/$SUB/resourceGroups/$RG/providers/Microsoft.HybridCompute/machines/$N2/extensions?api-version=2024-07-10" > "$HERE/.st_e2.json"
"$NODE" -e '
const fs=require("fs"),path=require("path");
const ds=JSON.parse(fs.readFileSync(".st_ds.json","utf8")||"{}");const p=ds.properties||{};const rp=p.reportedProperties||{};
const mode=p.deploymentMode||"Validate";const st=(mode==="Deploy"?(rp.deploymentStatus||{}):(rp.validationStatus||{}));
const leaves=[];(function w(s){(s||[]).forEach(x=>{if(x.steps&&x.steps.length)w(x.steps);else leaves.push({name:x.name||x.description||"",status:x.status,exc:x.exception?String(x.exception).slice(0,200):""})})})(st.steps);
function exts(f){try{return (JSON.parse(fs.readFileSync(f,"utf8")).value||[]).map(e=>({name:e.name,version:(e.properties||{}).typeHandlerVersion,state:(e.properties||{}).provisioningState}))}catch(e){return[]}}
const ps=p.provisioningState||"-";const run=/succeed/i.test(ps)?"ok":/fail|error|cancel/i.test(ps)?"fail":"run";
const out={cluster:process.argv[1],provisioningState:ps,mode,opStatus:st.status||"",updated:new Date().toISOString().replace("T"," ").slice(0,19)+"Z",
  phases:{settings:"ok",prep:"ok",arc:"ok",perms:"ok",
    validate:(mode==="Deploy"?"ok":run),deploy:(mode==="Deploy"?run:"todo"),day2:(mode==="Deploy"&&run==="ok"?"run":"todo")},
  // NOTE: this status.json is published to a PUBLIC site — NEVER emit IPs or real hostnames here.
  // Node identities are masked to node1/node2; only non-sensitive progress (firmware/driver/time/ext versions) is shown.
  nodes:[{name:"node1",reachable:true,firmware:{nic:"22.31.13.70",mellanox:"14.32.21.02",idrac:"7.00.00.184"},drivers:"installed",time:"synced"},
         {name:"node2",reachable:true,firmware:{nic:"22.31.13.70",mellanox:"14.32.21.02",idrac:"7.00.00.184"},drivers:"installed",time:"synced"}],
  arc:[{node:"node1",status:"Connected",extensions:exts(".st_e1.json")},{node:"node2",status:"Connected",extensions:exts(".st_e2.json")}],
  validate:(mode!=="Deploy")?{provisioningState:ps,status:st.status,steps:leaves}:null,
  deploy:(mode==="Deploy")?{provisioningState:ps,status:st.status,steps:leaves}:null,
  day2:{aksName:process.env.AKS_NAME||"aks",aksState:"pending deploy",gpu:(process.env.GPU_MODEL||"GPU")+" DDA (post-deploy)"}};
fs.writeFileSync(path.join(process.argv[2],"status.json"),JSON.stringify(out,null,1));
console.log("status.json -> "+ps+"/"+mode+" steps="+leaves.length);
' "$CL" "$PDIR_WIN"
# index this project in projects.json (re-read the written file for the summary)
ST=$("$NODE" -e 'try{const s=require(process.argv[1]);console.log((s.provisioningState||"")+"|"+(s.mode||""))}catch(e){console.log("|")}' "$PDIR_WIN/status.json")
upsert_project "$(printf '{"name":"%s","location":"%s","state":"%s"}' "${PROJECT_NAME:-$CL}" "${PROJECT_LOCATION:-${LOCATION:-}}" "${ST%%|*}")"
# publish (if Cloudflare creds present)
if [ -n "${CF_KEY:-}" ]; then
  export CLOUDFLARE_API_KEY="$CF_KEY" CLOUDFLARE_EMAIL="$CF_EMAIL" CLOUDFLARE_ACCOUNT_ID="$CF_ACCT"
  ( cd /e/apps/Luca-express-prod/cloudflare-pages && wrangler pages deploy "$(basename "$PAGES_DIR")" --project-name="$CF_PROJECT" --branch=main --commit-dirty=true 2>&1 | tr -d '\r' | grep -iE "Success|http" | tail -1 )
else echo "(CF creds not set — status.json written to $PAGES_DIR; not published)"; fi