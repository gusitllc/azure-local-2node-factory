#!/usr/bin/env bash
# Stage 40 — Arc-onboard both nodes (Azure Local 23H2 prerequisite for cluster deploy).
# Runs the Arc initialization ON each node via WinRM using the install-time admin creds.
# Run: source config.env && NODE1_HOST_IP=.. NODE2_HOST_IP=.. OS_ADMIN_USER=Administrator ./stages/40-arc-register.sh
set -euo pipefail
: "${NODE1_HOST_IP:?}" "${NODE2_HOST_IP:?}" "${ARC_SP_APPID:?}" "${ARC_SP_SECRET:?}" "${ARC_TENANT:?}"
: "${AZ_SUBSCRIPTION:?}" "${RESOURCE_GROUP:?}" "${LOCATION:?}"
: "${OS_ADMIN_USER:=Administrator}" "${OS_ADMIN_PASS:?set OS_ADMIN_PASS (install-time local admin)}"

# The Arc init script that runs on each node (Azure Local arc onboarding).
read -r -d '' PS <<'PSEOF' || true
param($Sub,$Rg,$Loc,$App,$Sec,$Tenant)
$ErrorActionPreference='Stop'
Install-Module Az.StackHCI -Force -AllowClobber -Scope AllUsers
$ss = ConvertTo-SecureString $Sec -AsPlainText -Force
Invoke-AzStackHciArcInitialization -SubscriptionID $Sub -ResourceGroup $Rg -Region $Loc `
  -TenantID $Tenant -ServicePrincipalId $App -ServicePrincipalSecret $ss -Cloud AzureCloud
Write-Output "ARC_OK $env:COMPUTERNAME"
PSEOF

onboard() { # onboard <host-ip>
  local ip="$1"
  echo "== Arc onboard $ip =="
  powershell.exe -NoProfile -Command "
    \$sec=ConvertTo-SecureString '$OS_ADMIN_PASS' -AsPlainText -Force
    \$cred=New-Object System.Management.Automation.PSCredential('$OS_ADMIN_USER',\$sec)
    try { Set-Item WSMan:\localhost\Client\TrustedHosts -Value '$ip' -Force -Concatenate } catch {}
    Invoke-Command -ComputerName '$ip' -Credential \$cred -Authentication Negotiate -ScriptBlock {
      $PS
    } -ArgumentList '$AZ_SUBSCRIPTION','$RESOURCE_GROUP','$LOCATION','$ARC_SP_APPID','$ARC_SP_SECRET','$ARC_TENANT'
  " 2>&1 | tr -d '\r'
}
onboard "$NODE1_HOST_IP"
onboard "$NODE2_HOST_IP"

echo "Verifying both nodes are Arc-connected..."
az connectedmachine list -g "$RESOURCE_GROUP" --query "[?status=='Connected'].name" -o tsv 2>/dev/null | sed 's/^/  connected: /'
echo "When both nodes show Connected, proceed to stage 50 (cluster deploy)."
