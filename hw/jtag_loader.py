#!/usr/bin/env python3
"""JTAG loader: Virtual-JTAG -> Wishbone master, to push firmware / WAD into SDRAM over the USB-Blaster.

Wired into the board build by hw/soc.py; the BIOS side of the boot hand-off is sw/bios/jtagboot.c.

  JTAGLoaderCore   JTAG-side logic.  Talks to sld_virtual_jtag through plain signals
                   (tdi, tdo, ir_in, virtual_state_cdr/sdr) and to a Wishbone bus through `wb`.
  JTAGLoader       wrapper: instantiates the real `sld_virtual_jtag` (board) or exposes the same
                   signals as ports for the Verilator testbench (sim=True: thin shell instead of the
                   encrypted megafunction).
  add_jtag_loader  soc.py helper: loader + soc.bus.add_master + SDC lines.

Clock domains (the only crossings are the two FIFOs and the status words):
  jtag  = TCK from sld_virtual_jtag (<= 24 MHz, USB-Blaster is <= 6 MHz), reset-less.
  sys   = 50 MHz, Wishbone master + CRC + address counter.
  TCK -> sys   command FIFO     AsyncFIFOBuffered 34 bit x 16 (gray pointers, 2-FF synchronisers inside)
  sys -> TCK   read-data FIFO   AsyncFIFOBuffered 32 bit x 64
  sys -> TCK   status words     sampled in the TCK domain at Capture_DR WITHOUT a synchroniser.  Safe only
                                while the sys side is idle (host polls STATUS until busy=0 and reads twice).

Virtual IR (4 bit), DR layout, all words LSB first, byte address, 32-bit words little endian:
  0 NOP       --
  1 SETADDR   DR 32 bit   byte address (bits 1:0 ignored) of the next access
  2 WRITE     DR N*32     each complete 32-bit word is one Wishbone write, address += 4
  3 READ      DR N*32     data out; words come from the read FIFO filled by RDREQ (tdi ignored)
  4 STATUS    DR 5*32     {MAGIC, flags, word count, CRC32 (zlib), current address}; more bits repeat 0
  5 CTRL      DR 32 bit   bit0: clear CRC / word count / wb_err; bit1: clear ovf / underrun (TCK-side flags)
  6 RDREQ     DR 32 bit   n: sys side reads n words from the address counter into the read FIFO
The CRC covers the WRITE words only (zlib.crc32 of the byte stream, init 0xFFFFFFFF, final xor).
STATUS flags: bit0 busy, bit1 wb_err (sticky), bit2 ovf (sticky: command FIFO was full, data lost),
bit3 rd_underrun (sticky: READ word requested before the FIFO had data), bits 15:8 version.
Boot hand-off flag words are defined here (BOOT_READY / BOOT_GO) for the BIOS side.
"""
from functools import reduce
from operator import xor

from migen import (Module, Signal, Cat, If, Case, ClockDomain, ClockDomainsRenamer, Instance, Array,
                   Replicate, C)
from migen.fhdl.structure import _Value  # noqa: F401  (type name only)
from migen.genlib.fifo import AsyncFIFOBuffered
from migen.genlib.fsm import FSM, NextState, NextValue

from litex.soc.interconnect import wishbone

IR_NOP, IR_SETADDR, IR_WRITE, IR_READ, IR_STATUS, IR_CTRL, IR_RDREQ = range(7)
IR_WIDTH = 4
MAGIC = 0x4A4C4431          # "JLD1"
VERSION = 1
BOOT_READY = 0xB0070001     # written to ctrl_scratch by the BIOS boot method: SDRAM is initialised, loader may write
BOOT_GO = 0xB00700A0        # written to ctrl_scratch by the host after the last image: BIOS jumps to fw_base
CMD_WRITE, CMD_SETADDR, CMD_CTRL, CMD_RDREQ = range(4)
CRC_POLY = 0xEDB88320


# ---------------------------------------------------------------------------------------------------------------------
# CRC32 (zlib) over one 32-bit little-endian word, as a flat XOR network
# ---------------------------------------------------------------------------------------------------------------------

