param([Parameter(Mandatory=$true)][string]$Src,[Parameter(Mandatory=$true)][string]$Out,[string]$Label='DRIVERS')
# Build a small DATA ISO from a folder via native IMAPI2 (no ADK needed). Used to ship vendor drivers
# to a node over iDRAC virtual media (mount, then pnputil at console / via Arc Run Command).
# Proven path for the chicken-and-egg "fresh OS can't see the mgmt NIC until its vendor driver is installed".
$ErrorActionPreference='Stop'
Add-Type -CompilerParameters (New-Object System.CodeDom.Compiler.CompilerParameters -Property @{ CompilerOptions='/unsafe'; WarningLevel=0 }) -TypeDefinition @'
public class ISOWriter {
  public unsafe static void Write(string path, object stream, int blockSize, int totalBlocks) {
    long total = (long)blockSize * (uint)totalBlocks;
    int chunk = blockSize * 1024; byte[] buf = new byte[chunk];
    int bytes = 0; var ptr = (System.IntPtr)(&bytes);
    var o = System.IO.File.OpenWrite(path);
    var i = stream as System.Runtime.InteropServices.ComTypes.IStream;
    long written = 0;
    while (written < total) {
      int toRead = (int)System.Math.Min((long)chunk, total - written);
      i.Read(buf, toRead, ptr);
      if (bytes <= 0) break;
      o.Write(buf, 0, bytes); written += bytes;
    }
    o.Flush(); o.Close();
  }
}
'@
$fsi = New-Object -ComObject IMAPI2FS.MsftFileSystemImage
$fsi.FileSystemsToCreate = 3   # ISO9660 + Joliet
$fsi.VolumeName = $Label
$fsi.Root.AddTree($Src, $false)
$res = $fsi.CreateResultImage()
if (Test-Path $Out) { Remove-Item $Out -Force }
[ISOWriter]::Write($Out, $res.ImageStream, $res.BlockSize, $res.TotalBlocks)
"ISO: $Out  $([math]::Round((Get-Item $Out).Length/1MB,2)) MB  label=$Label"