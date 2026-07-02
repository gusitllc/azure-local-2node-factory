#!/usr/bin/env bash
# ============================================================================
# deploy-autopilot.sh — AUTONOMOUS, SELF-HEALING Azure Local deploy.
# Runs the end-to-end pipeline; after each phase it VERIFIES, and on failure it
# DETECTS the symptom and invokes the matching recover/recover.sh helper, RETRIES,
# and only ESCALATES (stops for a human) when it genuinely can't self-heal.
# Every failure mode we hit in the field is encoded as detect -> remediate -> retry.
#
#   source config.env && IDRAC_PASS=... OS_ADMIN_PASS=... SIBLING_TEMPLATE=... ./deploy-autopilot.sh [--from PHASE]
#
# Idempotent + resumable: each phase re-checks state first, so re-runs skip done work.
# ============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; source "$HERE/config.env" 2>/dev/null || true
HEREW=$(echo "$HERE" | sed -E 's#^/([a-zA-Z])/#\1:/#')   # windows path for Windows-exe args (node/powershell)
source "$HERE/lib/redfish.sh" 2>/dev/null || true
AZ="${AZ:-/c/Program Files/Microsoft SDKs/Azure/CLI2/wbin/az}"; export MSYS_NO_PATHCONV=1
NODE="${NODE:-node}"; R="$HERE/recover/recover.sh"
: "${IDRAC_PASS:?}" "${OS_ADMIN_PASS:?}"; export IDRAC_PASS OS_ADMIN_PASS IDRAC_USER="${IDRAC_USER:-root}"
LOG="${TMP:-/e/tmp}/autopilot-$(echo "${CLUSTER_NAME:-cluster}").log"
say(){ echo "[$(date +%H:%M:%S)] $*" | tee -a "$LOG"; }
N1="${NODE1_HOST_IP:?}"; N2="${NODE2_HOST_IP:?}"; D1="${NODE1_IDRAC:?}"; D2="${NODE2_IDRAC:?}"
winrm(){ powershell -NoProfile -Command "(Test-NetConnection -ComputerName $1 -Port 5985 -WarningAction SilentlyContinue -InformationLevel Quiet)" 2>/dev/null | tr -d '\r'; }
rc(){ "$R" "$@" 2>&1 | tee -a "$LOG"; }   # run a recovery helper, tee'd

# attempt PHASE MAXTRIES  work_fn  verify_fn  heal_fn
attempt(){ local ph="$1" max="$2" work="$3" verify="$4" heal="$5" i
  say "PHASE $ph — start"
  for ((i=1;i<=max;i++)); do
    "$verify" && { say "PHASE $ph — OK (verified)"; return 0; }
    [ "$i" -eq 1 ] && "$work"
    if "$verify"; then say "PHASE $ph — OK"; return 0; fi
    say "PHASE $ph — verify failed (attempt $i/$max); self-healing…"
    "$heal" "$i" || { say "PHASE $ph — ESCALATE: remediation says human-needed"; return 2; }
    sleep 10
  done
  "$verify" && { say "PHASE $ph — OK after heal"; return 0; }
  say "PHASE $ph — ESCALATE: still failing after $max attempts"; return 2
}

# ---------- PHASE: firmware consistency (NIC fw must match the driver family) ----------
fw_verify(){ IDRAC_PASS="$IDRAC_PASS" "$NODE" "$HEREW/lib/fw-compare.js" "$D1" "$D2" >/dev/null 2>&1; }  # exit0 = identical
fw_work(){ rc fw-compare "$D1" "$D2" || true; }
fw_heal(){ say "fw drift -> review fw-plan; flash older node to baseline (recover.sh fw-flash-nic <idrac> <DUP-url>; fw-job; cold-cycle). Auto-flash needs the target DUP url -> mark manual."; return 1; }

