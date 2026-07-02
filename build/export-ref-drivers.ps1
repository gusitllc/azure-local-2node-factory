param([Parameter(Mandatory=$true)][string]$RefNode,[Parameter(Mandatory=$true)][string]$Pass,[string]$LocalOut='E:\tmp\refdrv')
# Export 3rd-party vendor drivers (NIC/chipset/storage) from a WORKING same-hardware reference node over WinRM,
# pull them to the deployer. Feed the result to build/make-data-iso.ps1 to ship to a fresh node that can't
# see its mgmt NIC yet (in-box driver won't bind to current firmware). Reference-node pattern = drivers always
# match the hardware. Proven on the 2x-t4-fl build (Broadcom NetXtreme-E + Mellanox ConnectX-4 + chipset).
$ErrorActionPreference='Stop'
$c = New-Object System.Management.Automation.PSCredential('Administrator',(ConvertTo-SecureString $Pass -AsPlainText -Force))
$s = New-PSSession -ComputerName $RefNode -Credential $c -Authentication Negotiate
try {
  Invoke-Command -Session $s -ScriptBlock {
    $dst='C:\refdrv'; Remove-Item $dst -Recurse -Force -EA SilentlyContinue; New-Item -ItemType Directory -Force -Path $dst|Out-Null
    foreach($d in (Get-WindowsDriver -Online | Where-Object { $_.ProviderName -match 'Broadcom|Mellanox|NVIDIA|Intel|Dell' -or $_.ClassName -in @('Net','System') })){
      try{ $sub=Join-Path $dst ($d.Driver -replace '\.inf$',''); New-Item -ItemType Directory -Force -Path $sub|Out-Null; pnputil /export-driver $d.Driver $sub *>$null }catch{}
    }
    Remove-Item C:\refdrv.zip -Force -EA SilentlyContinue
    Compress-Archive -Path C:\refdrv\* -DestinationPath C:\refdrv.zip -Force
    (Get-Item C:\refdrv.zip).Length
  } | Out-Null
  Remove-Item "$LocalOut.zip" -Force -EA SilentlyContinue
  Copy-Item -FromSession $s -Path C:\refdrv.zip -Destination "$LocalOut.zip" -Force
  Remove-Item $LocalOut -Recurse -Force -EA SilentlyContinue
  Expand-Archive "$LocalOut.zip" -DestinationPath $LocalOut -Force
  $n=(Get-ChildItem $LocalOut -Recurse -Filter *.inf | Measure-Object).Count
  "exported $n driver packages from $RefNode -> $LocalOut  ($([math]::Round((Get-ChildItem $LocalOut -Recurse -File|Measure-Object Length -Sum).Sum/1MB,1)) MB)"
} finally { Remove-PSSession $s -EA SilentlyContinue }