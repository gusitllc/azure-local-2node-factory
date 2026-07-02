#!/usr/bin/env bash
# Stage 32 - normalise physical NIC names to the intent names the deploymentSettings expect.
# HARD-WON (2026-07-01): a fresh install names adapters NIC1/NIC2 (Broadcom rNDC) + "SLOT 1 Port 1/2"
# (Mellanox) — but the hostNetwork intents reference Port1,Port2 (Compute_Management) + Port3,Port4
# (Storage), and NOTHING in the deploy renames adapters (the old cluster's nodes were renamed
# out-of-band). Validate fails on missing adapters without this stage.
#
# Mapping (idempotent, safe: Rename-NetAdapter changes neither IP nor driver binding):
#   MGMT match (default Broadcom), by ifIndex order  -> Port1, Port2
#   STORAGE match (default Mellanox|ConnectX), by PHYSICAL name order ("SLOT x Port n") -> Port3, Port4
#   (physical-slot order keeps the cross-cabled pairs consistent across both nodes)
# The iDRAC USB "Remote NDIS" adapter is never touched.
#
# Run: source config.env && ./stages/32-nic-names.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"; source "$HERE/config.env" 2>/dev/null || true
: "${NODE1_HOST_IP:?}" "${NODE2_HOST_IP:?}" "${OS_ADMIN_PASS:?}"
MGMT_MATCH="${MGMT_NIC_MATCH:-Broadcom}"
STOR_MATCH="${STORAGE_NIC_MATCH:-Mellanox|ConnectX}"
TMPDIR_POSIX="${TMP:-/e/tmp}"
TMPDIR_WIN="$(echo "$TMPDIR_POSIX" | sed -E 's#^/([a-zA-Z])/#\1:/#')"

cat > "$TMPDIR_POSIX/_nicnames.ps1" <<PS
\$ErrorActionPreference='Stop'
\$pw=ConvertTo-SecureString \$env:OSPW -AsPlainText -Force
\$cred=New-Object System.Management.Automation.PSCredential('Administrator',\$pw)
foreach(\$n in (\$env:TARGETS -split ',')){
  try{
    Invoke-Command -ComputerName \$n -Credential \$cred -Authentication Negotiate -ScriptBlock {
      \$out=@()
      \$mgmt = Get-NetAdapter -Physical | Where-Object { \$_.InterfaceDescription -match '$MGMT_MATCH' } | Sort-Object ifIndex
      \$stor = Get-NetAdapter -Physical | Where-Object { \$_.InterfaceDescription -match '$STOR_MATCH' } | Sort-Object Name
      \$plan = @{}
      for(\$i=0;\$i -lt \$mgmt.Count -and \$i -lt 2;\$i++){ \$plan[\$mgmt[\$i].Name] = "Port\$(\$i+1)" }
      for(\$i=0;\$i -lt \$stor.Count -and \$i -lt 2;\$i++){ \$plan[\$stor[\$i].Name] = "Port\$(\$i+3)" }
      foreach(\$k in @(\$plan.Keys)){
        if(\$k -eq \$plan[\$k]){ \$out += "\$(\$env:COMPUTERNAME): \$k already correct" }
        else { Rename-NetAdapter -Name \$k -NewName \$plan[\$k]; \$out += "\$(\$env:COMPUTERNAME): \$k -> \$(\$plan[\$k])" }
      }
      \$out += (Get-NetAdapter -Physical | Sort-Object Name | ForEach-Object { "\$(\$env:COMPUTERNAME) FINAL: \$(\$_.Name) | \$(\$_.Status)" })
      \$out
    } -ErrorAction Stop
  } catch { "\$n RENAME-FAIL: \$(\$_.Exception.Message)" }
}
PS
echo "== Stage 32: normalise NIC names -> Port1..Port4 (mgmt='$MGMT_MATCH' storage='$STOR_MATCH') =="
TARGETS="$NODE1_HOST_IP,$NODE2_HOST_IP" OSPW="$OS_ADMIN_PASS" \
  powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$TMPDIR_WIN/_nicnames.ps1" 2>&1 | tr -d '\r'
echo "Done. Intents reference Port1,Port2 (mgmt) + Port3,Port4 (storage) — verify FINAL lines above."
