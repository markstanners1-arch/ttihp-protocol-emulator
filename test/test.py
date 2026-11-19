# Gate-level test of the v1.0 chip (LOCAL ONLY, never pushed): drives it only through its pins, as a real host would
# (SPI host port on ui_in[2:0], MISO uo_out[0], IRQ uo_out[1]). The checks of the v1.0 i9 testbench
# (D:\ProtocolASIC_v1\fpga\i9\tb_chip_i9.v) through the Tiny Tapeout pins:
#   ID 0x0034; CLKDIV written and read back on all four engines; IRQ low with nothing pending; a program loaded into
#   engine 1 through PADDR / PDATA in one transaction (64 x 32-bit words, high half first), started by RUN, computes
#   1000 + 234 and pushes it (debug PC and X, IRQ, RX FIFO); engine 2 waits for a host flag, clears it and sets
#   another, which raises IRQ through IRQEN.
# Added 19 Nov 2026 (the 18 Nov fixes, as test/tb_chip.v checks them): the power-on clear (an unloaded engine started
#   straight after reset loops at word 0 and drives nothing); SIG (0x3C) 0 after reset, holds the host's value, the same
#   through any engine number; LISTEN (MISC bit 10) holds a running program's pin direction off, and gives it back.
# gl_test_v1.sh copies test_v1.py in as test/test.py of a local project copy; this file is its successor.

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles

HALF = 8                     # SCK half period in chip clocks (SPI must be <= clk/8)

# set x, 1000 / add x, 234 / mov isr, x / push block / done: jmp done   (model/asm.py, v1.0)
PROG_A = [0x800003E8, 0xA00000EA, 0x50006001, 0x40002000, 0x00000004]
# wait 1, flag 5, clear / flag set 6 / done: jmp done
PROG_B = [0x10009405, 0xC0000006, 0x00000002]


class Host:
    def __init__(self, dut):
        self.dut = dut
        self.ui = 0b001                       # CS high, SCK low, MOSI low

    def _set(self, cs=None, sck=None, mosi=None):
        if cs is not None:   self.ui = (self.ui & ~1) | cs
        if sck is not None:  self.ui = (self.ui & ~2) | (sck << 1)
        if mosi is not None: self.ui = (self.ui & ~4) | (mosi << 2)
        self.dut.ui_in.value = self.ui

    async def _bit(self, b):
        self._set(mosi=b)
        await ClockCycles(self.dut.clk, HALF)
        self._set(sck=1)
        r = int(self.dut.uo_out.value) & 1
        await ClockCycles(self.dut.clk, HALF)
        self._set(sck=0)
        return r

    async def transfer(self, cmd, words):
        self._set(cs=0)
        await ClockCycles(self.dut.clk, HALF)
        for i in range(15, -1, -1):                      # 16-bit command: [15] read, [14:12] engine, [5:0] register
            await self._bit((cmd >> i) & 1)
        got = []
        for w in words:
            g = 0
            for i in range(15, -1, -1):
                g |= await self._bit((w >> i) & 1) << i
            got.append(g)
        await ClockCycles(self.dut.clk, HALF)
        self._set(cs=1)
        await ClockCycles(self.dut.clk, 2 * HALF)
        return got

    async def write(self, eng, reg, *words):
        await self.transfer((eng << 12) | reg, list(words))

    async def read(self, eng, reg):
        return (await self.transfer(0x8000 | (eng << 12) | reg, [0]))[0]


def halves(prog, n):
    out = []
    for i in range(n):
        w = prog[i] if i < len(prog) else 0
        out += [w >> 16, w & 0xFFFF]
    return out


