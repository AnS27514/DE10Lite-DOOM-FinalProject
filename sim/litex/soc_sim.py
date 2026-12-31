#!/usr/bin/env python3
"""L3 simulation entry: the DE10-Lite DOOM SoC on litex_sim (Verilator).

Called through `hw/soc.py --sim` (sim/litex/run_sim.sh, soc_l3.py).  This file only adapts litex_sim so that the
simulated SoC matches the board SoC in hw/soc.py; the design itself (video, inputs, memmap) comes from hw/.
Teammates: read hw/soc.py for the design; this file is simulation plumbing (member 8 reads what each patch changes).
  1) sys_clk = config/memmap.json sys_clk_hz instead of litex_sim's fixed 1 MHz
  2) video = hw/indexed_video.py instead of litex_sim's SDRAM framebuffer
  3) after generation, csr addresses are written back to config/memmap.json
  4) separate "vga" pixel clock domain, as on the board
  5) SDRAM model timings computed at the real sys_clk
"""
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, os.path.join(ROOT, "hw"))

from soc import (SYS_CLK_FREQ, VIDEO_TIMINGS, CPU_TYPE, CPU_VARIANT, SDRAM_MODULE,  # noqa: E402
                 load_memmap, sync_memmap, add_indexed_video, add_board_input)


