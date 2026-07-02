# Inject VENDOR drivers (network NICs + chipset) onto freshly-installed Azure Local nodes.
# MANDATORY pre-cluster step: the generic Azure Local ISO ships Microsoft in-box NIC/chipset drivers
# (Mellanox ConnectX-4 ~2015, Broadcom NetXtreme-E ~2016) that do NOT meet the S2D/RDMA support matrix.
# Source of truth: a SAME-HARDWARE reference node (e.g. an existing avd0X R640) already carrying the
# validated vendor drivers; we export its 3rd-party Net+System(chipset) drivers and inject them.
# Fallback when no reference node is reachable: Dell DSU with the online catalog (see stage 17 notes).
# Usage: install-vendor-drivers.ps1 -ReferenceNode <ip> -TargetNodes a,b -AdminPass <pw> [-RefPass <pw>]
param(
  [Parameter(Mandatory=$true)][string]$ReferenceNode,
  [Parameter(Mandatory=$true)][string[]]$TargetNodes,
  [Parameter(Mandatory=$true)][string]$AdminPass,
  [string]$RefPass = $AdminPass,
  [string]$AdminUser = 'Administrator',
  [string[]]$Classes = @('Net','System')
)
$ErrorActionPreference='Stop'
function newcred($u,$p){ New-Object System.Management.Automation.PSCredential($u,(ConvertTo-SecureString $p -AsPlainText -Force)) }
$refCred = newcred $AdminUser $RefPass
$tgtCred = newcred $AdminUser $AdminPass
$stage = Join-Path $env:TEMP ("vendor-drv-"+([guid]::NewGuid().ToString('N').Substring(0,8)))
New-Item -ItemType Directory -Force -Path $stage | Out-Null

Write-Output ("== export vendor ("+($Classes -join '+')+") drivers from reference "+$ReferenceNode+" ==")
$rs = New-PSSession -ComputerName $ReferenceNode -Credential $refCred -Authentication Negotiate
try {
  $info = Invoke-Command -Session $rs -ScriptBlock {
    param($classes)
    $d="C:\drv-export"; Remove-Item $d -Recurse -Force -ErrorAction SilentlyContinue; New-Item -ItemType Directory -Force -Path $d | Out-Null
    Export-WindowsDriver -Online -Destination $d -ErrorAction SilentlyContinue | Out-Null
    $infs = Get-ChildItem $d -Recurse -Filter *.inf
    ("exported "+$infs.Count+" inf total")
  } -ArgumentList (,$Classes)
  Write-Output ("  reference: "+$info)
  Copy-Item -FromSession $rs -Path 'C:\drv-export\*' -Destination $stage -Recurse -Force
} finally { Remove-PSSession $rs }
$infCount = (Get-ChildItem $stage -Recurse -Filter *.inf -ErrorAction SilentlyContinue).Count
Write-Output ("  staged "+$infCount+" inf locally")
if($infCount -lt 1){ Write-Output "NO DRIVERS EXPORTED - aborting"; exit 2 }

foreach($t in $TargetNodes){
  Write-Output ("== inject drivers on target "+$t+" ==")
  $ts = New-PSSession -ComputerName $t -Credential $tgtCred -Authentication Negotiate
  try {
    Invoke-Command -Session $ts -ScriptBlock { Remove-Item 'C:\drv-inject' -Recurse -Force -ErrorAction SilentlyContinue; New-Item -ItemType Directory -Force -Path 'C:\drv-inject' | Out-Null }
    Copy-Item -ToSession $ts -Path (Join-Path $stage '*') -Destination 'C:\drv-inject' -Recurse -Force
    $res = Invoke-Command -Session $ts -ScriptBlock {
      $out = & pnputil.exe /add-driver C:\drv-inject\*.inf /install /subdirs 2>&1 | Out-String
      $added = ([regex]::Matches($out,'Published Name|installed')).Count
      [pscustomobject]@{ Host=$env:COMPUTERNAME; Refs=$added }
    }
    Write-Output ("  "+$res.Host+": pnputil published refs="+$res.Refs)
  } finally { Remove-PSSession $ts }
}
Write-Output "DONE. Reboot each target, then verify NIC/chipset DriverProvider is not Microsoft."