def crc32_word_masks():
    """For each output bit of crc' = crc32_update(crc, word): bit mask over {crc[31:0] -> bits 0..31, word[31:0] -> bits 32..63}."""
    state = [1 << i for i in range(32)]      # symbolic crc bits
    for i in range(32):                      # word bits, LSB first (= low byte first, each byte LSB first)
        feedback = state[0] ^ (1 << (32 + i))
        state = state[1:] + [0]
        for j in range(32):
            if (CRC_POLY >> j) & 1:
                state[j] ^= feedback
    return state


_CRC_MASKS = crc32_word_masks()


def crc32_word_py(crc, word):
    """Python reference of the XOR network (crc and word as ints)."""
    combined = (crc & 0xFFFFFFFF) | ((word & 0xFFFFFFFF) << 32)
    out = 0
    for j, mask in enumerate(_CRC_MASKS):
        out |= (bin(combined & mask).count("1") & 1) << j
    return out


def crc32_word(crc, word):
    """Migen expression: next CRC state."""
    bits = []
    for mask in _CRC_MASKS:
        terms = [crc[i] for i in range(32) if (mask >> i) & 1] + [word[i] for i in range(32) if (mask >> (32 + i)) & 1]
        bits.append(reduce(xor, terms))
    return Cat(*bits)


# ---------------------------------------------------------------------------------------------------------------------
# Core
# ---------------------------------------------------------------------------------------------------------------------

