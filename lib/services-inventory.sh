#!/usr/bin/env bash
# ============================================================================
# services-inventory.sh — "what's happening with my infra SERVICES" for the Data Center tab.
# Collects health of: Azure Local clusters (from Azure), and AD DS / DHCP / DNS / Hyper-V hosts
# (via WinRM PowerShell, using OS_ADMIN_PASS). Emits services.json the console renders with ✓/✗.
#
#   source config.env && ./lib/services-inventory.sh [--publish]
#
# Configure targets in config.env (gitignored), e.g.:
#   export SVC_ADDS="dc01"          # AD DS / DNS domain controller(s), comma-separated host/IP
#   export SVC_DHCP="dc01"          # DHCP server host(s)
#   export SVC_HYPERV="hv01,hv02"   # standalone Hyper-V host(s)  (Azure Local nodes auto-covered)
#   export OS_ADMIN_PASS=...        # WinRM admin creds (Administrator); never hardcode
# Hosts must be WinRM-reachable from the box running this (or adapt to Arc Run Command).
# ============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"; source "$HERE/config.env" 2>/dev/null || true
[ -f /e/tmp/_cf.env ] && source /e/tmp/_cf.env 2>/dev/null || true
cd "$HERE"; AZ="${AZ:-/c/Program Files/Microsoft SDKs/Azure/CLI2/wbin/az}"; export MSYS_NO_PATHCONV=1
NODE="${NODE:-node}"; PS="powershell.exe"; PUBLISH=0; [ "${1:-}" = "--publish" ] && PUBLISH=1
SUB="${AZ_SUBSCRIPTION:?}"; OSP="${OS_ADMIN_PASS:-}"
PAGES_DIR="${PAGES_DIR:-/e/apps/Luca-express-prod/cloudflare-pages/livedeployment-azurestack-nyc}"
WPAGES=$(echo "$PAGES_DIR" | sed -E 's#^/([a-zA-Z])/#\1:/#')
CF_PROJECT="${CF_PROJECT:-livedeployment-azurestack-nyc}"
ROWS="$HERE/.svc_rows.ndjson"; ROWSW=$(echo "$ROWS" | sed -E 's#^/([a-zA-Z])/#\1:/#'); : > "$ROWS"
add(){ printf '{"service":"%s","host":"%s","status":"%s","detail":"%s"}\n' "$1" "$2" "$3" "$(echo "$4"|tr -d '"'|cut -c1-160)" >> "$ROWS"; }

# ---- 1) Azure Local clusters (from Azure, no host access needed) ----
"$AZ" rest --method get --url "https://management.azure.com/subscriptions/$SUB/providers/Microsoft.AzureStackHCI/clusters?api-version=2026-04-30" 2>/dev/null \
 | "$NODE" -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{(JSON.parse(d).value||[]).forEach(c=>{const p=c.properties||{};const ok=/connected|succeed/i.test(p.status||"")?"ok":/fail|disconnect/i.test(p.status||"")?"fail":"warn";process.stdout.write("Azure Local cluster|"+c.name+"|"+ok+"|"+(p.status||"")+" v"+((p.reportedProperties||{}).clusterVersion||"-")+"\n")})})' \
 | while IFS='|' read -r svc host st det; do add "$svc" "$host" "$st" "$det"; done

# ---- 2) WinRM service probes (AD DS / DHCP / DNS / Hyper-V) ----
winrm_ps(){ # <host> <ps-script> -> stdout
  local host="$1" script="$2"
  [ -z "$OSP" ] && { echo "__NOCRED__"; return; }
  cat > "$HERE/.svc_q.ps1" <<PS
\$c=New-Object System.Management.Automation.PSCredential('Administrator',(ConvertTo-SecureString '$OSP' -AsPlainText -Force))
try{ Invoke-Command -ComputerName $host -Credential \$c -Authentication Negotiate -ScriptBlock { $script } -ErrorAction Stop }
catch{ "__ERR__: " + \$_.Exception.Message }
PS
  "$PS" -NoProfile -ExecutionPolicy Bypass -File "$HERE/.svc_q.ps1" 2>/dev/null | tr -d '\r'
}
probe(){ # <label> <host> <svcName> <extra-ps>
  local label="$1" host="$2"
  for h in $(echo "$2" | tr ',' ' '); do
    [ -z "$h" ] && continue
    local out; out=$(winrm_ps "$h" "$3")
    if [ "$out" = "__NOCRED__" ]; then add "$label" "$h" "warn" "set OS_ADMIN_PASS to probe";
    elif echo "$out" | grep -q "__ERR__\|^$"; then add "$label" "$h" "fail" "$(echo "$out"|head -1)";
    else add "$label" "$h" "ok" "$(echo "$out"|tr '\n' ' '|cut -c1-150)"; fi
  done
}
[ -n "${SVC_ADDS:-}" ]   && probe "AD DS / DNS" "$SVC_ADDS"  '(Get-Service NTDS,DNS,DFSR -EA SilentlyContinue | % { $_.Name+"="+$_.Status }) -join " "; "FSMO="+((netdom query fsmo) -join ";")'
[ -n "${SVC_DHCP:-}" ]   && probe "DHCP" "$SVC_DHCP"        '"svc="+(Get-Service DHCPServer -EA SilentlyContinue).Status; "scopes="+((Get-DhcpServerv4Scope -EA SilentlyContinue).Count); $s=Get-DhcpServerv4Statistics -EA SilentlyContinue; "inUse%="+[int]$s.PercentageInUse'
[ -n "${SVC_HYPERV:-}" ] && probe "Hyper-V" "$SVC_HYPERV"   '$h=Get-VMHost -EA SilentlyContinue; "host="+$h.ComputerName; $v=Get-VM -EA SilentlyContinue; "vms="+($v.Count)+" running="+(($v|?{$_.State -eq "Running"}).Count)'

# ---- assemble services.json ----
"$NODE" -e '
const fs=require("fs"),path=require("path");
const rows=fs.readFileSync(process.argv[1],"utf8").split("\n").filter(Boolean).map(l=>{try{return JSON.parse(l)}catch(e){return null}}).filter(Boolean);
const out={updated:new Date().toISOString().replace("T"," ").slice(0,19)+"Z", services:rows};
fs.writeFileSync(path.join(process.argv[2],"services.json"), JSON.stringify(out,null,1));
console.log("[services] "+rows.length+" service rows ("+rows.filter(r=>r.status==="ok").length+" ok)");
' "$ROWSW" "$WPAGES"

if [ "$PUBLISH" = 1 ] && [ -n "${CF_KEY:-}" ]; then
  export CLOUDFLARE_API_KEY="$CF_KEY" CLOUDFLARE_EMAIL="$CF_EMAIL" CLOUDFLARE_ACCOUNT_ID="$CF_ACCT"
  ( cd "$(dirname "$PAGES_DIR")" && npx wrangler@4 pages deploy "$(basename "$PAGES_DIR")" --project-name="$CF_PROJECT" --branch=main --commit-dirty=true 2>&1 | tr -d '\r' | grep -iE "Success|http" | tail -1 )
fi