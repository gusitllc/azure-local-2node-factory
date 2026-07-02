#!/usr/bin/env bash
# ============================================================================
# preflight.sh - PROACTIVE pre-deploy gate. Runs the read-only detections from the failure-mode
# matrix (docs/FAILURE-MODES.md) and reports PASS / WARN / FAIL per check, BEFORE anything destructive.
# Safe to run anytime (no writes). For each FAIL it names the recover.sh helper that fixes it.
# All Redfish/JSON detection lives in lib/redfish.sh (rf_reachable/rf_bios/rf_storage_count/...).
#
#   source config.env && IDRAC_PASS=... ./recover/preflight.sh
# ============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
source "$HERE/config.env" 2>/dev/null || true
source "$HERE/lib/redfish.sh" 2>/dev/null || true
AZ="${AZ:-/c/Program Files/Microsoft SDKs/Azure/CLI2/wbin/az}"; export MSYS_NO_PATHCONV=1
P=0; W=0; F=0
pass(){ echo "  PASS  $*"; P=$((P+1)); }
warn(){ echo "  WARN  $*"; W=$((W+1)); }
fail(){ echo "  FAIL  $*"; F=$((F+1)); }

for V in NODE1 NODE2; do
  eval IP=\$${V}_IDRAC; eval NM=\$${V}_NAME
  [ -z "${IP:-}" ] && continue
  echo "== $NM ($IP) =="
  # reachability
  if [ "$(rf_reachable "$IP")" = yes ]; then pass "iDRAC reachable"; else fail "iDRAC $IP unreachable -> check creds/network"; continue; fi
  # UEFI + Secure Boot + TPM (Azure Local 24H2 requires all)
  bm=$(rf_bios "$IP" BootMode); sb=$(rf_bios "$IP" SecureBoot); tpm=$(rf_bios "$IP" TpmSecurity)
  [ "$bm" = "Uefi" ] && pass "BootMode=Uefi" || fail "BootMode=$bm (need Uefi) -> recover.sh ensure-uefi-secureboot-tpm $IP"
  [ "$sb" = "Enabled" ] && pass "SecureBoot=Enabled" || warn "SecureBoot=$sb (need Enabled) -> ensure-uefi-secureboot-tpm $IP"
  [ "$tpm" = "On" ] && pass "TPM=On" || warn "TpmSecurity=$tpm (need On) -> ensure-uefi-secureboot-tpm $IP"
  # storage: any RAID volumes present = not raw for S2D
  vols=$(rf_storage_count "$IP")
  [ "$vols" != "?" ] && pass "storage controllers seen ($vols)" || warn "could not enumerate storage -> ensure-hba-passthrough $IP"
  # iDRAC time skew (vMedia TLS / Arc token)
  idt=$(rf_idrac_time "$IP")
  echo "  INFO  iDRAC time: $idt (compare to now; >5min skew -> recover.sh check-idrac-time $IP)"
  # LC job queue jammed?
  jobs=$(rf_lc_jobs_active "$IP")
  [ "$jobs" = "0" ] && pass "LC job queue clear" || warn "LC jobs pending/failed: $jobs -> recover.sh clear-lc-jobqueue $IP"
  # vmedia reachable from iDRAC subnet (serve check from deployer side)
  if curl -s -o /dev/null -w '%{http_code}' -r 0-1023 "http://${DEPLOYER_IP:-203.0.113.201}:${HTTP_SERVE_PORT:-8080}/" 2>/dev/null | grep -qE '20|40'; then pass "range HTTP server responding"; else warn "ISO server not up -> recover.sh iso-server"; fi
done

echo "== Azure side =="
if "$AZ" account show >/dev/null 2>&1; then pass "az logged in"; else fail "az not logged in -> az login"; fi
for rp in Microsoft.AzureStackHCI Microsoft.HybridCompute Microsoft.ResourceConnector Microsoft.ExtendedLocation; do
  st=$("$AZ" provider show -n "$rp" --query registrationState -o tsv 2>/dev/null)
  [ "$st" = "Registered" ] && pass "RP $rp Registered" || warn "RP $rp = $st -> az provider register -n $rp"
done
if [ -n "${KEYVAULT_NAME:-}" ]; then
  "$AZ" keyvault secret list --vault-name "$KEYVAULT_NAME" --query "[].name" -o tsv >/dev/null 2>&1 \
    && pass "Key Vault $KEYVAULT_NAME readable (secrets)" || warn "KV $KEYVAULT_NAME not readable -> recover.sh kv-grant $KEYVAULT_NAME $RESOURCE_GROUP"
fi

echo "============================================================"
echo "PREFLIGHT: $P pass, $W warn, $F fail"
[ "$F" -gt 0 ] && { echo "FAIL -> resolve the FAILs (recover.sh) before deploying."; exit 1; } || echo "OK to proceed (review WARNs)."