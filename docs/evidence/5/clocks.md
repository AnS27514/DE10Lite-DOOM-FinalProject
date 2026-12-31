# 5 號：時脈與時序驗證

本版新增檢查的時脈為 `altera_reserved_tck`，來自 6 號的 JTAG 載入器（`hw/jtag_loader.py`）。

## 時脈與 slack

| 時脈 | 頻率 | 用途 | Setup（ns） | Hold（ns） |
|---|---|---|---:|---:|
| `clk50` | 50 MHz | 板上時脈輸入 | 18.992 | 0.427 |
| `sys_pll` `clk[0]` | 50 MHz | CPU、系統匯流排 | 4.815 | 0.272 |
| `sys_pll` `clk[1]` | 50 MHz，相移 90° | SDRAM 時脈來源 | – | – |
| `sdram_clk_pin` | 50 MHz | SDRAM 接腳 | 2.242 | 13.772 |
| `vga_pll` `clk[0]` | 25.2 MHz | VGA 像素時脈 | 29.566 | 0.342 |
| `altera_reserved_tck` | 10 MHz | JTAG 載入器 | 46.762 | 0.245 |

- 數值取自 Slow 1200mV 85C 模型，完整報告見 [summary.txt](summary.txt)
- 三種時序模型的最小 slack：0.096 ns（`altera_reserved_tck` hold，Fast 1200mV 0C）
- 系統時脈 Fmax：76.93 MHz
- 未設定時序限制的接腳：0

## JTAG 時序限制

```tcl
create_clock -name altera_reserved_tck -period 100 [get_ports {altera_reserved_tck}]
set_clock_groups -asynchronous -group {altera_reserved_tck} -group {*sys_pll|*clk[0]}
```

- TCK 由 USB-Blaster 提供，與 `sys_pll` 不同步，因此設為 asynchronous
- USB-Blaster 的 TCK 約 6 MHz，以 10 MHz 檢查可保留餘裕

`hw/quartus_report.tcl` 的對應檢查，數量不符時編譯腳本會回傳錯誤：

```tcl
expect_clocks "JTAG TCK (loader)"        {altera_reserved_tck} 1
expect_clocks "all clocks (no strays)"   {*}                  6
```

## PLL 設定

- 系統與 VGA 使用不同的 PLL。共用時只能得到 50.2 MHz 與 25.1 MHz，分開後為 50 MHz 與 25.2 MHz
- SDRAM 時脈相移 90°（5 ns），讓位址與資料在取樣前保持穩定

## 重現方式

環境為 Quartus Prime 18.1 Lite，在 PowerShell 的 repo 根目錄執行：

```powershell
powershell -ExecutionPolicy Bypass -File hw\build_quartus.ps1 -Quartus "<Quartus 安裝路徑>\quartus\bin64"
```
