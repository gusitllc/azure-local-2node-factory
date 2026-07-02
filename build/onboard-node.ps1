param([Parameter(Mandatory=$true)][string]$Target,[Parameter(Mandatory=$true)][string]$Pass,[Parameter(Mandatory=$true)][string]$TokenFile,[Parameter(Mandatory=$true)][string]$Sub,[Parameter(Mandatory=$true)][string]$RG,[Parameter(Mandatory=$true)][string]$Tenant,[string]$Region='eastus',[Parameter(Mandatory=$true)][string]$AppId)
# Onboard an Azure Local node to Arc via Az.StackHCI (Invoke-AzStackHciArcInitialization, ArmAccessToken+AccountID = SP token).
# Use on a CLEAN/fresh node (its bootstrap must be pristine, else ArcConfiguration silently skips — see docs lesson #17;
# a node whose bootstrap got corrupted mid-onboard needs a re-image, not a re-run). $TokenFile holds a fresh ARM token.
$ErrorActionPreference='Stop'
$tok=(Get-Content -Raw $TokenFile).Trim()
$c=New-Object System.Management.Automation.PSCredential('Administrator',(ConvertTo-SecureString $Pass -AsPlainText -Force))
Invoke-Command -ComputerName $Target -Credential $c -Authentication Negotiate -ArgumentList $tok,$Sub,$RG,$Tenant,$Region,$AppId -ScriptBlock {
  param($Token,$Sub,$RG,$Tenant,$Region,$AppId)
  # FRESH nodes ship neither module. Invoke-AzStackHciArcInitialization lives in
  # AzSHCI.ARCInstaller — Az.StackHCI 3.0 REMOVED it (verified live 2026-07-01: 3.0.0 has only
  # cluster/update cmdlets). Bootstrap the installer module (idempotent; node internet is
  # guaranteed by node-prep). Param set below is ArmAccessToken+AccountID (SP token flow).
  $ProgressPreference='SilentlyContinue'
  [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
  Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force | Out-Null
  Set-PSRepository -Name PSGallery -InstallationPolicy Trusted
  # Az.StackHCI (gallery 3.x) must NOT be present: it exports *-AzStackHCIRemoteSupport commands
  # that clobber-block the ARCInstaller's INTERNAL EnvironmentChecker install (it doesn't pass
  # -AllowClobber) -> 'Environment Validator failed, so skipping ARC integration' (live 2026-07-01).
  if (Get-Module -ListAvailable Az.StackHCI) { Uninstall-Module Az.StackHCI -AllVersions -Force -ErrorAction SilentlyContinue }
  # pre-install the checker WITH -AllowClobber so the installer's internal call becomes a no-op
  if (-not (Get-Module -ListAvailable AzStackHci.EnvironmentChecker)) {
    Install-Module AzStackHci.EnvironmentChecker -Force -AllowClobber -Scope AllUsers
  }
  if (-not (Get-Module -ListAvailable AzSHCI.ARCInstaller)) {
    Install-Module AzSHCI.ARCInstaller -Force -AllowClobber -Scope AllUsers
  }
  # ARCInstaller assumes Az.Accounts + Az.Resources (Get-AzResourceProvider) — fresh nodes lack
  # Az.Resources and the installer dies AFTER azcmagent install + Azure auth (live 2026-07-01).
  foreach ($m in 'Az.Accounts','Az.Resources') {
    if (-not (Get-Module -ListAvailable $m)) { Install-Module $m -Force -AllowClobber -Scope AllUsers }
  }
  Import-Module AzSHCI.ARCInstaller -ErrorAction Stop
  Invoke-AzStackHciArcInitialization -SubscriptionID $Sub -ResourceGroup $RG -TenantID $Tenant -Region $Region -Cloud 'AzureCloud' -ArmAccessToken $Token -AccountID $AppId -ErrorAction Stop 2>&1
  & 'C:\Program Files\AzureConnectedMachineAgent\azcmagent.exe' show 2>&1 | Select-String 'Resource Name|Agent Status'
} 2>&1