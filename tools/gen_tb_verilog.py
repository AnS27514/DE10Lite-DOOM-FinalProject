#!/usr/bin/env python3
"""Turn the JTAG loader (hw/jtag_loader.py, written in Python) into Verilog so ModelSim can test it.

Run in WSL with the LiteX environment activated:

    python3 tools/gen_tb_verilog.py

Output: build/tb/jtag_loader_core.v, used by hw/verilog/tb/jtag_loader_tb.v.  Run it again after changing the loader.
The module is wrapped so that its ports have short, fixed names.
"""
import os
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


if __name__ == "__main__":
    os.makedirs(OUTPUT_DIR, exist_ok=True)
    os.chdir(OUTPUT_DIR)                      # memory init files, if any, are written next to the Verilog
    top, ios = jtag_loader_core()
    convert(top, ios=ios, name="jtag_loader_core").write("jtag_loader_core.v")
    print("wrote build/tb/jtag_loader_core.v")