# ---------- PHASE: nodes reachable on the mgmt network ----------
os_verify(){ [ "$(winrm "$N1")" = True ] && [ "$(winrm "$N2")" = True ]; }
os_work(){ :; }
os_heal(){ local n d
  for pair in "$N1 $D1" "$N2 $D2"; do set -- $pair; n="$1"; d="$2"
    [ "$(winrm "$n")" = True ] && continue
    say "node $n unreachable — diagnosing $d"
    local link; link=$(rf_get "$d" "/redfish/v1/Systems/System.Embedded.1/EthernetInterfaces/NIC.Integrated.1-1-1" 2>/dev/null | "$NODE" -e 'try{console.log(JSON.parse(require("fs").readFileSync(0,"utf8")).LinkStatus||"?")}catch(e){console.log("?")}')
    local osr; osr=$(rf_get "$d" "/redfish/v1/Systems/System.Embedded.1" 2>/dev/null | "$NODE" -e 'try{const o=JSON.parse(require("fs").readFileSync(0,"utf8"));console.log((o.BootProgress&&o.BootProgress.LastState)||"?")}catch(e){console.log("?")}')
    if [ "$link" = "LinkUp" ] && [ "$osr" = "OSRunning" ]; then
      say "  OS running + NIC LinkUp but no mgmt IP -> mgmt-NIC vendor driver missing OR fw mismatch. Staging drivers.iso ($d)."
      rc stage-drivers "$d"
      say "  -> install at console/Arc: pnputil /add-driver D:\\*.inf /subdirs /install ; then net-enforce. (auto-install needs node session)"
      return 0   # retry after driver stage; if still down next loop, escalates
    elif [ "$osr" != "OSRunning" ]; then
      say "  OS not running ($osr) -> unstick installer / cold-cycle $d"; rc unstick "$d"; rc cold-cycle "$d"; return 0
    else
      say "  NIC link=$link (not up) -> cold-cycle $d (NIC re-init)"; rc cold-cycle "$d"; return 0
    fi
  done; return 0; }

# ---------- PHASE: single mgmt IP (DHCP/IPv6 off) ----------
net_verify(){ ping -n 1 -w 1200 "$N1" >/dev/null 2>&1 && ping -n 1 -w 1200 "$N2" >/dev/null 2>&1; }
net_work(){ rc net-enforce "$N1" "$N1"; rc net-enforce "$N2" "$N2"; }
net_heal(){ net_work; return 0; }

# ---------- PHASE: Arc onboarded (Connected + 4 extensions) ----------
arc_count(){ "$AZ" rest --method get --url "https://management.azure.com/subscriptions/$AZ_SUBSCRIPTION/resourceGroups/$RESOURCE_GROUP/providers/Microsoft.HybridCompute/machines/$1/extensions?api-version=2024-07-10" 2>/dev/null | "$NODE" -e 'try{const o=JSON.parse(require("fs").readFileSync(0,"utf8"));const v=o.value||[];console.log(v.filter(e=>(e.properties||{}).provisioningState==="Succeeded").length)}catch(e){console.log(0)}'; }
arc_status(){ "$AZ" rest --method get --url "https://management.azure.com/subscriptions/$AZ_SUBSCRIPTION/resourceGroups/$RESOURCE_GROUP/providers/Microsoft.HybridCompute/machines/$1?api-version=2024-07-10" 2>/dev/null | "$NODE" -e 'try{console.log((JSON.parse(require("fs").readFileSync(0,"utf8")).properties||{}).status||"absent")}catch(e){console.log("absent")}'; }
arc_verify(){ [ "$(arc_status "$NODE1_NAME")" = Connected ] && [ "$(arc_status "$NODE2_NAME")" = Connected ] && [ "$(arc_count "$NODE1_NAME")" -ge 4 ] && [ "$(arc_count "$NODE2_NAME")" -ge 4 ]; }
arc_work(){ for nm_ip in "$NODE1_NAME $N1" "$NODE2_NAME $N2"; do set -- $nm_ip
    [ "$(arc_status "$1")" = Connected ] && [ "$(arc_count "$1")" -ge 4 ] && continue
    say "onboard $1 ($2)"; rc arc-onboard "$2"; done; }
