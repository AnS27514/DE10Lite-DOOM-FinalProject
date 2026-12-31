#!/usr/bin/env python3
"""IndexedVideo: 320x200 8-bit indexed VRAM + 256-entry palette + 2x2 scan-out.

Shared by hw/soc.py --sim and --board (the VGA PHY is the only difference).  Replaces the SDRAM framebuffer
(LiteDRAM DMA + 64 KiB FIFO + RGB565 converter): the CPU writes 8-bit palette indices into an on-chip dual-port RAM and the
VGA scan-out reads that RAM directly, so video no longer uses SDRAM bandwidth.

CPU side (Wishbone slave `bus`, sys clock, one 128 KiB uncached region at vram_base, see config/memmap.json):
    vram_base + 0x00000 .. 0x0F9FF   VRAM, 64000 bytes, 320x200 row-major, byte/halfword/word read and write.
                                     Writes are acknowledged in the same cycle (zero wait states), reads take one wait state.
                                     Addresses 0xFA00..0xFFFF of the 64 KiB window: writes ignored, reads undefined.
    vram_base + 0x10000 + 4*i        palette entry i (0..255), word write, bits 11:0 = R[11:8] G[7:4] B[3:0] (4 bits/channel).
                                     Palette reads return 0 (the port is used by the scan-out).
CSR (module name "video"):
    video_vblank       1 bit   1 while the scan-out is in the vertical blanking (45 of 525 lines)
    video_frame_count  32 bit  +1 on every entry into vblank (60 Hz)
    video_vtg_*        LiteX VideoTimingGenerator registers (reset values = 640x480@60 timings)

Scan-out: 640x480@60 from the LiteX VideoTimingGenerator; the 320x200 source is shown 2x2 as 640x400, rows 40..439 of the
frame, with 40 black lines above and below (the same layout as sw/port/de10_video.c).  Each pixel passes the palette; the
4-bit channel value v is output as the 8-bit value (v<<4)|v on `source` (the board's 4-bit VGA pads take the high nibble).

Clock domains: `bus`, CSRs: sys.  Scan-out: `clock_domain` (vga on the board).  The only crossings are the dual-clock RAM
ports (VRAM, palette) and the vblank bit (MultiReg), all inside the asynchronous sys/vga clock group of the SDC.
"""
from migen import *
from migen.genlib.cdc import MultiReg

from litex.gen import *
from litex.soc.interconnect import stream, wishbone
from litex.soc.interconnect.csr import CSRStatus
from litex.soc.cores.video import VideoTimingGenerator, video_data_layout

SOURCE_WIDTH, SOURCE_HEIGHT = 320, 200
VRAM_BYTES = SOURCE_WIDTH * SOURCE_HEIGHT           # 64000
VRAM_WORDS = VRAM_BYTES // 4         # 16000
TOP_BORDER = 40                            # black lines above/below (480 - 2*200) / 2


