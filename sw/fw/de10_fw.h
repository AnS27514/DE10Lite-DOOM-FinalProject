/* de10_fw.h - firmware <-> ISA simulator / litex_sim protocol (L2 and later).
 *
 * ctrl_scratch (CSR_CTRL_SCRATCH_BASE, one 32-bit write):
 *   value < DE10_FW_EXIT_BASE            frame boundary: value = frame number N (Nth DG_DrawFrame, 1-based)
 *   DE10_FW_EXIT_BASE | code (code<256)  firmware finished: exit status = code (0 = success)
 * Frame info block (4 words at FW_BASE + 0x10, inside the first 0x20 bytes reserved by crt0.S).
 * The firmware fills it before it writes ctrl_scratch for the frame:
 *   [0] magic  DE10_FW_FRAME_INFO_MAGIC
 *   [1] address of the 320x200 8-bit index buffer (I_VideoBuffer: VRAM in DIRECT mode, SDRAM buffer in COPY mode)
 *   [2] address of the 768-byte R,G,B palette used for this frame (de10_palette_rgb, set by I_SetPalette)
 *   [3] DOOM gametic at the time of the frame
 */
#ifndef DE10_FW_H
#define DE10_FW_H

#include <stdint.h>
#include "memmap.h"

/* Status word on the seven-segment displays (CSR_INPUT_HEX_STATUS, hw/verilog/hex_status_display.v). */
#define DE10_STATUS_RUNNING     2u
#define DE10_STATUS_ERROR       3u

#define DE10_FW_EXIT_BASE       0xD0E00000u
#define DE10_FW_FRAME_INFO_MAGIC   0x4D303144u    /* "D10M" little endian */
#define DE10_FW_FRAME_INFO_ADDR    (FW_BASE + 0x10u)

/* Frame snapshot for tools/mirror.py (SDRAM above the console log).  The host writes 1 to word 0; after the next frame the
 * firmware has copied the 320x200 index buffer to +16 and writes 2. */
#define DE10_FW_MIRROR_ADDR       (WAD_BASE + WAD_MAX + 0x8000u)

/* Per-frame timing ring (diagnosis): word 0 = frames recorded, then PERF_N entries of
 * { uptime cycles at frame end (low 32), vblank wait cycles, VRAM copy cycles }. */
#define DE10_FW_PERF_ADDR       (WAD_BASE + WAD_MAX + 0x20000u)
#define DE10_FW_PERF_ENTRIES          6000u

/* System clock: single definition is "sys_clk_hz" in config/memmap.json (-> SYS_CLK_HZ in memmap.h). */
#ifndef DE10_SYS_CLK_HZ
#define DE10_SYS_CLK_HZ ((uint32_t)SYS_CLK_HZ)
#endif

/* CSR register addresses (CSR_*) come from memmap.h, generated from config/memmap.json (LiteX csr.json). */
#define REG32(address) (*(volatile uint32_t *)(uintptr_t)(address))

static inline void de10_fw_exit(uint32_t code) __attribute__((noreturn));
static inline void de10_fw_exit(uint32_t code)
{
    if (code) REG32(CSR_INPUT_HEX_STATUS) = DE10_STATUS_ERROR;
    REG32(CSR_CTRL_SCRATCH) = DE10_FW_EXIT_BASE | (code & 0xffu);
    for (;;) { }
}

#endif
