# 一個像素從 SDRAM 到螢幕

## 路徑

1. SDRAM 的畫面區（`fb_base` 起，640×480，RGB565）
2. DMA：不經過 CPU，自己數位址把像素讀出來（系統時脈 50 MHz）
3. DMA 裡的緩衝 FIFO（65,536 bytes，系統時脈）
4. 非同步 FIFO：從 50 MHz 換到 25.2 MHz
5. 時序產生器：產生 hsync、vsync，在看得到的範圍內每一拍從 FIFO 拿一個像素（像素時脈 25.2 MHz）
6. VideoVGAPHY：把顏色和同步訊號送到 VGA 接腳
7. VGA 線 → 螢幕

第 2–5 步是 `hw/soc.py` 的 `add_video_framebuffer` 帶進來的 LiteX 電路，第 6 步是 `VideoVGAPHY`

## 1. 誰負責從 SDRAM 讀畫面

`add_video_framebuffer` 加入的 framebuffer 電路裡的 DMA
它從 `fb_base` 讀到畫面區結尾再回到開頭，一直重複，CPU 只負責寫入

## 2. 中間為什麼需要 FIFO

- 讀 SDRAM 用系統時脈 50 MHz，送螢幕用像素時脈 25.2 MHz，兩個時脈沒有固定關係，訊號不能直接接過去；非同步 FIFO 把像素放在雙時脈記憶體，只有讀寫指標跨時脈（格雷碼加兩級同步器）
- SDRAM 由 CPU 和 DMA 共用，螢幕每一拍都要像素；DMA 裡的緩衝 FIFO 先多讀一些，SDRAM 被 CPU 佔用時仍有像素可送

## 3. 25.2 MHz 的像素時脈從哪裡來

板子的 50 MHz 振盪器經過 FPGA 內建的 PLL `vga_pll`（`hw/soc.py`），乘 63 除 125 得到 25.2 MHz
需要 25.2 MHz 是因為每張畫面連空檔共 800 × 525 拍，每秒 60 張
