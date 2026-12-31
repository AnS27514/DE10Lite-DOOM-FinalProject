# testbench 說明

testbench 是只在模擬裡跑的 Verilog。它扮演模組外面的世界：給輸入、看輸出、自己判斷對不對。
它不會燒進 FPGA，所以可以用 `#10` 延遲、`$display` 這些合成不出電路的寫法。

## 怎麼跑

`jtag_loader` 和 `indexed_video` 是用 Python 寫的，要先轉成 Verilog（在 WSL，啟用 LiteX 環境後）：

```bash
python3 tools/gen_tb_verilog.py
```

接著在 Windows PowerShell 跑全部 testbench，約 1 分半：

```powershell
powershell -ExecutionPolicy Bypass -File tools\test_verilog.ps1
```

ModelSim 不在預設位置時，加上 `-ModelSimBin <你的 win32aloem 資料夾>`。
每個 testbench 印出 `ok` 就是通過；沒通過會先印 `FAIL` 加上哪一步、拿到什麼、應該是什麼。

## 每個 testbench 檢查什麼

| testbench | 被測模組 | 檢查內容 | 負責 |
|---|---|---|---|
| `video_scanout_tb` | 畫面掃出 | 寫滿整張畫面後錄一張，307,200 個像素逐一比對（放大 2 倍、上下黑邊）；每條線與每張的時脈數、同步脈衝寬度、vblank、幀計數 | 2 號 |
| `video_cpu_tb` | 畫面的 CPU 端 | 寫入再讀回、只改一個像素、最後一個位址、寫調色盤不會改到畫面、超出範圍的寫入被忽略 | 3 號 |
| `jtag_loader_tb` | JTAG 載入器 | 寫 4 個字到記憶體再讀回、字數與 CRC32、三種錯誤旗標（沒要就讀、匯流排錯誤、佇列滿） | 6 號 |
| `hex_status_display_tb` | 七段顯示器 | 四種顯示、自動偵測載入中、重置 | 7 號 |
| `dot_matrix_scan_tb` | 點矩陣掃描 | 連續兩張畫面逐週期比對列與行的輸出、換列時的空白、掃到一半重置 | 7 號 |
| `pin_synchronizer_tb` | 輸入同步器 | 輸入晚兩個時脈才出現；兩個時脈之間的短脈衝看不到 | 7 號 |

## 一個 testbench 的組成

以 `pin_synchronizer_tb.v` 最短，建議從它讀起。

1. **訊號**：模組的輸入宣告成 `reg`（testbench 要改它），輸出宣告成 `wire`（只能看）。
2. **接上被測模組**：通常取名 `dut`（device under test）。
3. **時脈**：`always #10 clk = ~clk;` 是每 10 ns 翻一次，週期 20 ns，也就是 50 MHz。
4. **操作步驟**：`initial` 區塊裡依序給輸入。在時脈的負緣改輸入，模組在正緣取樣，兩者才不會搶在同一刻。
5. **檢查**：用 `!==` 比較，輸出是未知值 `x` 時也會算錯（`!=` 不會）。
6. **結束**：沒有錯誤印 `PASS`，然後 `$finish`。跑得久的另外放一個逾時，電路卡住時才不會永遠跑下去。

重複的動作寫成 `task`，例如「對匯流排寫一次」，主流程就能照步驟讀下來。

## 看波形

先跑過一次上面的腳本，再開 ModelSim，在下方命令列輸入（以載入器為例）：

```tcl
cd $env(TEMP)/de10_tb
vsim -L altera_mf_ver work.jtag_loader_tb
add wave sim:/jtag_loader_tb/*
onfinish stop
run -all
```

`onfinish stop` 讓模擬結束時停住而不是關掉視窗。
