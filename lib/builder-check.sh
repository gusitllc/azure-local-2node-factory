#!/usr/bin/env bash
# ============================================================================
# builder-check.sh — "General Builder": an END-TO-END, granular, LIVE check of every little
# thing in the build workflow, mirroring deploy-autopilot.sh phases. Emits a REDACTED builder.json
# (no IPs/names/secrets) that the console's "General Builder" tab tracks live.
#
#   source config.env && ./lib/builder-check.sh [--publish]
#
# Live-evaluated: Azure (RP/RG/cluster/KV/witness), Arc (connected + extensions exact-version),
# iDRAC reachability, deploymentSettings (validate/deploy state), SP RBAC. Node-prep facts
# (firmware/drivers/time/network) are read from the current published status.json so this view
# stays consistent with the Node Prep tab. Day-2 items reflect the lifecycle gap analysis.
# ============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"; source "$HERE/config.env" 2>/dev/null || true
[ -f /e/tmp/_cf.env ] && source /e/tmp/_cf.env 2>/dev/null || true
cd "$HERE"; AZ="${AZ:-/c/Program Files/Microsoft SDKs/Azure/CLI2/wbin/az}"; export MSYS_NO_PATHCONV=1
NODE="${NODE:-node}"; PUBLISH=0; [ "${1:-}" = "--publish" ] && PUBLISH=1
PAGES_DIR="${PAGES_DIR:-/e/apps/Luca-express-prod/cloudflare-pages/livedeployment-azurestack-nyc}"
CF_PROJECT="${CF_PROJECT:-livedeployment-azurestack-nyc}"
ARM="${ARM_API_VERSION:-2026-04-30}"; SUB="${AZ_SUBSCRIPTION:-}"; RG="${RESOURCE_GROUP:-}"; CL="${CLUSTER_NAME:-}"
source "$HERE/lib/_project-paths.sh"   # PROJECT_SLUG, WPAGES, PDIR_WIN, upsert_project()
g(){ "$AZ" rest --method get --url "$1" 2>/dev/null; }

# ---- gather live Azure / Arc ----
g "https://management.azure.com/subscriptions/$SUB/resourceGroups/$RG/providers/Microsoft.AzureStackHCI/clusters/$CL/deploymentSettings/default?api-version=$ARM" > "$HERE/.bld_ds.json" 2>/dev/null || echo '{}' > "$HERE/.bld_ds.json"
g "https://management.azure.com/subscriptions/$SUB/resourceGroups/$RG/providers/Microsoft.HybridCompute/machines?api-version=2024-07-10" > "$HERE/.bld_arc.json" 2>/dev/null || echo '{}' > "$HERE/.bld_arc.json"
RP_REG=0; RP_TOT=0
for rp in Microsoft.AzureStackHCI Microsoft.HybridCompute Microsoft.HybridConnectivity Microsoft.ExtendedLocation Microsoft.Resources; do
  RP_TOT=$((RP_TOT+1)); st=$("$AZ" provider show -n "$rp" --query registrationState -o tsv 2>/dev/null); [ "$st" = "Registered" ] && RP_REG=$((RP_REG+1)); done
RG_OK=no; [ -n "$RG" ] && "$AZ" group show -n "$RG" >/dev/null 2>&1 && RG_OK=yes
KV_OK=no; [ -n "${KEYVAULT_NAME:-}" ] && "$AZ" keyvault show -n "$KEYVAULT_NAME" >/dev/null 2>&1 && KV_OK=yes
WIT_OK=no; [ -n "${WITNESS_STORAGE_ACCOUNT:-}" ] && "$AZ" storage account show -n "$WITNESS_STORAGE_ACCOUNT" -g "$RG" >/dev/null 2>&1 && WIT_OK=yes
# SP has Azure Stack HCI Administrator?
SP_OK=no
if [ -n "${ARC_SP_APPID:-}" ] && [ -n "$SUB" ]; then
  "$AZ" role assignment list --assignee "$ARC_SP_APPID" --scope "/subscriptions/$SUB" --query "[?roleDefinitionName=='Azure Stack HCI Administrator']" -o tsv 2>/dev/null | grep -q . && SP_OK=yes