class JTAGLoaderCore(Module):
    """Needs clock domains `sys` and `jtag` to exist in the parent."""

    def __init__(self, write_depth=16, read_depth=64):
        # --- virtual-JTAG side (jtag domain) ---
        self.tdi = Signal()
        self.tdo = Signal()
        self.ir_in = Signal(IR_WIDTH)
        self.virtual_capture_dr = Signal()      # virtual_state_cdr
        self.virtual_shift_dr = Signal()      # virtual_state_sdr
        # --- Wishbone master (sys domain) ---
        self.bus = bus = wishbone.Interface(data_width=32, adr_width=30)
        # --- debug / test visibility ---
        self.busy = Signal()

        ###

        # ---------------- jtag (TCK) domain ----------------
        command_fifo = ClockDomainsRenamer({"write": "jtag", "read": "sys"})(AsyncFIFOBuffered(34, write_depth))
        read_fifo = ClockDomainsRenamer({"write": "sys", "read": "jtag"})(AsyncFIFOBuffered(32, read_depth))
        self.submodules += command_fifo, read_fifo

        shift_register = Signal(32)
        bit_count = Signal(5)
        status_word_index = Signal(3)
        read_data_valid = Signal()             # sr was loaded from a valid read-FIFO head
        command_overflow = Signal()              # TCK-side sticky flags
        read_underrun = Signal()
        status = Array([Signal(32) for _ in range(8)])   # sys-domain values, sampled at Capture_DR (see header)

        word_end = Signal()
        word_full = Signal(32)
        push_command = Signal()
        push_code = Signal(2)
        first_bit = Signal()
        instruction = self.ir_in
        self.comb += [
            self.tdo.eq(shift_register[0]),
            word_end.eq(self.virtual_shift_dr & (bit_count == 31)),
            first_bit.eq(self.virtual_shift_dr & (bit_count == 0)),
            word_full.eq(Cat(shift_register[1:], self.tdi)),
            command_fifo.din.eq(Cat(word_full, push_code)),
            command_fifo.we.eq(push_command & command_fifo.writable),
            read_fifo.re.eq(first_bit & (instruction == IR_READ) & read_data_valid),
            push_command.eq(word_end & ((instruction == IR_WRITE) | (instruction == IR_SETADDR) | (instruction == IR_CTRL) | (instruction == IR_RDREQ))),
            Case(instruction, {
                IR_WRITE: push_code.eq(CMD_WRITE),
                IR_SETADDR: push_code.eq(CMD_SETADDR),
                IR_CTRL: push_code.eq(CMD_CTRL),
                IR_RDREQ: push_code.eq(CMD_RDREQ),
                "default": push_code.eq(0),
            }),
        ]

        def load_next(first):
            """Value placed in sr for the next word (Capture_DR when first=True, else the word boundary)."""
            return Case(instruction, {
                IR_STATUS: [shift_register.eq(status[0 if first else status_word_index])] + ([status_word_index.eq(1)] if first else [status_word_index.eq(status_word_index + 1)]),
                IR_READ: [
                    read_data_valid.eq(read_fifo.readable),
                    If(read_fifo.readable, shift_register.eq(read_fifo.dout)).Else(shift_register.eq(0xDEADC0DE)),
                ],
                "default": [shift_register.eq(0)] + ([status_word_index.eq(1)] if first else []),
            })

        self.sync.jtag += [
            If(push_command & ~command_fifo.writable, command_overflow.eq(1)),
            # a word is really shifted out without data (the look-ahead load at the last boundary is not an error)
            If(first_bit & (instruction == IR_READ) & ~read_data_valid, read_underrun.eq(1)),
            If(self.virtual_capture_dr,
               bit_count.eq(0),
               load_next(True),
            ).Elif(self.virtual_shift_dr,
                bit_count.eq(bit_count + 1),
                shift_register.eq(Cat(shift_register[1:], self.tdi)),
                If(bit_count == 31, load_next(False)),
            ),
            # CTRL bit1 clears the TCK-side flags (bit0 goes to the sys domain through the command FIFO)
            If(word_end & (instruction == IR_CTRL) & word_full[1], command_overflow.eq(0), read_underrun.eq(0)),
        ]
        # load_next() on the first Capture_DR must not leave a stale 'have' for non-READ instructions
        self.sync.jtag += If(self.virtual_capture_dr & (instruction != IR_READ), read_data_valid.eq(0))

        # ---------------- sys domain ----------------
        addr = Signal(32)
        crc = Signal(32, reset=0xFFFFFFFF)
        words_written = Signal(32)
        bus_error = Signal()
        command_code = Signal(2)
        command_data = Signal(32)
        words_left_to_read = Signal(32)
        crc_next = Signal(32)
        bus_done = Signal()

        self.comb += [
            crc_next.eq(crc32_word(crc, command_data)),
            bus_done.eq(bus.ack | bus.err),
            bus.sel.eq(0xF),
            bus.cti.eq(0),
            bus.bte.eq(0),
            bus.adr.eq(addr[2:]),
            bus.dat_w.eq(command_data),
        ]

        fsm = FSM(reset_state="IDLE")
        self.submodules.fsm = fsm
        fsm.act("IDLE",
            command_fifo.re.eq(command_fifo.readable),
            If(command_fifo.readable,
               NextValue(command_code, command_fifo.dout[32:34]),
               NextValue(command_data, command_fifo.dout[:32]),
               NextState("DECODE"),
            ),
        )
        fsm.act("DECODE",
            Case(command_code, {
                CMD_WRITE: NextState("WRITE"),
                CMD_SETADDR: [NextValue(addr, Cat(C(0, 2), command_data[2:])), NextState("IDLE")],
                CMD_CTRL: [
                    If(command_data[0], NextValue(crc, 0xFFFFFFFF), NextValue(words_written, 0), NextValue(bus_error, 0)),
                    NextState("IDLE"),
                ],
                CMD_RDREQ: [NextValue(words_left_to_read, command_data), NextState("RDLOOP")],
            }),
        )
        fsm.act("WRITE",
            bus.cyc.eq(1), bus.stb.eq(1), bus.we.eq(1),
            If(bus_done,
               NextValue(addr, addr + 4),
               NextValue(crc, crc_next),
               NextValue(words_written, words_written + 1),
               If(bus.err, NextValue(bus_error, 1)),
               NextState("IDLE"),
            ),
        )
        fsm.act("RDLOOP",
            If(words_left_to_read == 0,
               NextState("IDLE"),
            ).Else(
               NextState("RDWB"),
            ),
        )
        fsm.act("RDWB",
            bus.cyc.eq(1), bus.stb.eq(1), bus.we.eq(0),
            If(bus_done,
               NextValue(command_data, bus.dat_r),
               If(bus.err, NextValue(bus_error, 1)),
               NextState("RDPUSH"),
            ),
        )
        fsm.act("RDPUSH",
            read_fifo.din.eq(command_data),
            read_fifo.we.eq(read_fifo.writable),
            If(read_fifo.writable,
               NextValue(addr, addr + 4),
               NextValue(words_left_to_read, words_left_to_read - 1),
               NextState("RDLOOP"),
            ),
        )
        self.comb += self.busy.eq(~fsm.ongoing("IDLE") | command_fifo.readable)

        flags = Signal(32)
        self.comb += [
            flags.eq(Cat(self.busy, bus_error, command_overflow, read_underrun, C(0, 4), C(VERSION, 8))),
            status[0].eq(MAGIC),
            status[1].eq(flags),
            status[2].eq(words_written),
            status[3].eq(~crc),
            status[4].eq(addr),
        ]