def run_sim(args):
    memmap = load_memmap()
    sim_clk = SYS_CLK_FREQ
    out_dir = None
    legacy = False
    passthrough_args = []
    remaining_args = iter(args)
    for arg in remaining_args:
        if arg == "--sim-clk-freq":
            sim_clk = float(next(remaining_args))
        elif arg == "--legacy-fidelity":  # old L3 model: pixel clock = sys_clk, SDRAM timings for 100 MHz
            legacy = True
        elif arg == "--ram-init":  # litex_sim forbids --ram-init with SDRAM: map to --sdram-init
            passthrough_args += ["--sdram-init", next(remaining_args)]
        else:
            passthrough_args.append(arg)
    if "--output-dir" in passthrough_args:
        out_dir = passthrough_args[passthrough_args.index("--output-dir") + 1]

    import litex.tools.litex_sim as litex_sim
    from types import SimpleNamespace

    # 1) sys_clk_freq: litex_sim hard-codes 1 MHz; use the real 50 MHz so that SDRAM/timer/uptime
    #    and DOOM timing match the board.
    orig_core = litex_sim.SoCCore

    def core_init(self, platform, clk_freq=None, **kw):
        return orig_core.__init__(self, platform, clk_freq=int(sim_clk), **kw)

    litex_sim.SoCCore = SimpleNamespace(__init__=core_init)

    orig_clocker = litex_sim.SimConfig.add_clocker

    def add_clocker(self, name, freq_hz=None, **kw):
        # Verilator needs a whole, even number of ps per half period: 75 MHz (13333 ps) becomes 13332 ps (+0.01 %).
        sys_period_ps = int(1e12 // int(sim_clk))
        sys_period_ps -= sys_period_ps % 4
        r = orig_clocker(self, name, freq_hz=int(1e12 // sys_period_ps), **kw)
        if name == "sys_clk" and not legacy:
            # 4) Video pixel clock: second Verilator clocker.  The board's vga is 25.2 MHz (independent of sys_clk),
            #    but Verilator's time step is the GCD of the clock half periods in whole ps: 65 MHz against 25.2 MHz
            #    gives a 1 ps step (~1000x slower sim).  So the sim pixel clock period is exactly 2.5 sys periods
            #    (26.0 MHz at 65 MHz; 25.0 MHz at 62.5 MHz).  VRAM is on chip, so the pixel clock never touches
            #    SDRAM or CPU timing; it only sets the vblank phase (DIRECT cycles per frame are unaffected).
            vga_hz = int(1e12 // (sys_period_ps * 5 // 2))
            orig_clocker(self, "vga_pix_clk", freq_hz=vga_hz, **kw)
        return r

    litex_sim.SimConfig.add_clocker = add_clocker

    orig_add_module = litex_sim.SimConfig.add_module

    def add_module(self, name, *a, **kw):
        if name == "sim_perf" and kw.get("args"):
            kw["args"]["freq_hz"] = int(sim_clk)
        return orig_add_module(self, name, *a, **kw)

    litex_sim.SimConfig.add_module = add_module

    # 2) Video: litex_sim's SDRAM framebuffer (DMA + FIFO) is replaced by hw/indexed_video.py (VRAM in the CPU address
    #    space at vram_base, no SDRAM traffic).  The litex_sim hooks (--with-video-framebuffer: VideoGenericPHY on the "vga"
    #    pads + sim video module) stay; only add_video_framebuffer is replaced.
    video_domain = "sys" if legacy else "vga"

    def add_fb(self, phy=None, timings=VIDEO_TIMINGS, **kw):
        add_indexed_video(self, phy, timings, video_domain, memmap, sim=True)

    litex_sim.SimSoC.add_video_framebuffer = add_fb

    # 2b) Board inputs: KEY/SW driver + ADXL345 models inside the SoC (no pads), CSR module "input".
    orig_simsoc_init = litex_sim.SimSoC.__init__

    def simsoc_init(self, *a, **kw):
        orig_simsoc_init(self, *a, **kw)
        add_board_input(self, sim=True)

    litex_sim.SimSoC.__init__ = simsoc_init

    if not legacy:
        # 4) Pixel clock domain "vga" = 25.2 MHz, as on the board (hw --board: vga_pll 25.2 MHz; sys_clk from memmap sys_clk_hz).
        #    litex_sim clocks the whole video path from sys_clk (one pixel per sys cycle: the VGA scan-out then
        #    takes 2x the real SDRAM bandwidth).  Here: platform pad "vga_pix_clk" driven by a second clocker, a
        #    "vga" ClockDomain on it, and the VideoGenericPHY / VideoFrameBuffer / timing generator in that
        #    domain (same structure as the board: async-FIFO CDC between sys and vga).  The pads.clk output
        #    (comb copy of the vga clock) makes sim video.c sample pixels on the vga clock.
        from functools import partial
        for i, io in enumerate(litex_sim._io):
            if io[0] == "vga":
                litex_sim._io[i] = io + (litex_sim.Subsignal("clk", litex_sim.Pins(1)),)
                break
        litex_sim._io.append(("vga_pix_clk", 0, litex_sim.Pins(1)))
        litex_sim.VideoGenericPHY = partial(litex_sim.VideoGenericPHY, clock_domain="vga", with_clk_ddr_output=False)

        from migen import ClockDomain
        orig_soc_init = litex_sim.SimSoC.__init__

        def soc_init(self, *a, **kw):
            orig_soc_init(self, *a, **kw)
            if hasattr(self, "videophy"):
                self.cd_vga = ClockDomain(reset_less=True)
                self.comb += self.cd_vga.clk.eq(self.platform.request("vga_pix_clk"))

        litex_sim.SimSoC.__init__ = soc_init

        # 5) SDRAM model timings: litex_sim hard-codes sdram_clk_freq = 100 MHz ("FIXME: use 100MHz timings");
        #    the module cycle counts (tRP, tRCD, tRFC, tREFI ...) and the PHY model use the real sys_clk instead.
        import litedram.modules as sdram_modules
        import litedram.phy.model as sdram_phy_model
        module_class = getattr(sdram_modules, SDRAM_MODULE)

        class SysClkModule(module_class):
            def __init__(self, clk_freq, rate, **kw):
                module_class.__init__(self, sim_clk, rate, **kw)

        setattr(sdram_modules, SDRAM_MODULE, SysClkModule)
        orig_phy = sdram_phy_model.SDRAMPHYModel

        class SysClkPHYModel(orig_phy):
            def __init__(self, *a, **kw):
                kw["clk_freq"] = sim_clk
                orig_phy.__init__(self, *a, **kw)

        sdram_phy_model.SDRAMPHYModel = SysClkPHYModel

    # 3) After generation, write csr addresses back to memmap.json (once per build).
    orig_build = litex_sim.Builder.build

    def build(self, *a, **kw):
        user_callback = kw.get("pre_run_callback")

        def pre_run(vns):
            for csr_json_path in (os.path.join(self.generated_dir, "csr.json"),
                         os.path.join(self.output_dir, "csr.json")):
                if os.path.exists(csr_json_path):
                    sync_memmap(csr_json_path)
                    break
            else:
                print("[soc] WARNING: csr.json not found for memmap sync")
            if user_callback:
                user_callback(vns)

        kw["pre_run_callback"] = pre_run
        return orig_build(self, *a, **kw)

    litex_sim.Builder.build = build

    defaults = [
        "--cpu-type", CPU_TYPE, "--cpu-variant", CPU_VARIANT,
        "--with-sdram", "--sdram-module", SDRAM_MODULE, "--sdram-data-width", "16",
        "--timer-uptime", "--with-video-framebuffer", "--video-vsync",
    ]
    # Options given on the command line override defaults of the same name.
    given = {a for a in passthrough_args if a.startswith("--")}
    default_args = []
    i = 0
    while i < len(defaults):
        option = defaults[i]
        values = []
        j = i + 1
        while j < len(defaults) and not defaults[j].startswith("--"):
            values.append(defaults[j])
            j += 1
        if option not in given:
            default_args += [option] + values
        i = j
    sys.argv = [sys.argv[0]] + default_args + passthrough_args
    print("[soc] litex_sim args:", " ".join(sys.argv[1:]), " sys_clk=%d" % sim_clk)
    litex_sim.main()
