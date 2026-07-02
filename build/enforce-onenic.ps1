param([Parameter(Mandatory=$true)][string]$Target,[Parameter(Mandatory=$true)][string]$MgmtIp,[Parameter(Mandatory=$true)][string]$Pass,[string]$Gw='198.51.100.99',[string]$Dns='198.51.100.253,198.51.100.254',[string]$NicMatch='Broadcom')
# Enforce ONE mgmt IP over WinRM: IPv6 OFF + DHCP OFF on every adapter, strip every other IPv4 (DHCP leases/APIPA),
# single default route via $Gw on the mgmt NIC. Keeps $MgmtIp so the WinRM session (same /24) survives.
# (Azure Local wants a single clean management IP; multi-homing/APIPA + a 2nd DHCP default route hides the node.)
$ErrorActionPreference='Stop'
$c=New-Object System.Management.Automation.PSCredential('Administrator',(ConvertTo-SecureString $Pass -AsPlainText -Force))
Invoke-Command -ComputerName $Target -Credential $c -Authentication Negotiate -ArgumentList $MgmtIp,$Gw,$Dns,$NicMatch -ScriptBlock {
  param($MgmtIp,$Gw,$Dns,$NicMatch)
  Disable-NetAdapterBinding -Name '*' -ComponentID ms_tcpip6 -EA SilentlyContinue
  $ix=(Get-NetIPAddress -IPAddress $MgmtIp -AddressFamily IPv4 -EA SilentlyContinue).InterfaceIndex
  if(-not $ix){ $ix=(Get-NetAdapter -Physical|?{$_.Status -eq 'Up' -and $_.InterfaceDescription -match $NicMatch}|sort ifIndex|select -First 1).ifIndex }
  foreach($a in Get-NetAdapter -Physical){
    Set-NetIPInterface -InterfaceIndex $a.ifIndex -Dhcp Disabled -EA SilentlyContinue
    Get-NetRoute -InterfaceIndex $a.ifIndex -DestinationPrefix '0.0.0.0/0' -EA SilentlyContinue|Remove-NetRoute -Confirm:$false -EA SilentlyContinue
    Get-NetIPAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -EA SilentlyContinue|?{$_.IPAddress -ne $MgmtIp}|Remove-NetIPAddress -Confirm:$false -EA SilentlyContinue
  }
  if(-not (Get-NetIPAddress -InterfaceIndex $ix -IPAddress $MgmtIp -EA SilentlyContinue)){ New-NetIPAddress -InterfaceIndex $ix -IPAddress $MgmtIp -PrefixLength 24 -DefaultGateway $Gw -EA SilentlyContinue|Out-Null }
  if(-not (Get-NetRoute -DestinationPrefix '0.0.0.0/0' -EA SilentlyContinue)){ New-NetRoute -InterfaceIndex $ix -DestinationPrefix '0.0.0.0/0' -NextHop $Gw -EA SilentlyContinue|Out-Null }
  Set-DnsClientServerAddress -InterfaceIndex $ix -ServerAddresses ($Dns -split ',') -EA SilentlyContinue
  Get-NetConnectionProfile|Set-NetConnectionProfile -NetworkCategory Private -EA SilentlyContinue
  Enable-PSRemoting -Force -SkipNetworkProfileCheck|Out-Null
  [pscustomobject]@{host=$env:COMPUTERNAME;mgmtIfIndex=$ix;ipv4=((Get-NetIPAddress -AddressFamily IPv4|?{$_.IPAddress -notlike '127.*'}).IPAddress -join ',');defRoute=((Get-NetRoute -DestinationPrefix '0.0.0.0/0' -EA SilentlyContinue|select -First 1).NextHop)}
} | Format-List