# ---------------------------------------------------------------------------------------------------------------------
# Wrapper: real sld_virtual_jtag on the board, plain ports in simulation
# ---------------------------------------------------------------------------------------------------------------------

class JTAGLoader(Module):
    """sim=False: instantiates `sld_virtual_jtag` (ir width 4, instance 0); the `jtag` clock domain is its TCK.
    sim=True: no megafunction.  The testbench drives `jtag` clock (cd_jtag.clk), tdi, ir_in, virtual_capture_dr, virtual_shift_dr
    and reads tdo (the shell the Verilator testbench replaces sld_virtual_jtag with)."""

    def __init__(self, sim=False, instance_index=0, **core_kwargs):
        self.clock_domains.cd_jtag = ClockDomain("jtag", reset_less=True)
        self.submodules.core = core = JTAGLoaderCore(**core_kwargs)
        self.bus = core.bus
        if sim:
            self.tdi, self.tdo, self.ir_in = core.tdi, core.tdo, core.ir_in
            self.virtual_capture_dr, self.virtual_shift_dr = core.virtual_capture_dr, core.virtual_shift_dr
        else:
            tck = Signal()
            self.specials += Instance("sld_virtual_jtag",
                p_sld_auto_instance_index="NO",
                # 32-bit signed literals: a narrow literal (3'd4) is read by Quartus as the bit string "100"
                p_sld_instance_index=C(instance_index, (32, True)),
                p_sld_ir_width=C(IR_WIDTH, (32, True)),
                o_tck=tck,
                o_tdi=core.tdi,
                i_tdo=core.tdo,
                o_ir_in=core.ir_in,
                i_ir_out=C(0, IR_WIDTH),
                o_virtual_state_cdr=core.virtual_capture_dr,
                o_virtual_state_sdr=core.virtual_shift_dr,
                # e1dr / pdr / e2dr / udr / cir / uir and the jtag_state_* outputs are unused (left open)
            )
            self.comb += self.cd_jtag.clk.eq(tck)


# Constraints the integrator must add (Quartus 18.1 names; the TCK pin of the hub is altera_reserved_tck).
SDC_LINES = [
    "create_clock -name altera_reserved_tck -period 100 [get_ports {altera_reserved_tck}]",
    "set_clock_groups -asynchronous -group {altera_reserved_tck} -group {*sys_pll|*clk[0]}",
    # dedicated JTAG pins, timed by the programmer cable: no board-level requirement
    "set_false_path -from [get_ports {altera_reserved_tdi altera_reserved_tms}]",
    "set_false_path -to [get_ports {altera_reserved_tdo}]",
]


def add_jtag_loader(soc, **loader_kwargs):
    """soc.py helper.  Adds the loader as a Wishbone master of the SoC bus."""
    loader = JTAGLoader(sim=False, **loader_kwargs)
    soc.submodules.jtag_loader = loader
    soc.bus.add_master(master=loader.bus)
    for line in SDC_LINES:
        soc.platform.toolchain.additional_sdc_commands.append(line)
    return loader


if __name__ == "__main__":
    # Self-check of the CRC XOR network against zlib.
    import random
    import struct
    import zlib
    random.seed(1)
    data = bytes(random.randrange(256) for _ in range(256))
    c = 0xFFFFFFFF
    for (w,) in struct.iter_unpack("<I", data):
        c = crc32_word_py(c, w)
    assert (~c & 0xFFFFFFFF) == zlib.crc32(data), "crc network mismatch"
    print("crc32 network OK, zlib=0x%08x" % zlib.crc32(data))
