# test_verilog.ps1 - run the Verilog testbenches in hw\verilog\tb with ModelSim.
#   tools\test_verilog.ps1
# ModelSim cannot work in a non-ASCII path, so the sources are copied to %TEMP%\de10_tb first.
# Some modules are written in Python.  Turn them into Verilog first, in WSL:  python3 tools/gen_tb_verilog.py
param([string]$ModelSimBin = "D:\verilog_hater\modelsim_ase\win32aloem")

$root = Split-Path $PSScriptRoot -Parent
$work = Join-Path $env:TEMP "de10_tb"
New-Item -ItemType Directory -Force $work | Out-Null
# start empty: a module left over from an earlier run would hide a missing file
Remove-Item (Join-Path $work "*.v"), (Join-Path $work "work") -Recurse -Force -ErrorAction SilentlyContinue
Copy-Item (Join-Path $root "hw\verilog\*.v"), (Join-Path $root "hw\verilog\tb\*_tb.v") $work -Force

$generated = Join-Path $root "build\tb"
foreach ($pair in @(@("indexed_video", "indexed_video"), @("jtag_loader", "jtag_loader_core"))) {
    $source = Join-Path $root "hw\$($pair[0]).py"
    $output = Join-Path $generated "$($pair[1]).v"
    if (-not (Test-Path $output)) {
        Write-Host "build\tb\$($pair[1]).v is missing. Run first, in WSL:  python3 tools/gen_tb_verilog.py"
    } elseif ((Get-Item $source).LastWriteTime -gt (Get-Item $output).LastWriteTime) {
        Write-Host "WARNING: hw\$($pair[0]).py is newer than build\tb\$($pair[1]).v - run tools/gen_tb_verilog.py again"
    }
}
if (Test-Path $generated) { Copy-Item (Join-Path $generated "*") $work -Force }

Push-Location $work
try {
    & "$ModelSimBin\vlib.exe" work | Out-Null
    & "$ModelSimBin\vlog.exe" -quiet *.v
    if ($LASTEXITCODE -ne 0) { throw "compile failed" }
    $failed = 0
    foreach ($bench in Get-ChildItem (Join-Path $root "hw\verilog\tb\*_tb.v")) {
        $output = & "$ModelSimBin\vsim.exe" -c -quiet -L altera_mf_ver "work.$($bench.BaseName)" -do "run -all; quit -f"
        $output | Where-Object { $_ -match "PASS|FAIL|failed|Error" }
        if (-not ($output -match "# PASS")) { $failed++ }
        Write-Host "$($bench.BaseName): $(if ($output -match '# PASS') {'ok'} else {'NOT ok'})"
    }
}
finally { Pop-Location }
exit $failed
