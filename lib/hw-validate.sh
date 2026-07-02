#!/usr/bin/env bash
# ============================================================================
# hw-validate.sh — comprehensive HARDWARE validation gate (runs BEFORE firmware), checking the
# settings Microsoft requires for Azure Local, per node + cross-node symmetry, via iDRAC Redfish
# (no OS needed). Catches the failure classes Azure's own Validate only surfaces ~15 min in.
#
#   source config.env && ./lib/hw-validate.sh [--publish]
#
# Checks: disk symmetry + no failed drives; RAM (symmetry + min); CPU (symmetry); TPM 2.0 present;
# SecureBoot; UEFI boot mode; CPU virtualization (VT/AMD-V); SR-IOV; NICs (count/models symmetry,
# ≥2, link). Writes a REDACTED .hwvalidate.json that builder-check.sh folds into General Builder
# ① Hardware. Exit 0 = pass, 2 = at least one CRITICAL mismatch.
# ============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"; source "$HERE/config.env" 2>/dev/null || true
PUBLISH=0; [ "${1:-}" = "--publish" ] && PUBLISH=1
INV="$HERE/.inv_data.json"; SYS="$HERE/.sys_data.json"; HV="$HERE/.hwvalidate.json"
IU="${IDRAC_USER:-root}"; CANDS=("${IDRAC_PASS:-}" "${IDRAC_PASS_FALLBACK:-}")   # creds from env/config.env only
MIN_RAM_GIB="${MIN_RAM_GIB:-128}"
jget(){ node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{try{process.stdout.write(eval(process.argv[1]))}catch(e){}})' "$1"; }
authpass(){ local ip="$1" p; for p in "${CANDS[@]}"; do [ -z "$p" ] && continue
  curl -sk --max-time 12 -u "$IU:$p" "https://$ip/redfish/v1/Systems/System.Embedded.1" 2>/dev/null | grep -q PowerState && { echo "$p"; return 0; }; done; return 1; }

# 1) disks
bash "$HERE/lib/disk-inventory.sh" "$INV" || { echo "[hw-validate] inventory gather failed"; exit 1; }