class IndexedVideo(LiteXModule):
    def __init__(self, timings="640x480@60Hz", clock_domain="vga"):
        assert timings == "640x480@60Hz"
        self.bus = bus = wishbone.Interface(data_width=32)
        self.source = source = stream.Endpoint(video_data_layout)
        self.vblank = CSRStatus(description="1 while the video scan-out is in vertical blanking.")
        self.frame_count = CSRStatus(32, description="Incremented on every entry into vertical blanking.")
        self.vtg = vtg = ClockDomainsRenamer(clock_domain)(VideoTimingGenerator(default_video_timings=timings))

        # # #

        # VRAM: two altsyncram instances (true dual port, 16 bit wide each, byte enables on port A) = 64000 bytes in M9K.
        # Port A (sys): CPU read/write.  Port B (clock_domain): scan-out read.  Written as an explicit megafunction because
        # inference from Verilog cannot express a true dual-port RAM (Quartus duplicated the array into a single-port RAM for
        # the CPU read plus a simple dual-port RAM for the scan-out = 128 M9K), and the M9K only supports true dual port up
        # to 18 bit width (hence 2 x 16 bit).  Simulation: sim/litex/rtl/altsyncram_sim.v (same ports and timing).
        class VramPortSignals:
            pass
        cpu_port, scan_port = VramPortSignals(), VramPortSignals()
        cpu_port.adr, cpu_port.dat_w, cpu_port.dat_r, cpu_port.we = Signal(14), Signal(32), Signal(32), Signal(4)
        scan_port.adr, scan_port.dat_r = Signal(14), Signal(32)
        for lane in range(2):
            low_bit, high_bit = 16 * lane, 16 * lane + 16
            self.specials += Instance("altsyncram",
                p_OPERATION_MODE="BIDIR_DUAL_PORT",
                p_WIDTH_A=16, p_WIDTHAD_A=14, p_NUMWORDS_A=VRAM_WORDS,
                p_WIDTH_B=16, p_WIDTHAD_B=14, p_NUMWORDS_B=VRAM_WORDS,
                p_WIDTH_BYTEENA_A=2, p_BYTE_SIZE=8,
                p_OUTDATA_REG_A="UNREGISTERED", p_OUTDATA_REG_B="UNREGISTERED",
                p_ADDRESS_REG_B="CLOCK1", p_INDATA_REG_B="CLOCK1", p_WRCONTROL_WRADDRESS_REG_B="CLOCK1",
                p_RAM_BLOCK_TYPE="M9K", p_INTENDED_DEVICE_FAMILY="MAX 10", p_LPM_TYPE="altsyncram",
                p_POWER_UP_UNINITIALIZED="FALSE", p_READ_DURING_WRITE_MODE_MIXED_PORTS="DONT_CARE",
                i_clock0=ClockSignal("sys"), i_clock1=ClockSignal(clock_domain),
                i_address_a=cpu_port.adr, i_byteena_a=cpu_port.we[2 * lane:2 * lane + 2], i_data_a=cpu_port.dat_w[low_bit:high_bit],
                i_wren_a=cpu_port.we[2 * lane] | cpu_port.we[2 * lane + 1], o_q_a=cpu_port.dat_r[low_bit:high_bit],
                i_address_b=scan_port.adr, i_data_b=Constant(0, 16), i_wren_b=Constant(0, 1), o_q_b=scan_port.dat_r[low_bit:high_bit])
        palette = Memory(12, 256)
        palette_cpu_port = palette.get_port(write_capable=True)                           # sys: CPU
        palette_scan_port = palette.get_port(clock_domain=clock_domain)                    # video: scan-out
        self.specials += palette, palette_cpu_port, palette_scan_port

        # ---- CPU side (sys) -------------------------------------------------------------------------
        palette_select = Signal()
        in_vram_range = Signal()
        access = Signal()
        write_access = Signal()
        read_ack = Signal()
        palette_select_delayed = Signal()
        self.comb += [
            palette_select.eq(bus.adr[14]),                      # byte address bit 16
            in_vram_range.eq(bus.adr[:14] < VRAM_WORDS),
            access.eq(bus.cyc & bus.stb),
            write_access.eq(access & bus.we),
            cpu_port.adr.eq(bus.adr[:14]),
            cpu_port.dat_w.eq(bus.dat_w),
            cpu_port.we.eq(Mux(write_access & ~palette_select & in_vram_range, bus.sel, 0)),
            palette_cpu_port.adr.eq(bus.adr[:8]),
            palette_cpu_port.dat_w.eq(bus.dat_w[:12]),
            palette_cpu_port.we.eq(write_access & palette_select),
            bus.ack.eq(write_access | read_ack),
            bus.dat_r.eq(Mux(palette_select_delayed, 0, cpu_port.dat_r)),
        ]
        self.sync += [
            read_ack.eq(access & ~bus.we & ~read_ack),
            palette_select_delayed.eq(palette_select),
        ]

        # ---- scan-out (video clock) -----------------------------------------------------------------
        sync = getattr(self.sync, clock_domain)
        timing = vtg.source
        self.comb += timing.ready.eq(1)
        # VideoTimingGenerator: de is high for hcount 1..640 and vcount 1..480, so x = hcount-1, y = vcount-1.
        screen_x = Signal(10)
        y_in_picture = Signal(12)
        in_picture = Signal()
        source_row = Signal(8)
        row_start_word = Signal(14)
        scan_address = Signal(14)
        self.comb += [
            screen_x.eq(timing.hcount - 1),
            y_in_picture.eq(timing.vcount - (TOP_BORDER + 1)),
            in_picture.eq(timing.de & (timing.vcount >= TOP_BORDER + 1) & (timing.vcount <= TOP_BORDER + 2 * SOURCE_HEIGHT)),
            source_row.eq(y_in_picture[1:9]),
            row_start_word.eq((source_row << 6) + (source_row << 4)),       # srow * 80 words per source row
            scan_address.eq(row_start_word + screen_x[3:10]),
            scan_port.adr.eq(Mux(in_picture, scan_address, 0)),
        ]
        # stage 1: VRAM data valid; select the byte and read the palette
        in_picture_stage1 = Signal()
        byte_select_stage1 = Signal(2)
        data_enable_stage1, hsync_stage1, vsync_stage1 = Signal(), Signal(), Signal()
        color_index = Signal(8)
        sync += [in_picture_stage1.eq(in_picture), byte_select_stage1.eq(screen_x[1:3]), data_enable_stage1.eq(timing.de), hsync_stage1.eq(timing.hsync), vsync_stage1.eq(timing.vsync)]
        self.comb += [
            Case(byte_select_stage1, {
                0: color_index.eq(scan_port.dat_r[0:8]),
                1: color_index.eq(scan_port.dat_r[8:16]),
                2: color_index.eq(scan_port.dat_r[16:24]),
                3: color_index.eq(scan_port.dat_r[24:32]),
            }),
            palette_scan_port.adr.eq(color_index),
        ]
        # stage 2: palette data valid
        in_picture_stage2 = Signal()
        sync += [in_picture_stage2.eq(in_picture_stage1), source.de.eq(data_enable_stage1), source.hsync.eq(hsync_stage1), source.vsync.eq(vsync_stage1)]
        self.comb += [
            source.valid.eq(1),
            source.r.eq(Mux(in_picture_stage2, Cat(palette_scan_port.dat_r[8:12], palette_scan_port.dat_r[8:12]), 0)),
            source.g.eq(Mux(in_picture_stage2, Cat(palette_scan_port.dat_r[4:8], palette_scan_port.dat_r[4:8]), 0)),
            source.b.eq(Mux(in_picture_stage2, Cat(palette_scan_port.dat_r[0:4], palette_scan_port.dat_r[0:4]), 0)),
        ]
        # The data path above is combinational from the RAM output registers; hsync/vsync/de are registered with the
        # same latency (stage 2), so all signals of `source` are aligned.

        # ---- status (vga -> sys) --------------------------------------------------------------------
        vblank_vga = Signal()
        vblank_sys = Signal()
        vblank_sys_delayed = Signal()
        vblank_count = Signal(32)
        sync += vblank_vga.eq((timing.vcount == 0) | (timing.vcount > 2 * TOP_BORDER + 2 * SOURCE_HEIGHT))   # lines 481..524 and 0 = 45 lines
        self.specials += MultiReg(vblank_vga, vblank_sys)
        self.sync += [
            vblank_sys_delayed.eq(vblank_sys),
            If(vblank_sys & ~vblank_sys_delayed, vblank_count.eq(vblank_count + 1)),
        ]
        self.comb += [
            self.vblank.status.eq(vblank_sys),
            self.frame_count.status.eq(vblank_count),
        ]