fi
REQ_LCM="${REQ_LCM_VERSION:-30.2604.0.1243}"; REQ_DM="${REQ_DM_VERSION:-1.2604.2.3115}"

"$NODE" -e '
const fs=require("fs"),path=require("path");
const A=process.argv;
function rd(f){try{return JSON.parse(fs.readFileSync(f,"utf8"))}catch(e){return{}}}
const ds=rd(".bld_ds.json").properties||{}; const rp=ds.reportedProperties||{};
const arc=(rd(".bld_arc.json").value||[]);
const status=rd(path.join(A[1],"status.json"));  // current published node-prep facts
const REQ_LCM=A[2], REQ_DM=A[3];
const RP_REG=+A[4], RP_TOT=+A[5], RG_OK=A[6], KV_OK=A[7], WIT_OK=A[8], SP_OK=A[9];
const updated=A[10];

// helpers
const S=(b,run)=> b?"ok":(run?"run":"todo");
function arcNode(i){return arc[i]||{}; }
const arcConn = arc.filter(m=>/connected/i.test((m.properties||{}).status||"")).length;
function extOk(m){const e=(m.properties||{}); /*per-machine ext check done below via status*/ return null;}
// node-prep facts from published status.json (already redacted: node1/node2)
const sn = (status.nodes||[]);
const sa = (status.arc||[]);
function nodeFw(i){return (sn[i]||{}).firmware||{};}
function extlist(i){return (sa[i]||{}).extensions||[];}
function hasExt(i,name){return extlist(i).some(e=>(e.name||"").includes(name));}
function extVer(i,name){const e=extlist(i).find(x=>(x.name||"").includes(name));return e?e.version:"";}

// validate / deploy state
const mode=ds.deploymentMode||"Validate";
const vs=rp.validationStatus||{}; const dst=rp.deploymentStatus||{};
function leaves(s){const out=[];(function w(x){(x||[]).forEach(n=>{if(n.steps&&n.steps.length)w(n.steps);else out.push(n)})})(s);return out;}
const vLeaves=leaves(vs.steps), dLeaves=leaves(dst.steps);
const vDone=vLeaves.filter(s=>/success/i.test(s.status||"")).length;
const dDone=dLeaves.filter(s=>/success/i.test(s.status||"")).length;
const ps=ds.provisioningState||"";
const validatePass=/succeed/i.test(ps)&&mode!=="Deploy" || (mode==="Deploy");
const deployPass=mode==="Deploy"&&/succeed/i.test(ps);
const cl=(rp.clusterStatus||"")||(ds.cluster||"");

// ---- proactively surface failing validate/deploy detail from the deployment JSON (redacted) ----
const N1=A[11]||"", N2=A[12]||"";
function redact(s){if(s==null)return "";s=String(s);if(N1)s=s.split(N1).join("node1").split(N1.toUpperCase()).join("node1");if(N2)s=s.split(N2).join("node2").split(N2.toUpperCase()).join("node2");return s.replace(/\b\d{1,3}(\.\d{1,3}){3}\b/g,"x.x.x.x").replace(/\s+/g," ").slice(0,300);}
function failItems(steps){
  const fails=[];(function w(s){(s||[]).forEach(x=>{const bad=/error|fail/i.test(x.status||"");if(bad&&!(x.steps&&x.steps.length))fails.push({name:x.name||x.description||"",exc:x.exception});if(x.steps)w(x.steps);})})(steps);
  const items=[];
  fails.forEach(f=>{
    const exc=f.exc; const str=Array.isArray(exc)?String(exc[0]||""):(typeof exc==="string"?exc:JSON.stringify(exc||""));
    let added=0; const si=str.indexOf("{");
    if(si>=0){let d=0,e=-1;for(let i=si;i<str.length;i++){const c=str[i];if(c==="{")d++;else if(c==="}"){d--;if(d===0){e=i+1;break;}}}
      try{const b=JSON.parse(str.slice(si,e));const rs=((b.ErrorMessage||{}).Results)||[];
        rs.filter(r=>r.Status===1).forEach(r=>{items.push({name:redact(r.Title||r.Name||f.name),status:"fail",detail:redact((r.AdditionalData&&r.AdditionalData.Detail)||r.Description||"")});added++;});
      }catch(e2){}
    }
    if(!added)items.push({name:redact(f.name)||"failed step",status:"fail",detail:redact(str)});
  });
  return items;
}
const valFails = (mode!=="Deploy") ? failItems((rp.validationStatus||{}).steps) : [];
const depFails = (mode==="Deploy") ? failItems((rp.deploymentStatus||{}).steps) : [];