arc_heal(){ local i="$1"
  say "arc not fully onboarded — extension/cluster sync can lag 20-30 min (lesson #15). Waiting before re-check."
  sleep 300   # patience: let extensions + LCM sync converge
  [ "$i" -ge 3 ] && { say "  still not converged after waits -> a node's bootstrap may be corrupt; consider re-image (lesson #17)."; }
  arc_work; return 0; }

# ---------- PHASE: deployment RBAC + Key Vault permissions ----------
perms_oid(){ "$AZ" ad sp show --id "${ARC_SP_APPID:?}" --query id -o tsv 2>/dev/null; }
perms_verify(){ "$AZ" role assignment list --assignee "$(perms_oid)" --all --query "[?roleDefinitionName=='Azure Stack HCI Administrator']|[0].id" -o tsv 2>/dev/null | grep -q .; }
perms_work(){ rc deploy-perms; say "RBAC propagation wait (4 min)"; sleep 240; }
perms_heal(){ perms_work; return 0; }

# ---------- PHASE: cluster Validate ----------
val_state(){ "$AZ" rest --method get --url "https://management.azure.com/subscriptions/$AZ_SUBSCRIPTION/resourceGroups/$RESOURCE_GROUP/providers/Microsoft.AzureStackHCI/clusters/$CLUSTER_NAME/deploymentSettings/default?api-version=${ARM_API_VERSION:-2026-04-30}" 2>/dev/null | "$NODE" -e 'try{console.log((JSON.parse(require("fs").readFileSync(0,"utf8")).properties||{}).provisioningState||"none")}catch(e){console.log("none")}'; }
val_verify(){ [ "$(val_state)" = Succeeded ]; }
val_work(){ rc ext-sync; }   # ext-sync fires Validate, discovers required ext versions, pins them, re-Validates
val_heal(){ say "validate failed — discover+pin the REQUIRED Arc extension versions (moving target) + refresh EdgeDevice (lesson #18); '[]' or version-mismatch both handled by ext-sync."; rc ext-sync; return 0; }

# ---------- PHASE: hardware validation (Microsoft reqs + node symmetry) — BEFORE firmware ----------
hwv_verify(){ bash "$HERE/lib/hw-validate.sh" >/dev/null 2>&1; }   # exit 0 = all hardware checks pass
hwv_work(){ rc hw-validate --publish; }                            # gather + check + publish Hardware tab
hwv_heal(){ say "HARDWARE mismatch is PHYSICAL (disk/NIC/RAM/TPM/BIOS) — cannot auto-remediate. See hw-validate output + the console Hardware tab; remediate the hardware, then re-run."; return 1; }

PHASES="hwvalidate firmware os net arc perms validate"
[ "${1:-}" = "--from" ] && PHASES="${PHASES#*$2}" && PHASES="$2${PHASES}"
say "=== AUTOPILOT $CLUSTER_NAME : phases [$PHASES] ==="
for p in $PHASES; do
  case $p in
    hwvalidate) attempt hwvalidate 1 hwv_work hwv_verify hwv_heal ;;
    firmware) attempt firmware 2 fw_work  fw_verify  fw_heal ;;
    os)       attempt os-reachable 4 os_work os_verify os_heal ;;
    net)      attempt net-enforce 3 net_work net_verify net_heal ;;
    arc)      attempt arc-onboard 4 arc_work arc_verify arc_heal ;;
    perms)    attempt perms 2 perms_work perms_verify perms_heal ;;
    validate) attempt validate 4 val_work val_verify val_heal ;;
  esac || { say "AUTOPILOT halted at phase $p (needs a human). See $LOG"; exit 2; }
done
say "=== AUTOPILOT: all phases green. Ready to DEPLOY (recover.sh cluster-deploy) ==="