# 2) system / BIOS / SecureBoot / NIC facts per node
echo '{"nodes":[' > "$SYS"; first=1
for spec in "node1:${NODE1_IDRAC:-}" "node2:${NODE2_IDRAC:-}"; do
  label="${spec%%:*}"; ip="${spec##*:}"; [ -z "$ip" ] && continue
  IPASS="$(authpass "$ip")" || { echo "[hw-validate] $label ($ip) auth failed" >&2; continue; }
  td=$(mktemp -d)
  curl -sk --max-time 20 -u "$IU:$IPASS" "https://$ip/redfish/v1/Systems/System.Embedded.1" > "$td/sys.json"
  curl -sk --max-time 20 -u "$IU:$IPASS" "https://$ip/redfish/v1/Systems/System.Embedded.1/SecureBoot" > "$td/sb.json"
  curl -sk --max-time 20 -u "$IU:$IPASS" "https://$ip/redfish/v1/Systems/System.Embedded.1/Bios" > "$td/bios.json"
  curl -sk --max-time 25 -u "$IU:$IPASS" "https://$ip/redfish/v1/Systems/System.Embedded.1/EthernetInterfaces?\$expand=*(\$levels=1)" > "$td/nics.json"
  TDW=$(echo "$td" | sed -E 's#^/([a-zA-Z])/#\1:/#')
  fact=$(node -e '
    const fs=require("fs"),path=require("path");const A=process.argv;const dir=A[2];
    function J(f){try{return JSON.parse(fs.readFileSync(path.join(dir,f),"utf8"))}catch(e){return {}}}
    const s=J("sys.json"), sb=J("sb.json"), bios=J("bios.json"), nics=J("nics.json"); const ba=(bios.Attributes||{});
    const tpm=(s.TrustedModules||[]).map(t=>t.InterfaceType||t.FirmwareVersion||"").join(",");
    const nicList=(nics.Members||[]).filter(n=>n.Id&&!/CPU|iDRAC/i.test(n.Id)).map(n=>({id:n.Id,link:n.LinkStatus||(n.Status&&n.Status.State),name:(n.Name||"").trim()}));
    process.stdout.write(JSON.stringify({
      label:A[1],
      cpuModel:((s.ProcessorSummary&&s.ProcessorSummary.Model)||"").trim(), cpuCount:(s.ProcessorSummary&&s.ProcessorSummary.Count)||0,
      ramGiB:Math.round((s.MemorySummary&&s.MemorySummary.TotalSystemMemoryGiB)||0),
      biosVersion:s.BiosVersion||"",
      tpm:tpm, tpmOn:(/2\.0|TPM2/i.test(tpm))||(/Enabled/i.test(ba.Tpm2Hierarchy||ba.TpmSecurity||"")),
      secureBoot:((sb.SecureBootCurrentBoot||sb.SecureBootEnable||ba.SecureBoot||"")+""),
      bootMode:ba.BootMode||"",
      procVirt:ba.ProcVirtualization||"", sriov:ba.SriovGlobalEnable||"",
      nicCount:nicList.length, nics:nicList
    }));
  ' "$label" "$TDW")
  rm -rf "$td"
  [ -z "$fact" ] && fact="{\"label\":\"$label\"}"
  [ $first -eq 0 ] && echo "," >> "$SYS"; first=0
  printf '%s' "$fact" >> "$SYS"
done
echo ']}' >> "$SYS"

# 3) evaluate
node -e '
const fs=require("fs");
const inv=(JSON.parse(fs.readFileSync(process.argv[1],"utf8")).nodes)||[];
const sys=(JSON.parse(fs.readFileSync(process.argv[2],"utf8")).nodes)||[];
const MINRAM=+process.argv[3];
function dsig(n){const g={};(n.drives||[]).forEach(d=>{const k=(d.media||"?")+"@"+d.capGB+"GB";g[k]=(g[k]||0)+1;});return g;}
const checks=[]; let crit=0;
function add(name,ok,detail,severity){checks.push({name,status:ok?"ok":(severity==="warn"?"warn":"fail"),detail:detail||""});if(!ok&&severity!=="warn")crit++;}
// per-node required settings
sys.forEach((s,i)=>{const tag=" — node"+(i+1);
  add("RAM ≥ "+MINRAM+" GiB"+tag, (s.ramGiB||0)>=MINRAM, (s.ramGiB||0)+" GiB", (s.ramGiB||0)>=MINRAM?"":"warn");
  add("TPM 2.0 present"+tag, !!s.tpmOn, s.tpm||"not detected");
  add("SecureBoot enabled"+tag, /enabled|true|UEFI/i.test(s.secureBoot), s.secureBoot||"?");
  add("UEFI boot mode"+tag, /uefi/i.test(s.bootMode), s.bootMode||"?");
  add("CPU virtualization (VT/AMD-V)"+tag, /enabled/i.test(s.procVirt), s.procVirt||"?");
  add("SR-IOV enabled"+tag, /enabled/i.test(s.sriov), s.sriov||"?", /enabled/i.test(s.sriov)?"":"warn");
  add("NICs ≥ 2"+tag, (s.nicCount||0)>=2, (s.nicCount||0)+" NIC(s)");
});
// disk: failed drives + symmetry
inv.forEach((n,i)=>{const dead=(n.drives||[]).filter(d=>!d.capGB);add("No failed/0 GB drives — node"+(i+1), dead.length===0, dead.length?(dead.length+" failed"):"none");});
function cmp(label, fn, sev){ if(inv.length<2&&sys.length<2)return;
  const a=fn(0), b=fn(1); add(label+" matches across nodes", JSON.stringify(a)===JSON.stringify(b), "node1="+a+" / node2="+b, sev);}
if(inv.length>=2){const a=dsig(inv[0]),b=dsig(inv[1]);const keys=new Set([...Object.keys(a),...Object.keys(b)]);
  keys.forEach(k=>{const x=a[k]||0,y=b[k]||0;if(x!==y){crit++;checks.push({name:"Disk "+k.replace("@"," ")+" count matches",status:"fail",detail:"node1="+x+", node2="+y});}});}
if(sys.length>=2){
  cmp("RAM", i=>(sys[i].ramGiB||0)+"GiB");
  cmp("CPU model", i=>sys[i].cpuModel||"?");
  cmp("CPU socket count", i=>sys[i].cpuCount||0);
  cmp("NIC count", i=>sys[i].nicCount||0);
}
const verdict=crit?"fail":"ok";
const out={updated:new Date().toISOString().replace("T"," ").slice(0,19)+"Z", verdict, checks,
  perNode:inv.map((n,i)=>({node:"node"+(i+1),ssd:(n.drives||[]).filter(d=>d.media==="SSD").length,hdd:(n.drives||[]).filter(d=>d.media==="HDD").length,total:(n.drives||[]).length,
    ram:(sys[i]&&sys[i].ramGiB)||0, cpu:(sys[i]&&sys[i].cpuModel)||"", cpuCount:(sys[i]&&sys[i].cpuCount)||0, nics:(sys[i]&&sys[i].nicCount)||0,
    tpm:(sys[i]&&sys[i].tpmOn)?"2.0":"none", secureBoot:(sys[i]&&sys[i].secureBoot)||"?", bootMode:(sys[i]&&sys[i].bootMode)||"?", biosVersion:(sys[i]&&sys[i].biosVersion)||"",
    groups:Object.entries(dsig(n)).map(([k,c])=>c+"× "+k.replace("@"," "))}))};
fs.writeFileSync(process.argv[4],JSON.stringify(out,null,1));
console.log("\n=== HARDWARE VALIDATION (Microsoft requirements): "+(verdict==="ok"?"PASS":"FAIL ("+crit+" critical)")+" ===");
out.perNode.forEach(p=>console.log("  "+p.node+": "+p.ram+"GiB RAM, "+p.nics+" NICs, disks "+p.groups.join(", ")));
checks.filter(c=>c.status==="fail").forEach(c=>console.log("  ✗ "+c.name+" — "+c.detail));
checks.filter(c=>c.status==="warn").forEach(c=>console.log("  ⚠ "+c.name+" — "+c.detail));
process.exit(verdict==="ok"?0:2);
' "$INV" "$SYS" "$MIN_RAM_GIB" "$HV"
RC=$?
# publish a REDACTED hardware.json for the console's Hardware Inventory tab (node1/node2 only), per project
PAGES_DIR="${PAGES_DIR:-/e/apps/Luca-express-prod/cloudflare-pages/livedeployment-azurestack-nyc}"
source "$HERE/lib/_project-paths.sh"   # PROJECT_SLUG, WPAGES, PDIR_WIN, upsert_project()
if [ -f "$HV" ]; then
  node -e 'require("fs").copyFileSync(process.argv[1],require("path").join(process.argv[2],"hardware.json"))' "$HV" "$PDIR_WIN" && echo "[hw-validate] wrote $PAGES_DIR/projects/$PROJECT_SLUG/hardware.json"
  HVV=$(node -e 'try{console.log(require(process.argv[1]).verdict||"")}catch(e){console.log("")}' "$HV")
  upsert_project "$(printf '{"name":"%s","location":"%s","hwVerdict":"%s"}' "${PROJECT_NAME:-${CLUSTER_NAME:-}}" "${PROJECT_LOCATION:-${LOCATION:-}}" "$HVV")"
fi
if [ "$PUBLISH" = 1 ]; then echo "[hw-validate] refreshing console (builder.json + hardware.json)..."; bash "$HERE/lib/builder-check.sh" --publish; fi
exit $RC