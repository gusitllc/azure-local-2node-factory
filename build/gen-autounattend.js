// Generate per-node autounattend.xml for hands-off Azure Local install.
// SELF-HEALING node prep: SetupComplete drops node-prep.ps1 + a boot scheduled task (AzlNodePrep) that re-runs
// EVERY boot until the node is reachable (drops a .done marker once it can reach the gateway). node-prep:
//   installs vendor drivers from any \Drivers (baked into the ISO) -> binds ONE mgmt IP on the NIC matched BY
//   VENDOR DESCRIPTION (not highest-speed, not DHCP) -> DHCP+IPv6 off all -> time/NTP -> WinRM/RDP/ICMP.
// So even if the NIC driver needs a reboot to bind, the next boot finishes it -- no console, no remote network.
// Source backslash-safe (BS/CRLF consts). Usage: OS_ADMIN_PASS=.. node build/gen-autounattend.js [outRoot]
const fs = require('fs');
const BS = String.fromCharCode(92);
const CRLF = String.fromCharCode(13, 10);
const OUT_ROOT = process.argv[2] || 'E:/apps/iso';
const PW   = process.env.OS_ADMIN_PASS; if (!PW) { console.error('ERROR: set OS_ADMIN_PASS in env (the install-time local Administrator password)'); process.exit(1); }
const GW   = process.env.GATEWAY || '198.51.100.99';
const MASK = 24;
const DNS  = process.env.DNS || '198.51.100.253,198.51.100.254';
const MGMT_NIC_MATCH = process.env.MGMT_NIC_MATCH || 'Broadcom';
// NTP: Azure Local's Environment Checker runs an NTP check; nodes must have accurate time before Arc
// onboarding (token auth) + AD/Kerberos join + cert validation, or deployment fails. Point at the
// internal time server(s) (usually the AD DCs). w32tm manualpeerlist wants "ip,0x8 ip,0x8".
const TIME = (process.env.TIME_SERVER || '198.51.100.253,198.51.100.254').split(',').map(s => s.trim() + ',0x8').join(' ');
// NODES: override via NODES_JSON env (e.g. add-node: a single node) — else the 2-node default.
const NODES = process.env.NODES_JSON
  ? JSON.parse(process.env.NODES_JSON)
  : [ { name: 'node1', ip: '198.51.100.41' }, { name: 'node2', ip: '198.51.100.40' } ];

const wsman = (sub) => 'WSMan:' + BS + 'localhost' + BS + 'Service' + BS + sub;
const scriptsDir  = 'C:' + BS + 'Windows' + BS + 'Setup' + BS + 'Scripts';
const scriptsFile = scriptsDir + BS + 'SetupComplete.cmd';
const tsKey = 'HKLM' + BS + 'System' + BS + 'CurrentControlSet' + BS + 'Control' + BS + 'Terminal Server';

