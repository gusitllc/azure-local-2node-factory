#!/usr/bin/env bash
# ============================================================================
# ip-inventory.sh — IPAM for the Data Center tab: for each IP in the /24, WHAT it is (purpose),
# its host, a live HEARTBEAT (ping), and whether it's a RECYCLE candidate (down + no purpose, or a
# free pool address). Run on a host with line-of-sight to the subnet.
#
#   source config.env && ./lib/ip-inventory.sh [--publish]
#
# Subnet: IP_SUBNET (e.g. 203.0.113) or derived from GATEWAY. Purpose map is built from config
# (GATEWAY/DNS/TIME_SERVER/NODE*_HOST_IP/DEPLOYER_IP/INFRA_IP_POOL_*) + DC_IDRAC_MAP. Gated tab → real IPs OK.
# ============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"; source "$HERE/config.env" 2>/dev/null || true
[ -f /e/tmp/_cf.env ] && source /e/tmp/_cf.env 2>/dev/null || true
cd "$HERE"; NODE="${NODE:-node}"; PUBLISH=0; [ "${1:-}" = "--publish" ] && PUBLISH=1
PAGES_DIR="${PAGES_DIR:-/e/apps/Luca-express-prod/cloudflare-pages/livedeployment-azurestack-nyc}"
WPAGES=$(echo "$PAGES_DIR" | sed -E 's#^/([a-zA-Z])/#\1:/#'); CF_PROJECT="${CF_PROJECT:-livedeployment-azurestack-nyc}"
BASE="${IP_SUBNET:-${GATEWAY%.*}}"; [ -z "$BASE" ] && BASE="203.0.113"
echo "[ipam] sweeping $BASE.0/24 ..."

# build purpose map -> .ipam_map (ip<TAB>purpose<TAB>host)
MAP="$HERE/.ipam_map"; : > "$MAP"
addp(){ [ -n "$1" ] && printf '%s\t%s\t%s\n' "$1" "$2" "${3:-}" >> "$MAP"; }
addp "$GATEWAY" "gateway" ""
for ip in $(echo "${DNS:-}" | tr ',' ' '); do addp "$ip" "DNS / AD DC" ""; done
for ip in $(echo "${TIME_SERVER:-}" | tr ', ' ' '); do [ -n "$ip" ] && addp "${ip%% *}" "NTP" ""; done
addp "${NODE1_HOST_IP:-}" "cluster node mgmt" "${NODE1_NAME:-node1}"
addp "${NODE2_HOST_IP:-}" "cluster node mgmt" "${NODE2_NAME:-node2}"
addp "${DEPLOYER_IP:-}" "deployer / ISO server" "deployer"
# iDRAC map (host=ip)
IFS=',' read -ra PRS <<< "${DC_IDRAC_MAP:-}"; for p in "${PRS[@]}"; do h="${p%%=*}"; i="${p##*=}"; addp "$i" "iDRAC (OOB)" "$h"; done
# infra IP pool range
POOLS="${INFRA_IP_POOL_START:-}"; POOLE="${INFRA_IP_POOL_END:-}"

# parallel ping sweep -> .ipam_up (one alive ip per line)
UP="$HERE/.ipam_up"; : > "$UP"
for h in $(seq 1 254); do ( ping -n 1 -w 400 "$BASE.$h" >/dev/null 2>&1 && echo "$BASE.$h" >> "$UP" ) & done; wait
sort -t. -k4 -n "$UP" -o "$UP" 2>/dev/null || true
ALIVE=$(wc -l < "$UP" | tr -d ' ')
echo "[ipam] $ALIVE addresses responding"

MAPW=$(echo "$MAP" | sed -E 's#^/([a-zA-Z])/#\1:/#'); UPW=$(echo "$UP" | sed -E 's#^/([a-zA-Z])/#\1:/#')
"$NODE" -e '
const fs=require("fs"),path=require("path");
const A=process.argv; const base=A[3], ps=parseInt(A[4]||"0"), pe=parseInt(A[5]||"0");
const up=new Set(fs.readFileSync(A[1],"utf8").split(/\r?\n/).filter(Boolean));
const map={}; fs.readFileSync(A[2],"utf8").split(/\r?\n/).filter(Boolean).forEach(l=>{const [ip,purpose,host]=l.split("\t");map[ip]={purpose,host:host||""};});
function inPool(n){ if(!ps||!pe)return false; const s=ps, e=pe; return n>=s&&n<=e; }
const ips=[];
for(let h=1;h<=254;h++){const ip=base+"."+h;const alive=up.has(ip);const m=map[ip];const poolN=inPool(h);
  let purpose=m?m.purpose:(poolN?"infra pool":""); let host=m?m.host:"";
  // recycle candidate: in-use-looking but dead, OR free pool slot, OR alive-but-unknown (rogue)
  let recycle="", flag="ok";
  if(m && !alive){recycle="assigned but DOWN — verify / reclaim"; flag="fail";}
  else if(!m && alive){purpose=purpose||"UNKNOWN (rogue?)"; recycle="alive but unassigned — identify or reclaim"; flag="warn";}
  else if(!m && !alive && poolN){purpose="infra pool (free)"; recycle="free — available to assign"; flag="todo";}
  if(!m && !alive && !poolN) continue; // skip truly empty addresses to keep the map focused
  ips.push({ip, last:h, purpose:purpose||"unassigned", host, alive, flag, recycle});
}
const reclaimable=ips.filter(x=>/reclaim|free/.test(x.recycle)).length;
const out={subnet:base+".0/24", updated:new Date().toISOString().replace("T"," ").slice(0,19)+"Z",
  summary:{responding:up.size, mapped:ips.filter(x=>x.purpose&&!/UNKNOWN|unassigned|free/.test(x.purpose)).length, reclaimable},
  ips};
fs.writeFileSync(path.join(A[6],"ipmap.json"), JSON.stringify(out,null,1));
console.log("[ipam] "+ips.length+" notable addresses, "+reclaimable+" reclaim candidates -> ipmap.json");
' "$UPW" "$MAPW" "$BASE" "${POOLS##*.}" "${POOLE##*.}" "$WPAGES"

if [ "$PUBLISH" = 1 ] && [ -n "${CF_KEY:-}" ]; then
  export CLOUDFLARE_API_KEY="$CF_KEY" CLOUDFLARE_EMAIL="$CF_EMAIL" CLOUDFLARE_ACCOUNT_ID="$CF_ACCT"
  ( cd "$(dirname "$PAGES_DIR")" && npx wrangler@4 pages deploy "$(basename "$PAGES_DIR")" --project-name="$CF_PROJECT" --branch=main --commit-dirty=true 2>&1 | tr -d '\r' | grep -iE "Success|http" | tail -1 )
fi