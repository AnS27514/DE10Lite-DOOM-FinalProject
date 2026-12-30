# l5_load.ps1 - load firmware and WAD into the DE10-Lite SDRAM through the Virtual-JTAG loader (L5 bring-up).
#
#   tools\l5_load.ps1                         load build\l2\det_demo.bin + wad\doom1.wad, then send BOOT_GO
#   tools\l5_load.ps1 -DryRun                 no board: Tcl device model under quartus_sh (also the syntax/logic check)
#   tools\l5_load.ps1 -Status                 print the loader STATUS only
#   tools\l5_load.ps1 -Dump 0x40000000,16     read 16 words through JTAG
#   tools\l5_load.ps1 -NoHandshake -NoGo      write the images only (no BIOS cooperation needed)
#
# Needs only Quartus 18.1 Lite (quartus_stp / quartus_sh) and the USB-Blaster driver.  Close Quartus Programmer first.
# The addresses come from config\memmap.json (fw_base, wad_base, csr.ctrl_scratch): single source of truth.
# Quartus cannot open non-ASCII paths, so the Tcl script and the images are staged in %TEMP%\l5_load.
[CmdletBinding()]
param(
    [string]$Fw = "",
    [string]$Wad = "",
    [string]$QuartusBin = "D:\verilog_hater\quartus\bin64",
    [string]$Hardware = "",
    [switch]$DryRun,
    [switch]$Status,
    [switch]$NoHandshake,
    [switch]$NoGo,
    [switch]$CorruptTest,
    [string[]]$Dump = @(),
    [int]$ChunkWords = 1024,
    [int]$ReadyTimeout = 120
)
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$mm = Get-Content -Raw -Encoding UTF8 (Join-Path $root "config\memmap.json") | ConvertFrom-Json
if (-not $Fw)  { $Fw  = Join-Path $root "build\l2\det_demo.bin" }
if (-not $Wad) { $Wad = Join-Path $root "wad\doom1.wad" }

$exe = if ($DryRun) { "quartus_sh.exe" } else { "quartus_stp.exe" }
$exePath = Join-Path $QuartusBin $exe
if (-not (Test-Path $exePath)) { throw "not found: $exePath (use -QuartusBin)" }

$stage = Join-Path $env:TEMP "l5_load"
New-Item -ItemType Directory -Force $stage | Out-Null
Copy-Item (Join-Path $PSScriptRoot "l5_load.tcl") (Join-Path $stage "l5_load.tcl") -Force

$targs = @("--chunk-words", $ChunkWords, "--ready-timeout", $ReadyTimeout, "--scratch", $mm.csr.ctrl_scratch)
if ($Hardware)    { $targs += @("--hardware", $Hardware) }
if ($DryRun)      { $targs += "--dry-run" }
if ($CorruptTest) { $targs += "--dry-run-corrupt" }
if ($NoHandshake) { $targs += "--no-handshake" }
if ($Status)      { $targs += "--status" }
if ($Dump.Count -ge 2) { $targs += @("--dump", $Dump[0], $Dump[1]) }

if (-not $Status -and $Dump.Count -eq 0) {
    $have = (Test-Path $Fw) -and (Test-Path $Wad)
    if ($DryRun -and -not $have) {
        Write-Host "l5_load.ps1: images missing, dry-run uses generated test images"
        $targs += "--selftest"
    } else {
        foreach ($p in @(@($Fw, $mm.fw_base), @($Wad, $mm.wad_base))) {
            if (-not (Test-Path $p[0])) { throw "image not found: $($p[0])" }
            $dst = Join-Path $stage (Split-Path -Leaf $p[0])
            if ($p[1] -eq $mm.wad_base) {
                # The firmware expects [u32 little-endian length][WAD bytes] at wad_base (tools\mkimage.py).
                $bytes = [IO.File]::ReadAllBytes((Resolve-Path $p[0]).Path)
                [IO.File]::WriteAllBytes($dst, [byte[]]([BitConverter]::GetBytes([uint32]$bytes.Length) + $bytes))
            } else {
                Copy-Item $p[0] $dst -Force
            }
            $targs += @("--load", $dst, $p[1])
        }
    }
    if (-not $NoGo) { $targs += "--go" }
}

Write-Host "l5_load.ps1: $exe -t l5_load.tcl $($targs -join ' ')"
$sw = [Diagnostics.Stopwatch]::StartNew()
Push-Location $stage
try { & $exePath -t "l5_load.tcl" @targs; $code = $LASTEXITCODE } finally { Pop-Location }
Write-Host ("l5_load.ps1: exit {0}, {1:N1} s" -f $code, $sw.Elapsed.TotalSeconds)
exit $code
