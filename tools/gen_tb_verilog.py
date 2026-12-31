#!/usr/bin/env python3
"""Turn the Python (Migen) modules into Verilog so ModelSim can test them.

Run in WSL with the LiteX environment activated:

    python3 tools/gen_tb_verilog.py

Output: build/tb/jtag_loader_core.v and build/tb/indexed_video.v (used by hw/verilog/tb/*_tb.v).
Run it again after changing hw/jtag_loader.py or hw/indexed_video.py.

Each module is wrapped so that its ports have short, fixed names.
"""
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "hw"))

from migen import ClockDomain, Module, Signal
from migen.fhdl.verilog import convert

OUTPUT_DIR = os.path.join(ROOT, "build", "tb")


def port(width=1, name=None):
    return Signal(width, name_override=name)


def jtag_loader_core():
    from jtag_loader import IR_WIDTH, JTAGLoaderCore

    class Wrapper(Module):
        def __init__(self):
            self.clock_domains.cd_sys = ClockDomain("sys")
            self.clock_domains.cd_jtag = ClockDomain("jtag", reset_less=True)
            self.submodules.core = core = JTAGLoaderCore()
            inputs = [(port(1, n), s) for n, s in (("tdi", core.tdi), ("virtual_capture_dr", core.virtual_capture_dr),
                                                  ("virtual_shift_dr", core.virtual_shift_dr),
                                                  ("wb_ack", core.bus.ack), ("wb_err", core.bus.err))]
            inputs += [(port(IR_WIDTH, "ir_in"), core.ir_in), (port(32, "wb_dat_r"), core.bus.dat_r)]
            outputs = [(port(1, "tdo"), core.tdo), (port(1, "busy"), core.busy), (port(30, "wb_adr"), core.bus.adr),
                       (port(32, "wb_dat_w"), core.bus.dat_w), (port(4, "wb_sel"), core.bus.sel),
                       (port(1, "wb_cyc"), core.bus.cyc), (port(1, "wb_stb"), core.bus.stb), (port(1, "wb_we"), core.bus.we)]
            self.comb += [inner.eq(outer) for outer, inner in inputs]
            self.comb += [outer.eq(inner) for outer, inner in outputs]
            self.ios = {s for s, _ in inputs} | {s for s, _ in outputs}

    top = Wrapper()
    cd_sys, cd_jtag = top.cd_sys, top.cd_jtag
    cd_sys.clk.name_override, cd_sys.rst.name_override, cd_jtag.clk.name_override = "sys_clk", "sys_rst", "tck"
    return top, top.ios | {cd_sys.clk, cd_sys.rst, cd_jtag.clk}


def indexed_video():
    from indexed_video import IndexedVideo

    class Wrapper(Module):
        def __init__(self):
            self.clock_domains.cd_sys = ClockDomain("sys")
            self.clock_domains.cd_vga = ClockDomain("vga")
            self.submodules.video = video = IndexedVideo()
            bus, source = video.bus, video.source
            inputs = [(port(30, "wb_adr"), bus.adr), (port(32, "wb_dat_w"), bus.dat_w), (port(4, "wb_sel"), bus.sel),
                      (port(1, "wb_cyc"), bus.cyc), (port(1, "wb_stb"), bus.stb), (port(1, "wb_we"), bus.we)]
            outputs = [(port(32, "wb_dat_r"), bus.dat_r), (port(1, "wb_ack"), bus.ack),
                       (port(8, "vga_r"), source.r), (port(8, "vga_g"), source.g), (port(8, "vga_b"), source.b),
                       (port(1, "vga_hsync"), source.hsync), (port(1, "vga_vsync"), source.vsync),
                       (port(1, "vga_de"), source.de),
                       (port(1, "vblank"), video.vblank.status), (port(32, "frame_count"), video.frame_count.status)]
            self.comb += [source.ready.eq(1)]
            self.comb += [inner.eq(outer) for outer, inner in inputs]
            self.comb += [outer.eq(inner) for outer, inner in outputs]
            self.ios = {s for s, _ in inputs} | {s for s, _ in outputs}

    top = Wrapper()
    cd_sys, cd_vga = top.cd_sys, top.cd_vga
    for signal, name in ((cd_sys.clk, "sys_clk"), (cd_sys.rst, "sys_rst"), (cd_vga.clk, "vga_clk"), (cd_vga.rst, "vga_rst")):
        signal.name_override = name
    return top, top.ios | {cd_sys.clk, cd_sys.rst, cd_vga.clk, cd_vga.rst}


def lowercase_altsyncram_parameters(path):
    """Quartus ignores the case of altsyncram parameter names, ModelSim's model of it does not."""
    with open(path) as f:
        text = f.read()
    text = re.sub(r"altsyncram #\(.*?\n\)",
                  lambda block: re.sub(r"\.([A-Z_0-9]+)\(", lambda m: "." + m.group(1).lower() + "(", block.group(0)),
                  text, flags=re.DOTALL)
    with open(path, "w") as f:
        f.write(text)


if __name__ == "__main__":
    os.makedirs(OUTPUT_DIR, exist_ok=True)
    os.chdir(OUTPUT_DIR)                      # memory init files, if any, are written next to the Verilog
    for build, name in ((jtag_loader_core, "jtag_loader_core"), (indexed_video, "indexed_video")):
        top, ios = build()
        convert(top, ios=ios, name=name).write(name + ".v")
        lowercase_altsyncram_parameters(name + ".v")
        print(f"wrote build/tb/{name}.v")
