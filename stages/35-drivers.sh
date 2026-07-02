#!/usr/bin/env bash
# Stage 17 - MANDATORY vendor-driver baseline (network NICs + chipset) BEFORE clustering.
# The generic Azure Local ISO installs Microsoft in-box NIC/chipset drivers (Mellanox ConnectX-4 ~2015,
# Broadcom NetXtreme-E ~2016, generic Intel chipset) which do NOT meet the S2D/RDMA support matrix.
# This stage injects the validated VENDOR drivers, then reboots + verifies. NON-NEGOTIABLE pre-cluster gate.
#
# PRIMARY method (set REFERENCE_NODE): export the 3rd-party Net+System drivers from a SAME-HARDWARE node
#   (e.g. an existing avd0X R640 that already runs the vendor drivers) and inject them. Clean + repeatable.
# FALLBACK (no reference node): Dell DSU with the online catalog (downloads.dell.com). DSU auto-matches the
#   R640 and installs Broadcom + Mellanox WinOF-2 + Intel chipset. Set DSU_URL to a reachable DSU EXE.
#
# Run: source config.env && REFERENCE_NODE=198.51.100.210 OS_ADMIN_PASS=... ./stages/17-drivers.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"; source "$HERE/config.env" 2>/dev/null || true
: "${OS_ADMIN_PASS:?set OS_ADMIN_PASS}" "${NODE1_HOST_IP:?}" "${NODE2_HOST_IP:?}"
TARGETS="${TARGETS:-$NODE1_HOST_IP,$NODE2_HOST_IP}"
REF_PASS="${REFERENCE_PASS:-$OS_ADMIN_PASS}"

verify() {  # show NIC + chipset driver providers on the targets
  powershell -NoProfile -ExecutionPolicy Bypass -Command "
    \$c=New-Object System.Management.Automation.PSCredential('Administrator',(ConvertTo-SecureString '$OS_ADMIN_PASS' -AsPlainText -Force));
    foreach(\$ip in ('$TARGETS' -split ',')){ Write-Output ('-- '+\$ip+' --');
      try{ Invoke-Command -ComputerName \$ip -Credential \$c -Authentication Negotiate -ScriptBlock {
        Get-NetAdapter -Physical | Where-Object {\$_.InterfaceDescription -match 'Broadcom|Mellanox|ConnectX|NetXtreme'} | ForEach-Object { '{0,-40} {1,-12} {2}' -f \$_.InterfaceDescription,\$_.DriverProvider,\$_.DriverVersion }
        \$sysv=(Get-CimInstance Win32_PnPSignedDriver | ? {\$_.DeviceClass -eq 'SYSTEM' -and \$_.DriverProviderName -ne 'Microsoft'}).Count
        'chipset/system vendor-driver count: '+\$sysv
      } 2>&1 }catch{ 'ERR '+\$_.Exception.Message } }
  " 2>&1 | tr -d '\r'
}

echo "== Stage 17: vendor NIC + chipset drivers (targets: $TARGETS) =="
echo "-- BEFORE --"; verify

if [ -n "${REFERENCE_NODE:-}" ]; then
  echo "+ injecting from reference node $REFERENCE_NODE (same-hardware export)"
  TGT_ARR="$(printf '%s' "$TARGETS")"
  powershell -NoProfile -ExecutionPolicy Bypass -File "$HEREW/lib/install-vendor-drivers.ps1" \
    -ReferenceNode "$REFERENCE_NODE" -TargetNodes $TGT_ARR -AdminPass "$OS_ADMIN_PASS" -RefPass "$REF_PASS" 2>&1 | tr -d '\r'
elif [ -n "${DSU_URL:-}" ]; then
  echo "+ no REFERENCE_NODE; using Dell DSU fallback ($DSU_URL)"
  powershell -NoProfile -ExecutionPolicy Bypass -Command "
    \$c=New-Object System.Management.Automation.PSCredential('Administrator',(ConvertTo-SecureString '$OS_ADMIN_PASS' -AsPlainText -Force));
    foreach(\$ip in ('$TARGETS' -split ',')){ Invoke-Command -ComputerName \$ip -Credential \$c -Authentication Negotiate -ScriptBlock {
      param(\$u); [Net.ServicePointManager]::SecurityProtocol='Tls12'; Invoke-WebRequest -Uri \$u -OutFile C:\dsu.exe -UseBasicParsing;
      Start-Process C:\dsu.exe -ArgumentList '/silent' -Wait;
      & 'C:\Program Files\Dell\DELL EMC System Update\DSU.exe' --apply-upgrades --non-interactive --update-type=DR 2>&1 | Out-String
    } -ArgumentList '$DSU_URL' }" 2>&1 | tr -d '\r'
else
  echo "REFUSING: set REFERENCE_NODE (a same-hardware R640 with vendor drivers, e.g. an avd0X node) OR DSU_URL."
  echo "Network NIC + chipset vendor drivers are MANDATORY before clustering (S2D/RDMA support matrix)."
  exit 3
fi

echo "+ rebooting targets to load vendor drivers"
powershell -NoProfile -ExecutionPolicy Bypass -Command "
  \$c=New-Object System.Management.Automation.PSCredential('Administrator',(ConvertTo-SecureString '$OS_ADMIN_PASS' -AsPlainText -Force));
  foreach(\$ip in ('$TARGETS' -split ',')){ try{ Restart-Computer -ComputerName \$ip -Credential \$c -Force -ErrorAction SilentlyContinue }catch{} }" 2>&1 | tr -d '\r'
echo "  rebooting ~3-5 min/node (R640 POST). Re-run with VERIFY_ONLY=1 after, or proceed once back up."
[ "${VERIFY_ONLY:-}" = "1" ] && { echo "-- AFTER --"; verify; }
echo "Stage 17 done. NEXT: stage 40 (Arc) -> stage 50 (cluster) once drivers verified vendor."
