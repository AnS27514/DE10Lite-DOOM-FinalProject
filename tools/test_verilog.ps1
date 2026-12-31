# test_verilog.ps1 - run the Verilog testbenches in hw\verilog\tb with ModelSim.
#   tools\test_verilog.ps1
# ModelSim cannot work in a non-ASCII path, so the sources are copied to %TEMP%\de10_tb first.
# The JTAG loader is written in Python.  Turn it into Verilog first, in WSL:  python3 tools/gen_tb_verilog.py
param([string]$ModelSimBin = "D:\verilog_hater\modelsim_ase\win32aloem")

$root = Split-Path $PSScriptRoot -Parent
$work = Join-Path $env:TEMP "de10_tb"
New-Item -ItemType Directory -Force $work | Out-Null
# start empty: a module left over from an earlier run would hide a missing file
Remove-Item (Join-Path $work "*.v"), (Join-Path $work "work") -Recurse -Force -ErrorAction SilentlyContinue
Copy-Item (Join-Path $root "hw\verilog\*.v"), (Join-Path $root "hw\verilog\tb\*_tb.v") $work -Force

$generated = Join-Path $root "build\tb\jtag_loader_core.v"
if (-not (Test-Path $generated)) {
    Write-Host "build\tb\jtag_loader_core.v is missing. Run first, in WSL:  python3 tools/gen_tb_verilog.py"
} else {
    if ((Get-Item (Join-Path $root "hw\jtag_loader.py")).LastWriteTime -gt (Get-Item $generated).LastWriteTime) {
        Write-Host "WARNING: hw\jtag_loader.py is newer than the Verilog made from it - run tools/gen_tb_verilog.py again"
    }
    Copy-Item $generated $work -Force
}

Push-Location $work
try {
    & "$ModelSimBin\vlib.exe" work | Out-Null
    & "$ModelSimBin\vlog.exe" -quiet *.v
    if ($LASTEXITCODE -ne 0) { throw "compile failed" }
    $failed = 0
    foreach ($bench in Get-ChildItem (Join-Path $root "hw\verilog\tb\*_tb.v")) {
        $output = & "$ModelSimBin\vsim.exe" -c -quiet "work.$($bench.BaseName)" -do "run -all; quit -f"
        $output | Where-Object { $_ -match "PASS|FAIL|failed|Error" }
        if (-not ($output -match "# PASS")) { $failed++ }
        Write-Host "$($bench.BaseName): $(if ($output -match '# PASS') {'ok'} else {'NOT ok'})"
    }
}
finally { Pop-Location }
exit $failed
