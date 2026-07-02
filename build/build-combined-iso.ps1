param(
  [string]$Src      = 'F:\',
  [Parameter(Mandatory=$true)][string]$Unattend,
  [Parameter(Mandatory=$true)][string]$Out,
  [Parameter(Mandatory=$true)][string]$Vol,
  [string]$Boot     = 'F:\efi\microsoft\boot\efisys_noprompt.bin',
  [string]$DriversDir = '',  # optional: bake vendor drivers into the ISO as \Drivers so node-prep.ps1 installs
                             # them offline at first boot (fresh node whose in-box NIC driver won't bind to fw)
  # Optional: replace sources\boot.wim with a patched WinPE (e.g. boot-wipe0.wim whose winpeshl.ini runs
  # `diskpart clean` on Disk 0 BEFORE setup.exe starts, so the un-clickable "upgrade or clean install?"
  # dialog — triggered when Disk 0 carries an old OS / $Windows.~BT — can never appear). Patch the wim
  # with wimlib-imagex (user-mode, no admin/DISM mount): see stages/18-build-isos.sh WIPE_DISK0_IN_PE.
  [string]$BootWim  = '',
  # Optional: folder of scripts (SetupComplete.cmd, node-prep.ps1, ...) shipped via the media $OEM$
  # mechanism — landed at sources\$OEM$\$$\Setup\Scripts, which setup copies to %WINDIR%\Setup\Scripts.
  # This replaces the old specialize RunSynchronous base64 blob that the 2606 engine rejects
  # ("unattend file is not valid", RunSynchronousCommand Path: Value is invalid).
  [string]$OemScriptsDir = ''
)
$ErrorActionPreference = 'Stop'

# IStream from a file (for the boot image + autounattend)
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;
public static class Shlw {
  [DllImport("shlwapi.dll", CharSet=CharSet.Unicode, ExactSpelling=true)]
  public static extern int SHCreateStreamOnFileEx(string fn, uint grfMode, uint dwAttributes, bool fCreate, IStream pstmTemplate, out IStream ppstm);
}
'@
function Get-IStream([string]$p) {
  $s = $null
  $hr = [Shlw]::SHCreateStreamOnFileEx($p, 0x20, 0x80, $false, $null, [ref]$s)  # READ | SHARE_DENY_WRITE
  if ($hr -ne 0) { throw "SHCreateStreamOnFileEx($p) hr=$hr" }
  $s
}

# chunked IStream -> file writer (fast for multi-GB)
Add-Type -CompilerParameters (New-Object System.CodeDom.Compiler.CompilerParameters -Property @{ CompilerOptions='/unsafe'; WarningLevel=0 }) -TypeDefinition @'
public class ISOWriter {
  public unsafe static void Write(string path, object stream, int blockSize, int totalBlocks) {
    long total = (long)blockSize * (uint)totalBlocks;
    int chunk = blockSize * 1024;                       // ~2 MB per read
    byte[] buf = new byte[chunk];
    int bytes = 0; var ptr = (System.IntPtr)(&bytes);
    var o = System.IO.File.OpenWrite(path);
    var i = stream as System.Runtime.InteropServices.ComTypes.IStream;
    long written = 0;
    while (written < total) {
      int toRead = (int)System.Math.Min((long)chunk, total - written);
      i.Read(buf, toRead, ptr);
      if (bytes <= 0) break;
      o.Write(buf, 0, bytes);
      written += bytes;
    }
    o.Flush(); o.Close();
  }
}
'@

$bo = New-Object -ComObject IMAPI2FS.BootOptions
$bo.AssignBootImage((Get-IStream $Boot))
$bo.Emulation  = 0       # none
$bo.PlatformId = 0xEF    # EFI

$fsi = New-Object -ComObject IMAPI2FS.MsftFileSystemImage
$fsi.FileSystemsToCreate = 4        # UDF only (install.wim 5.72GB > ISO9660 4GB limit)
try { $fsi.UDFRevision = 0x102 } catch {}
$fsi.VolumeName     = $Vol
$fsi.FreeMediaBlocks = 8388608      # ~16 GB headroom
$fsi.BootImageOptions = $bo
Write-Output "[$Vol] adding OS tree from $Src (may take several minutes)..."
$fsi.Root.AddTree($Src, $false)
$fsi.Root.AddFile('autounattend.xml', (Get-IStream $Unattend))
if ($BootWim) {
  Write-Output "[$Vol] replacing sources\boot.wim with patched $BootWim"
  $fsi.Root.Remove('sources\boot.wim')
  $fsi.Root.AddFile('sources\boot.wim', (Get-IStream $BootWim))
}
if ($OemScriptsDir -and (Test-Path $OemScriptsDir)) {
  # stage '$OEM$\$$\Setup\Scripts\<files>' and AddTree it INTO the sources dir item
  # (single-quoted strings keep the $ literal; AddTree(...,$true) creates the '$OEM$' base dir)
  $oemStage = Join-Path $env:TEMP ('isoOem_' + [guid]::NewGuid().ToString('N'))
  $oemDst = Join-Path $oemStage '$OEM$\$$\Setup\Scripts'
  New-Item -ItemType Directory -Force -Path $oemDst | Out-Null
  Copy-Item (Join-Path $OemScriptsDir '*') $oemDst -Recurse -Force
  Write-Output "[$Vol] baking `$OEM`$ scripts -> sources\`$OEM`$\`$`$\Setup\Scripts (from $OemScriptsDir)"
  $srcDir = $fsi.Root.Item('sources')
  $srcDir.AddTree((Join-Path $oemStage '$OEM$'), $true)
  Remove-Item $oemStage -Recurse -Force -ErrorAction SilentlyContinue
}
if ($DriversDir -and (Test-Path $DriversDir)) {
  # stage a temp folder literally named "Drivers" so AddTree(...,includeBase=$true) lands it at \Drivers
  $stage = Join-Path $env:TEMP ('isoDrivers_' + [guid]::NewGuid().ToString('N'))
  $dst = Join-Path $stage 'Drivers'; New-Item -ItemType Directory -Force -Path $dst | Out-Null
  Copy-Item (Join-Path $DriversDir '*') $dst -Recurse -Force
  Write-Output "[$Vol] baking vendor drivers -> \Drivers (from $DriversDir)"
  $fsi.Root.AddTree($dst, $true)   # includeBaseDirectory => creates \Drivers on the ISO
}
Write-Output "[$Vol] creating result image..."
$res = $fsi.CreateResultImage()
if (Test-Path $Out) { Remove-Item $Out -Force }
Write-Output "[$Vol] writing $Out ..."
[ISOWriter]::Write($Out, $res.ImageStream, $res.BlockSize, $res.TotalBlocks)
Write-Output ("[$Vol] DONE: $Out  {0:N0} bytes" -f (Get-Item $Out).Length)