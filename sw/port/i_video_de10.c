/* i_video_de10.c - firmware replacement of third_party/doomgeneric/i_video.c (indexed video).
 *
 * The VGA scan-out reads an on-chip 320x200 8-bit VRAM and a 256 x 12-bit palette (hw/indexed_video.py), so DOOM's 8-bit
 * frame buffer is shown as is: no RGB565 conversion, no SDRAM framebuffer, no L2 flush.  The L1 PC build keeps the upstream
 * i_video.c.  Mode (compile time, DE10_VIDEO_MODE):
 *   DE10_VIDEO_DIRECT  I_VideoBuffer = VRAM (DOOM draws into the memory that is being scanned out; tearing possible)
 *   DE10_VIDEO_COPY    I_VideoBuffer in SDRAM; I_FinishUpdate waits for vblank and copies 64000 bytes (32-bit stores) to VRAM
 * Palette: I_SetPalette writes the 256 12-bit entries (R,G,B >> 4, after gamma) once per palette change.
 * `de10_palette_rgb` holds the same palette as 768 R,G,B bytes for the L2/L3 frame-dump frame info block (sw/fw/de10_fw.h).
 * The frame boundary event (ctrl_scratch) is written by DG_DrawFrame() in fw_main.c, called at the end of I_FinishUpdate.
 */
#include <stdint.h>
#include <string.h>

#include "doomtype.h"
#include "doomgeneric.h"
#include "i_video.h"
#include "i_system.h"
#include "z_zone.h"
#include "tables.h"
#include "../fw/de10_fw.h"
#include "de10_video.h"

#define DE10_VIDEO_DIRECT 1
#define DE10_VIDEO_COPY   2
#ifndef DE10_VIDEO_MODE
#define DE10_VIDEO_MODE DE10_VIDEO_DIRECT
#endif

boolean palette_changed;
struct color colors[256];
uint8_t de10_palette_rgb[768];

byte *I_VideoBuffer = NULL;
boolean screensaver_mode = false;
boolean screenvisible;
float mouse_acceleration = 2.0;
int mouse_threshold = 10;
int usegamma = 0;
int fb_scaling = 1;
int usemouse = 0;

void I_GetEvent(void);
void I_InitInput(void);

#define VRAM_WORDS (DE10_SOURCE_WIDTH * DE10_SOURCE_HEIGHT / 4)

uint32_t de10_wait_cycles, de10_copy_cycles;       /* last frame, for the timing ring in fw_main.c */

#if DE10_VIDEO_MODE == DE10_VIDEO_COPY
static uint32_t cycles_now(void)
{
    REG32(CSR_TIMER0_UPTIME_LATCH) = 1;
    return REG32(CSR_TIMER0_UPTIME_CYCLES_LO);
}
#endif

void I_InitGraphics(void)
{
#if DE10_VIDEO_MODE == DE10_VIDEO_DIRECT
    I_VideoBuffer = (byte *)(uintptr_t)VRAM_BASE;
#else
    I_VideoBuffer = (byte *)Z_Malloc(SCREENWIDTH * SCREENHEIGHT, PU_STATIC, NULL);
#endif
    DG_ScreenBuffer = (pixel_t *)I_VideoBuffer;     /* the index buffer seen by the L2 / L3 frame dumps */
    screenvisible = true;
    I_InitInput();
}

void I_ShutdownGraphics(void)
{
#if DE10_VIDEO_MODE == DE10_VIDEO_COPY
    Z_Free(I_VideoBuffer);
#endif
}

void I_StartFrame(void) {}
void I_StartTic(void) { I_GetEvent(); }
void I_UpdateNoBlit(void) {}

void I_FinishUpdate(void)
{
#if DE10_VIDEO_MODE == DE10_VIDEO_COPY
    {
        const uint32_t *s = (const uint32_t *)I_VideoBuffer;
        volatile uint32_t *d = (volatile uint32_t *)(uintptr_t)VRAM_BASE;
        uint32_t i, t0, t1;
        t0 = cycles_now();
        while (!REG32(CSR_VIDEO_VBLANK)) { }            /* the copy (~10x faster than the beam) stays ahead of the scan-out */
        t1 = cycles_now();
        for (i = 0; i < VRAM_WORDS; i += 8) {
            uint32_t a0 = s[i], a1 = s[i + 1], a2 = s[i + 2], a3 = s[i + 3];
            uint32_t a4 = s[i + 4], a5 = s[i + 5], a6 = s[i + 6], a7 = s[i + 7];
            d[i] = a0; d[i + 1] = a1; d[i + 2] = a2; d[i + 3] = a3;
            d[i + 4] = a4; d[i + 5] = a5; d[i + 6] = a6; d[i + 7] = a7;
        }
        de10_wait_cycles = t1 - t0;
        de10_copy_cycles = cycles_now() - t1;
    }
#endif
    DG_DrawFrame();
}

void I_ReadScreen(byte *destination)
{
    memcpy(destination, I_VideoBuffer, SCREENWIDTH * SCREENHEIGHT);
}

void I_SetPalette(byte *palette)
{
    volatile uint32_t *palette_registers = (volatile uint32_t *)(uintptr_t)PALETTE_BASE;
    int i;
    for (i = 0; i < 256; ++i) {
        uint32_t r, g, b;
        colors[i].a = 0;
        colors[i].r = (uint8_t)(r = gammatable[usegamma][*palette++]);
        colors[i].g = (uint8_t)(g = gammatable[usegamma][*palette++]);
        colors[i].b = (uint8_t)(b = gammatable[usegamma][*palette++]);
        palette_registers[i] = ((r >> 4) << 8) | ((g >> 4) << 4) | (b >> 4);
    }
    de10_palette_from_doom(colors, de10_palette_rgb);
    palette_changed = true;
}

int I_GetPaletteIndex(int r, int g, int b)
{
    int best = 0, best_diff = 0x7fffffff, i;
    for (i = 0; i < 256; ++i) {
        int dr = r - colors[i].r, dg = g - colors[i].g, db = b - colors[i].b;
        int diff = dr * dr + dg * dg + db * db;
        if (diff < best_diff) { best = i; best_diff = diff; }
        if (diff == 0) break;
    }
    return best;
}

void I_BeginRead(void) {}
void I_EndRead(void) {}
void I_SetWindowTitle(char *title) { DG_SetWindowTitle(title); }
void I_GraphicsCheckCommandLine(void) {}
void I_SetGrabMouseCallback(grabmouse_callback_t func) { (void)func; }
void I_EnableLoadingDisk(void) {}
void I_BindVideoVariables(void) {}
void I_DisplayFPSDots(boolean dots_on) { (void)dots_on; }
void I_CheckIsScreensaver(void) {}