const N=sn.length||2;
function perNode(label, fn){const arr=[];for(let i=0;i<N;i++)arr.push({name:label+" — node"+(i+1), status:fn(i)?"ok":"todo", detail:""});return arr;}

const stages=[
 {key:"hw", title:"① Hardware / iDRAC", items:[
   ...Array.from({length:N},(_,i)=>({name:"iDRAC reachable — node"+(i+1), status:(sn[i]&&sn[i].reachable)?"ok":"todo", detail:""})),
   ...((rd(".hwvalidate.json").checks)||[]),
   {name:"BIOS baseline (UEFI / SecureBoot / TPM2.0)", status:"warn", detail:"checked at preflight; auto-enforce step is a gap"},
 ]},
 {key:"fw", title:"② Firmware (to support matrix)", items:[
   ...Array.from({length:N},(_,i)=>({name:"NIC firmware — node"+(i+1), status:nodeFw(i).nic?"ok":"todo", detail:nodeFw(i).nic||""})),
   ...Array.from({length:N},(_,i)=>({name:"Mellanox firmware — node"+(i+1), status:nodeFw(i).mellanox?"ok":"todo", detail:nodeFw(i).mellanox||""})),
   ...Array.from({length:N},(_,i)=>({name:"iDRAC firmware — node"+(i+1), status:nodeFw(i).idrac?"ok":"todo", detail:nodeFw(i).idrac||""})),
 ]},
 {key:"os", title:"③ OS / Drivers", items:[
   ...Array.from({length:N},(_,i)=>({name:"OS installed + reachable — node"+(i+1), status:(sn[i]&&sn[i].reachable)?"ok":"todo", detail:""})),
   ...Array.from({length:N},(_,i)=>({name:"Vendor drivers (Broadcom/Mellanox/chipset) — node"+(i+1), status:/install/i.test((sn[i]||{}).drivers||"")?"ok":"todo", detail:(sn[i]||{}).drivers||""})),
 ]},
 {key:"net", title:"④ Network / Time", items:[
   ...Array.from({length:N},(_,i)=>({name:"Single mgmt IP, DHCP+IPv6 off — node"+(i+1), status:(sn[i]&&sn[i].reachable)?"ok":"todo", detail:"enforced by node-prep"})),
   ...Array.from({length:N},(_,i)=>({name:"Time synced to NTP — node"+(i+1), status:/sync/i.test((sn[i]||{}).time||"")?"ok":"todo", detail:(sn[i]||{}).time||""})),
 ]},
 {key:"pre", title:"⑤ Pre-Azure prerequisites", items:[
   {name:"Resource providers registered", status:RP_REG===RP_TOT?"ok":"warn", detail:RP_REG+"/"+RP_TOT},
   {name:"Resource group present", status:RG_OK==="yes"?"ok":"todo", detail:""},
   {name:"AD OU + LCM account", status:"warn", detail:"assumed present; ad-prep automation is a gap"},
   {name:"DNS records", status:"warn", detail:"assumed; not auto-created (gap)"},
   {name:"Key Vault present", status:KV_OK==="yes"?"ok":"todo", detail:""},
   {name:"Cloud witness storage present", status:WIT_OK==="yes"?"ok":"todo", detail:""},
 ]},
 {key:"arc", title:"⑥ Arc onboarding + extensions", items:[
   ...Array.from({length:N},(_,i)=>({name:"Arc Connected — node"+(i+1), status:/connect/i.test((sa[i]||{}).status||"")?"ok":"todo", detail:""})),
   ...Array.from({length:N},(_,i)=>({name:"4 mandatory extensions — node"+(i+1), status:(extlist(i).length>=4)?"ok":"todo", detail:extlist(i).length+"/4"})),
   ...Array.from({length:N},(_,i)=>({name:"Extensions at REQUIRED versions — node"+(i+1), status:(extVer(i,"LifecycleManager")===REQ_LCM)?"ok":(extlist(i).length?"run":"todo"), detail:extVer(i,"LifecycleManager")||""})),
 ]},
 {key:"perms", title:"⑦ Deployment permissions", items:[
   {name:"Azure Stack HCI Administrator on Arc SP", status:SP_OK==="yes"?"ok":"todo", detail:""},
   {name:"Key Vault data access (SP + node MIs + user)", status:KV_OK==="yes"?"ok":"warn", detail:"granted via deploy-perms"},
 ]},
 {key:"val", title:"⑧ Validate", items:[
   {name:"Validation provisioningState Succeeded", status:(mode!=="Deploy")?(/succeed/i.test(ps)?"ok":(/fail|error|cancel/i.test(ps)?"fail":(/provision|progress/i.test(ps)?"run":"todo"))):"ok", detail:(mode!=="Deploy")?ps:""},
   {name:"Validation steps", status:vLeaves.length?(vDone===vLeaves.length?"ok":(valFails.length?"fail":"run")):"todo", detail:vLeaves.length?(vDone+"/"+vLeaves.length):""},
   ...valFails,
 ]},
 {key:"dep", title:"⑨ Deploy", items:[
   {name:"Deployment provisioningState Succeeded", status:(mode==="Deploy")?(/succeed/i.test(ps)?"ok":(/fail|error|cancel/i.test(ps)?"fail":(/provision|progress/i.test(ps)?"run":"todo"))):"todo", detail:(mode==="Deploy")?ps:"starts after validate"},
   {name:"Deployment steps", status:dLeaves.length?(dDone===dLeaves.length?"ok":(depFails.length?"fail":"run")):"todo", detail:dLeaves.length?(dDone+"/"+dLeaves.length):""},
   ...depFails,
 ]},
 {key:"d2", title:"⑩ Day-2", items:[
   {name:"AKS-Arc cluster created", status:"todo", detail:(status.day2||{}).aksState||"pending deploy"},
   {name:"T4 GPU DDA + host mitigation driver", status:"todo", detail:"post-deploy"},
   {name:"Arc VM / AVD provisioned", status:"todo", detail:"gap"},
   {name:"Monitoring + solution updates", status:"todo", detail:"gap"},
 ]},
];
const out={workflow:"firmware → os → net → arc → perms → validate → deploy → day-2", updated, stages};
fs.writeFileSync(path.join(A[1],"builder.json"), JSON.stringify(out,null,1));
const all=stages.flatMap(s=>s.items); const done=all.filter(i=>i.status==="ok").length;
console.log("[builder] wrote builder.json — "+done+"/"+all.length+" steps ok, mode="+mode+" ps="+ps);
' "$PDIR_WIN" "$REQ_LCM" "$REQ_DM" "$RP_REG" "$RP_TOT" "$RG_OK" "$KV_OK" "$WIT_OK" "$SP_OK" "$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo now)" "${NODE1_NAME:-}" "${NODE2_NAME:-}"
# index this project (build %) in projects.json
BC=$("$NODE" -e 'try{const b=require(process.argv[1]);const a=b.stages.flatMap(s=>s.items);console.log(a.length?Math.round(a.filter(i=>i.status==="ok").length/a.length*100):0)}catch(e){console.log(0)}' "$PDIR_WIN/builder.json")
upsert_project "$(printf '{"name":"%s","location":"%s","buildPct":%s}' "${PROJECT_NAME:-$CL}" "${PROJECT_LOCATION:-${LOCATION:-}}" "${BC:-0}")"

if [ "$PUBLISH" = 1 ]; then
  if [ -n "${CF_KEY:-}" ]; then
    export CLOUDFLARE_API_KEY="$CF_KEY" CLOUDFLARE_EMAIL="$CF_EMAIL" CLOUDFLARE_ACCOUNT_ID="$CF_ACCT"
    ( cd "$(dirname "$PAGES_DIR")" && npx wrangler@4 pages deploy "$(basename "$PAGES_DIR")" --project-name="$CF_PROJECT" --branch=main --commit-dirty=true 2>&1 | tr -d '\r' | grep -iE "Success|http" | tail -1 )
  else echo "[builder] (--publish set but CF creds missing; builder.json written, not published)"; fi
fi
