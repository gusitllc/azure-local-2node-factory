#!/usr/bin/env bash
# ============================================================================
# datacenter-inventory.sh — ONE-STOP data center infrastructure inventory for the console's
# "Data Center" tab. Aggregates, subscription-wide:
#   • every Azure Local (Azure Stack HCI) cluster (nodes, status, version, region)
#   • every server / hypervisor host (Arc machines) — model, CPU cores, RAM, OS, role, cluster
#   • iDRAC IP per server (from DC_IDRAC_MAP) + optional Redfish enrich (NIC count, BIOS/firmware)
# Emits a GLOBAL datacenter.json at the site root. This tab is OWNER-only behind the access key,
# so it shows REAL detail (iDRAC IPs) for resource control — it is NOT redacted like the per-project
# public tabs. Secret VALUES (passwords/keys) are never emitted.
#
#   source config.env && ./lib/datacenter-inventory.sh [--publish] [--redfish]
# DC_IDRAC_MAP="host1=10.0.0.1,host2=10.0.0.2" maps Arc/cluster node names -> iDRAC IPs.
# ============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"; source "$HERE/config.env" 2>/dev/null || true
[ -f /e/tmp/_cf.env ] && source /e/tmp/_cf.env 2>/dev/null || true
cd "$HERE"; AZ="${AZ:-/c/Program Files/Microsoft SDKs/Azure/CLI2/wbin/az}"; export MSYS_NO_PATHCONV=1
NODE="${NODE:-node}"; PUBLISH=0; REDFISH=0
for a in "$@"; do [ "$a" = "--publish" ] && PUBLISH=1; [ "$a" = "--redfish" ] && REDFISH=1; done
SUB="${AZ_SUBSCRIPTION:?}"
PAGES_DIR="${PAGES_DIR:-/e/apps/Luca-express-prod/cloudflare-pages/livedeployment-azurestack-nyc}"
WPAGES=$(echo "$PAGES_DIR" | sed -E 's#^/([a-zA-Z])/#\1:/#')
CF_PROJECT="${CF_PROJECT:-livedeployment-azurestack-nyc}"
g(){ "$AZ" rest --method get --url "$1" 2>/dev/null; }

echo "[dc-inv] querying clusters + arc machines (subscription-wide)..."
g "https://management.azure.com/subscriptions/$SUB/providers/Microsoft.AzureStackHCI/clusters?api-version=2026-04-30" > "$HERE/.dc_cl.json"
g "https://management.azure.com/subscriptions/$SUB/providers/Microsoft.HybridCompute/machines?api-version=2024-07-10" > "$HERE/.dc_arc.json"

# optional: iDRAC Redfish enrich for mapped hosts
: > "$HERE/.dc_redfish.json"; echo "{}" > "$HERE/.dc_redfish.json"
if [ "$REDFISH" = 1 ] && [ -n "${DC_IDRAC_MAP:-}" ]; then
  IU="${IDRAC_USER:-root}"; CANDS=("${IDRAC_PASS:-}" "${IDRAC_PASS_FALLBACK:-}")
  authpass(){ local ip="$1" p; for p in "${CANDS[@]}"; do [ -z "$p" ] && continue; curl -sk --max-time 10 -u "$IU:$p" "https://$ip/redfish/v1/Systems/System.Embedded.1" 2>/dev/null | grep -q PowerState && { echo "$p"; return 0; }; done; return 1; }
  echo "{" > "$HERE/.dc_redfish.json"; firstr=1
  IFS=',' read -ra PAIRS <<< "$DC_IDRAC_MAP"
  for pair in "${PAIRS[@]}"; do
    host="${pair%%=*}"; ip="${pair##*=}"; [ -z "$ip" ] && continue
    IPASS="$(authpass "$ip")" || continue
    S=$(curl -sk --max-time 15 -u "$IU:$IPASS" "https://$ip/redfish/v1/Systems/System.Embedded.1")
    line=$(echo "$S" | "$NODE" -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{try{const o=JSON.parse(d);process.stdout.write(JSON.stringify({bios:o.BiosVersion||"",power:o.PowerState||"",health:(o.Status||{}).Health||""}))}catch(e){process.stdout.write("{}")}})')
    [ $firstr -eq 0 ] && echo "," >> "$HERE/.dc_redfish.json"; firstr=0
    printf '"%s":{"idrac":"%s","redfish":%s}' "$host" "$ip" "${line:-{}}" >> "$HERE/.dc_redfish.json"
  done
  echo "}" >> "$HERE/.dc_redfish.json"