// node-prep.ps1 — the self-healing per-node prep. Runs as SYSTEM from SetupComplete AND from a boot
// scheduled task that re-fires EVERY boot until it succeeds (drops a .done marker when it can reach the
// gateway). Idempotent. This is why "one way or another it works": if the mgmt-NIC vendor driver needs a
// reboot to bind, the next boot's run finishes the job — no console, no remote network required.
const nodePrepFile = scriptsDir + BS + 'node-prep.ps1';
const doneFile = 'C:' + BS + 'Windows' + BS + 'Temp' + BS + 'node-prep.done';
const tsRegPath = 'HKLM' + BS + 'System' + BS + 'CurrentControlSet' + BS + 'Control' + BS + 'Terminal Server';
function nodePrepPs(ip) {
  return [
    "$ErrorActionPreference='SilentlyContinue'",
    "$done='" + doneFile + "'; if(Test-Path $done){ exit 0 }",
    "Start-Transcript -Path 'C:" + BS + "Windows" + BS + "Temp" + BS + "node-prep.log' -Append | Out-Null",
    "'=== node-prep '+(Get-Date)+' ==='",
    "# 1) install vendor drivers from ANY \\Drivers folder (baked install media or C:\\Drivers) — idempotent",
    "foreach($v in (Get-Volume | ? {$_.DriveLetter})){ $d=($v.DriveLetter+':" + BS + "Drivers'); if(Test-Path $d){ pnputil /add-driver ($d+'" + BS + "*.inf') /subdirs /install } }",
    "if(Test-Path 'C:" + BS + "Drivers'){ pnputil /add-driver 'C:" + BS + "Drivers" + BS + "*.inf' /subdirs /install }",
    "pnputil /scan-devices | Out-Null; Start-Sleep 5",
    "# 2) IPv6 OFF + DHCP OFF on every adapter",
    "Disable-NetAdapterBinding -Name '*' -ComponentID ms_tcpip6",
    "Get-NetAdapter -Physical | %{ Set-NetIPInterface -InterfaceIndex $_.ifIndex -Dhcp Disabled }",
    "# 3) mgmt NIC by vendor description -> ONE static IP, single default route",
    "$n=Get-NetAdapter -Physical | ? {$_.Status -eq 'Up' -and $_.InterfaceDescription -match '" + MGMT_NIC_MATCH + "' -and $_.InterfaceDescription -notmatch '#'} | sort ifIndex | select -First 1",
    "if(-not $n){ $n=Get-NetAdapter -Physical | ? {$_.Status -eq 'Up' -and $_.InterfaceDescription -match '" + MGMT_NIC_MATCH + "'} | sort ifIndex | select -First 1 }",
    "if($n){ $ix=$n.ifIndex",
    "  Get-NetAdapter -Physical | %{ Get-NetRoute -InterfaceIndex $_.ifIndex -DestinationPrefix '0.0.0.0/0' | Remove-NetRoute -Confirm:$false; if($_.ifIndex -ne $ix){ Get-NetIPAddress -InterfaceIndex $_.ifIndex -AddressFamily IPv4 | Remove-NetIPAddress -Confirm:$false } }",
    "  Get-NetIPAddress -InterfaceIndex $ix -AddressFamily IPv4 | ? {$_.IPAddress -ne '" + ip + "'} | Remove-NetIPAddress -Confirm:$false",
    "  if(-not (Get-NetIPAddress -InterfaceIndex $ix -IPAddress '" + ip + "')){ New-NetIPAddress -InterfaceIndex $ix -IPAddress '" + ip + "' -PrefixLength " + MASK + " -DefaultGateway " + GW + " }",
    "  Set-DnsClientServerAddress -InterfaceIndex $ix -ServerAddresses " + DNS,
    "  Get-NetConnectionProfile | Set-NetConnectionProfile -NetworkCategory Private }",
    "# 4) time to internal NTP (Azure Local NTP gate)",
    "w32tm /config /manualpeerlist:'" + TIME + "' /syncfromflags:manual /reliable:no /update; Restart-Service w32time; w32tm /resync /rediscover",
    "# 5) WinRM + RDP + ICMP + firewall",
    "Enable-PSRemoting -Force -SkipNetworkProfileCheck",
    "Set-Item " + wsman('Auth' + BS + 'Basic') + " $true; Set-Item " + wsman('AllowUnencrypted') + " $true",
    "netsh advfirewall firewall add rule name=WinRM-5985 dir=in action=allow protocol=TCP localport=5985",
    "netsh advfirewall firewall add rule name=RDP-3389 dir=in action=allow protocol=TCP localport=3389",
    "netsh advfirewall firewall add rule name=ICMP-Echo dir=in action=allow protocol=icmpv4:8,any",
    "reg add '" + tsRegPath + "' /v fDenyTSConnections /t REG_DWORD /d 0 /f; netsh advfirewall set allprofiles state on",
    "# 6) success marker when the gateway is reachable (stops the boot task re-running)",
    "if(Test-Connection " + GW + " -Count 2 -Quiet){ New-Item $done -Force | Out-Null; '=== node-prep DONE (gateway reachable) ===' }",
    "Stop-Transcript | Out-Null"
  ].join(CRLF);
}
// SetupComplete.cmd is now TINY: node-prep.ps1 arrives NEXT TO IT via the media $OEM$ folder
// (sources\$OEM$\$$\Setup\Scripts -> %WINDIR%\Setup\Scripts, copied by setup itself). HARD-WON
// (2026-07-01): the previous design base64-packed BOTH scripts into a specialize RunSynchronous
// <Path> one-liner (tens of KB). The 2603 engine tolerated it; the 2606 engine VALIDATES the
// unattend schema and rejects it — "The provided unattend file is not valid, hrResult=0x80220005,
// RunSynchronousCommand/[Order=1]/Path: Value is invalid" — failing specialize on every install
// ("The computer restarted unexpectedly..."). $OEM$ is the documented mechanism; no size limits.
function setupCompleteCmd() {
  return [
    '@echo off',
    // register a boot task that re-runs node-prep EVERY startup until it succeeds (self-healing on the node)
    'schtasks /create /tn AzlNodePrep /tr "powershell -NoProfile -ExecutionPolicy Bypass -File ' + nodePrepFile + '" /sc onstart /ru SYSTEM /rl HIGHEST /f',
    // run it once now (end of setup, as SYSTEM)
    'powershell -NoProfile -ExecutionPolicy Bypass -File ' + nodePrepFile,
    'exit /b 0', ''
  ].join(CRLF);
}