@cocotb.test()
async def test_project(dut):
    cocotb.start_soon(Clock(dut.clk, 20, unit="ns").start())
    dut.ena.value = 1
    dut.ui_in.value = 0b001
    dut.uio_in.value = 0xFF                   # pull-ups on the two-way pins
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 10)
    dut.rst_n.value = 1
    await ClockCycles(dut.clk, 400)           # past the 255-clock power-on count
    host = Host(dut)
    irq = lambda: (int(dut.uo_out.value) >> 1) & 1
    fails = []

    def check(what, got, want):
        ok = got == want
        dut._log.info("%s %s = 0x%04X%s" % ("ok:  " if ok else "FAIL:", what, got, "" if ok else ", expected 0x%04X" % want))
        if not ok:
            fails.append(what)

    check("ID (v1.0, 4 engines)", await host.read(0, 0x2A), 0x0034)

    # power-on clear: engine 3, never loaded, started with START 9, loops at word 0 (`jmp 0`) and drives nothing
    await host.write(3, 0x02, 9)                       # START 9
    await host.write(3, 0x20, 0x0001)                  # CTRL: run
    await ClockCycles(dut.clk, 50)
    check("power-on clear: an unloaded engine loops at word 0 (jmp 0)", await host.read(3, 0x04), 0)
    check("... and drives no pin (uio_oe)", int(dut.uio_oe.value), 0)
    check("... and leaves the flags alone", await host.read(0, 0x3D), 0)
    await host.write(3, 0x20, 0)
    await host.write(3, 0x02, 0)

    # SIG: 0 after reset, then whatever the host last wrote, the same through any engine number
    check("SIG: 0 after reset (read as engine 3)", await host.read(3, 0x3C), 0)
    await host.write(5, 0x3C, 0xA5C3)                  # written through an engine number past the last
    check("SIG holds the host's signature (read as engine 0)", await host.read(0, 0x3C), 0xA5C3)
    check("SIG the same through engine 2", await host.read(2, 0x3C), 0xA5C3)

    for e in range(4):
        await host.write(e, 0x21, 0x0100 + 7 * e)
    for e in range(4):
        check("engine %d CLKDIV read back" % e, await host.read(e, 0x21), 0x0100 + 7 * e)
    check("IRQ with nothing pending", irq(), 0)

    # engine 1: the whole program store in one transaction (PADDR 0, then PDATA as a port), unused words 0
    await host.write(1, 0x00, 0, *halves(PROG_A, 64))
    check("PADDR after 64 instructions (wraps to 0)", await host.read(1, 0x00), 0)
    await host.write(1, 0x21, 0)                       # CLKDIV 0
    await host.write(1, 0x22, 0x0400)                  # WRAP: bottom 0, top 4
    await host.write(1, 0x3F, 0x0002)                  # RUN: engine 1 alone
    check("RUN read back", await host.read(0, 0x3F), 0x0002)
    await ClockCycles(dut.clk, 50)
    check("engine 1 debug PC (parked at done)", await host.read(1, 0x04), 4)
    check("engine 1 debug X = 1000 + 234", await host.read(1, 0x05), 1234)
    check("IRQ: engine 1's RX FIFO holds a word", irq(), 1)
    check("engine 1 RX FIFO", await host.read(1, 0x27), 1234)
    check("IRQ after the read", irq(), 0)

    # engine 2: waits for flag 5 (clearing it), sets flag 6; flag 6 raises IRQ through IRQEN
    await host.write(2, 0x00, 0, *halves(PROG_B, 3))
    await host.write(2, 0x21, 0)                       # CLKDIV 0 (it held 0x010E from above)
    await host.write(2, 0x22, 0x0200)                  # WRAP: bottom 0, top 2
    await host.write(0, 0x3E, 0x0040)                  # IRQEN: flag 6 only
    await host.write(2, 0x20, 0x0001)                  # CTRL: run
    await ClockCycles(dut.clk, 20)
    check("FLAGS before the host's go", await host.read(0, 0x3D), 0x0000)
    await host.write(0, 0x3D, 0x0020)                  # set flag 5
    await ClockCycles(dut.clk, 20)
    check("IRQEN read back", await host.read(0, 0x3E), 0x0040)
    check("FLAGS (read as engine 3)", await host.read(3, 0x3D), 0x0040)
    check("FLAGS: 5 cleared by the engine, 6 set", await host.read(0, 0x3D), 0x0040)
    check("IRQ from flag 6", irq(), 1)
    await host.write(0, 0x3D, 0x4000)                  # clear flag 6
    await ClockCycles(dut.clk, 4)
    check("IRQ after clearing flag 6", irq(), 0)

    # LISTEN: engine 0's program sets pin 0's direction and level; MISC[10] holds every direction off
    await host.write(0, 0x00, 0, 0x6000, 0x8001,       # set pindirs, 1
                     0x6000, 0x0001,                   # set pins, 1
                     0x0000, 0x0002)                   # jmp 2
    await host.write(0, 0x21, 0, 0x3F00, 0, 0x0401, 0) # clkdiv 0, wrap 0..63, set_base 0, set_count 1, LISTEN
    await host.write(0, 0x02, 0)                       # START 0
    await host.write(0, 0x20, 0x0001)                  # CTRL: run
    await ClockCycles(dut.clk, 50)
    check("LISTEN: engine 0's program has run (parked at word 2)", await host.read(0, 0x04), 2)
    check("LISTEN: MISC read back", await host.read(0, 0x24), 0x0401)
    check("LISTEN on: pin 0 not driven (uio_oe[0])", int(dut.uio_oe.value) & 1, 0)
    await host.write(0, 0x24, 0x0001)
    await ClockCycles(dut.clk, 4)
    check("LISTEN off: pin 0 driven (the program's direction was kept)", int(dut.uio_oe.value) & 1, 1)
    check("LISTEN off: pin 0 high (uio_out[0])", int(dut.uio_out.value) & 1, 1)
    await host.write(0, 0x24, 0x0401)
    await ClockCycles(dut.clk, 4)
    check("LISTEN on again: let go at once", int(dut.uio_oe.value) & 1, 0)
    await host.write(0, 0x20, 0)
    await host.write(0, 0x24, 0)

    assert not fails, "%d checks failed: %s" % (len(fails), "; ".join(fails))