fi

"$NODE" -e '
const fs=require("fs"),path=require("path");
function rd(f){try{return JSON.parse(fs.readFileSync(f,"utf8"))}catch(e){return{}}}
const clusters=(rd(".dc_cl.json").value||[]);
const arc=(rd(".dc_arc.json").value||[]);
const rf=rd(".dc_redfish.json");
const idracMap={}; (process.argv[2]||"").split(",").forEach(p=>{const [h,ip]=p.split("=");if(h&&ip)idracMap[h.toLowerCase()]=ip;});
function rgOf(id){return (String(id).split("/resourceGroups/")[1]||"").split("/")[0];}
const clOut=clusters.map(c=>{const p=c.properties||{};const rp=p.reportedProperties||{};return {
  name:c.name, rg:rgOf(c.id), region:c.location, status:p.status||p.provisioningState,
  version:rp.clusterVersion||"-", nodes:(rp.nodes||[]).length, nodeNames:(rp.nodes||[]).map(n=>n.name)};});
// map node-name -> cluster
const nodeCluster={}; clOut.forEach(c=>(c.nodeNames||[]).forEach(n=>nodeCluster[(n||"").toLowerCase()]=c.name));
const servers=arc.map(m=>{const p=m.properties||{};const dp=p.detectedProperties||{};const nm=(m.name||"");const key=nm.toLowerCase();
  const inCluster=nodeCluster[key]||"";
  const role=inCluster?"Azure Local node (Hyper-V)":(/server/i.test(dp.model||"")?"Server / hypervisor":"host");
  const r=rf[nm]||rf[key]||{};
  return {name:nm, model:dp.model||"", manufacturer:dp.manufacturer||"", cores:dp.logicalCoreCount||dp.coreCount||"?",
    ramGiB:dp.totalPhysicalMemoryInGigabytes||"?", os:(p.osName||"")+" "+(p.osVersion||""), arc:p.status||"",
    cluster:inCluster||"(standalone)", role, rg:rgOf(m.id),
    idrac:idracMap[key]||(r.idrac||""), bios:(r.redfish||{}).bios||"", power:(r.redfish||{}).power||"", health:(r.redfish||{}).health||""};});
const hypervisors=servers.filter(s=>/hyper-v|azure local/i.test(s.role)).length;
const out={updated:new Date().toISOString().replace("T"," ").slice(0,19)+"Z",
  note:"Owner control center — gated. Real iDRAC IPs shown for resource control; secret values never included.",
  summary:{clusters:clOut.length, servers:servers.length, hypervisors:hypervisors,
           totalCores:servers.reduce((a,s)=>a+(+s.cores||0),0), totalRamGiB:servers.reduce((a,s)=>a+(+s.ramGiB||0),0)},
  clusters:clOut, servers:servers};
fs.writeFileSync(path.join(process.argv[1],"datacenter.json"), JSON.stringify(out,null,1));
console.log("[dc-inv] "+clOut.length+" clusters, "+servers.length+" servers ("+hypervisors+" hypervisors), "+out.summary.totalCores+" cores, "+out.summary.totalRamGiB+" GiB");
' "$WPAGES" "${DC_IDRAC_MAP:-}"

if [ "$PUBLISH" = 1 ] && [ -n "${CF_KEY:-}" ]; then
  export CLOUDFLARE_API_KEY="$CF_KEY" CLOUDFLARE_EMAIL="$CF_EMAIL" CLOUDFLARE_ACCOUNT_ID="$CF_ACCT"
  ( cd "$(dirname "$PAGES_DIR")" && npx wrangler@4 pages deploy "$(basename "$PAGES_DIR")" --project-name="$CF_PROJECT" --branch=main --commit-dirty=true 2>&1 | tr -d '\r' | grep -iE "Success|http" | tail -1 )
fi