const tpl = (name, ip) => {
  return `<?xml version="1.0" encoding="utf-8"?>
<unattend xmlns="urn:schemas-microsoft-com:unattend">
  <settings pass="windowsPE">
    <component name="Microsoft-Windows-International-Core-WinPE" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <SetupUILanguage><UILanguage>en-US</UILanguage></SetupUILanguage>
      <InputLocale>en-US</InputLocale><SystemLocale>en-US</SystemLocale><UILanguage>en-US</UILanguage><UserLocale>en-US</UserLocale>
    </component>
    <component name="Microsoft-Windows-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <DiskConfiguration>
        <Disk wcm:action="add" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
          <DiskID>0</DiskID><WillWipeDisk>true</WillWipeDisk>
          <CreatePartitions>
            <CreatePartition wcm:action="add"><Order>1</Order><Type>EFI</Type><Size>500</Size></CreatePartition>
            <CreatePartition wcm:action="add"><Order>2</Order><Type>MSR</Type><Size>128</Size></CreatePartition>
            <CreatePartition wcm:action="add"><Order>3</Order><Type>Primary</Type><Extend>true</Extend></CreatePartition>
          </CreatePartitions>
          <ModifyPartitions>
            <ModifyPartition wcm:action="add"><Order>1</Order><PartitionID>1</PartitionID><Format>FAT32</Format><Label>System</Label></ModifyPartition>
            <ModifyPartition wcm:action="add"><Order>2</Order><PartitionID>2</PartitionID></ModifyPartition>
            <ModifyPartition wcm:action="add"><Order>3</Order><PartitionID>3</PartitionID><Format>NTFS</Format><Label>OS</Label><Letter>C</Letter></ModifyPartition>
          </ModifyPartitions>
        </Disk>
      </DiskConfiguration>
      <ImageInstall><OSImage><InstallTo><DiskID>0</DiskID><PartitionID>3</PartitionID></InstallTo></OSImage></ImageInstall>
      <UserData><AcceptEula>true</AcceptEula><FullName>Admin</FullName><Organization>GusIT</Organization></UserData>
    </component>
  </settings>
  <settings pass="specialize">
    <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <ComputerName>${name}</ComputerName>
    </component>
  </settings>
  <settings pass="oobeSystem">
    <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <OOBE><HideEULAPage>true</HideEULAPage><HideLocalAccountScreen>true</HideLocalAccountScreen><HideOnlineAccountScreens>true</HideOnlineAccountScreens><ProtectYourPC>3</ProtectYourPC><SkipMachineOOBE>true</SkipMachineOOBE><SkipUserOOBE>true</SkipUserOOBE></OOBE>
      <UserAccounts><AdministratorPassword><Value>${PW}</Value><PlainText>true</PlainText></AdministratorPassword></UserAccounts>
    </component>
  </settings>
</unattend>
`;
};

for (const n of NODES) {
  const dir = OUT_ROOT + '/unattend-' + n.name;
  fs.mkdirSync(dir, { recursive: true });
  fs.writeFileSync(dir + '/autounattend.xml', tpl(n.name, n.ip), 'utf8');
  // $OEM$ payload: real files, shipped on the media at sources\$OEM$\$$\Setup\Scripts and copied by
  // setup itself into C:\Windows\Setup\Scripts — replaces the RunSynchronous base64 blob 2606 rejects.
  const oem = dir + '/OEM';
  fs.mkdirSync(oem, { recursive: true });
  fs.writeFileSync(oem + '/SetupComplete.cmd', setupCompleteCmd(), 'utf8');
  fs.writeFileSync(oem + '/node-prep.ps1', nodePrepPs(n.ip), 'utf8');
  console.log('wrote ' + dir + '/autounattend.xml + OEM/{SetupComplete.cmd,node-prep.ps1}  (' + n.name + ' -> ' + n.ip + ', mgmt-NIC=' + MGMT_NIC_MATCH + ')');
}
