## How it works

The protocol emulator is four small programmable engines behind an SPI host port. Each engine runs its own program of
up to 64 instructions, one instruction per tick of its own clock divider, and drives or reads any of the chip's 19
protocol pins. Serial protocols (UART, SPI, I2C, NEC infrared, DALI, 1-Wire, CAN and others) are programs, not fixed
hardware. A host microcontroller loads the programs and settings, pushes data to the engines and reads results back,
all through four SPI wires and an interrupt line. The engines share eight flags, so two engines can work as one
device, and one engine's output FIFO can feed another's input FIFO with no host in between. Engine A also has a
bit-cell serialiser and a Manchester receiver with a 1024-word buffer: it sends a whole frame, Manchester or NRZ, on
one pin or a differential pair, at up to 10 Mbit/s (10BASE-T Ethernet framing), and the same buffer can capture 1024
samples of 16 pins.

Every instruction takes an exact, known number of ticks, so a program sets the timing of the wire it drives. The same
engines measure: an instruction-level stopwatch (`TIME`) gives the length of a pulse, a bit or a gap in ticks, and
`WAIT` can give up after a set number of ticks. Every input passes a programmable glitch filter.

The engine style follows the Raspberry Pi RP2040's PIO state machines and Texas Instruments' PRU (programmable
real-time unit): `JMP`, `WAIT`, `IN`, `OUT`, `PUSH`/`PULL`, `MOV` and `SET` take PIO's shape, with side-set and
program wrap; `TIME` is the stopwatch; `SETX`/`SETY` and `ADDX`/`ADDY` carry a 16-bit number in one instruction;
`FLAG` sets and clears the shared flags.

The Verilog is in `src/` of this repository. The reference model, test benches, engine programs and bench records are
in the design repository, [github.com/markstanners1-arch/protocol-asic](https://github.com/markstanners1-arch/protocol-asic).
This page describes the chip as submitted here: four engines, instruction set v1.0 (32-bit instructions), built
without the optional CRC units.

![Block diagram: host port, four engines, shared flags, pin mux and input filter, chip pins](block_diagram.png)

### At a glance

| Item | Value |
|---|---|
| Engines | 4 (A, B, C, D, numbered 0-3) |
| Program memory | 64 x 32-bit instructions per engine, in two IHP SRAM blocks (64 x 16 each), written by the host while the engine is stopped; cleared to 0 (`jmp 0`) at reset |
| Instructions | 13 (instruction set v1.0) |
| Engine tick | one every `clkdiv + 1` chip clocks, `clkdiv` 16 bits: 16.7 ns to 1.09 ms at 60 MHz |
| Delay | 0-255 extra ticks on any instruction |
| FIFOs | 4 x 16-bit words each way per engine; engine A's buffer holds 1024 words (an SRAM block): its transmit FIFO, its receive buffer, 512 + 512 in full duplex, or a capture buffer |
| Engine to engine | 8 shared flags; any engine's RX FIFO can feed any engine's TX FIFO (the FIFO patch) |
| Serialiser | engine A: Manchester or NRZ, single pin or differential pair, half-bit `serdiv + 1` clocks |
| Protocol pins | 8 in/out (`uio[7:0]`), 6 out (`uo_out[7:2]`), 5 in (`ui_in[7:3]`) |
| Input conditioning | 2-flip-flop synchroniser and a glitch filter on every input |
| Host interface | SPI mode 0, 16-bit command and 16-bit words, SCK at most clk / 8; IRQ output |
| Clock | 60 MHz |
| Process | IHP SG13 CMOS5L (130 nm), Tiny Tapeout 8x4 tiles |

### What a program sees

Each engine has these registers, all visible to its program:

| Name | Bits | Use |
|---|---|---|
| `x`, `y` | 16 each | scratch values and loop counters; `y` also counts `WAIT` timeouts |
| `osr` | 16 | output shift register: words from the host are pulled into it and shifted out to pins |
| `isr` | 16 | input shift register: bits from pins are shifted in and the word pushed to the host |
| stopwatch | 16 | counts ticks while running; saturates at 65535 |
| pins | 32 | the engine's view of 32 pin numbers: an output level and a direction for each (1 = drive) |
| flags | 8 | shared by all four engines and the host |

Pin numbers run 0-31 and wrap. On this chip engine pins 0-7 are `uio[0..7]`, 8-13 are `uo_out[2..7]` and 15-19 are
`ui_in[3..7]`. Engines read pins 8-13 as 0; pins 14 and 20-31 have no chip pin and read 0.

The host sets these per engine before starting it (register addresses are in the host port table below):

| Setting | Meaning |
|---|---|
| `clkdiv` | the engine ticks once every `clkdiv + 1` chip clocks |
| `start` | first instruction after the engine starts |
| `wrap_bottom`, `wrap_top` | after the instruction at `wrap_top` (unless it jumped), continue at `wrap_bottom`: a loop with no jump instruction |
| `out_base`, `out_count` | pins written by `OUT pins` and `MOV pins`: `out_count` (0-16) pins from `out_base` up |
| `set_base`, `set_count` | pins written by `SET pins` and `SET pindirs`: `set_count` (0-5) pins from `set_base` up |
| `side_base`, `side_count` | side-set pins (0-3 of them) |
| `side_dir` | side-set writes the side pins' directions instead of their levels (open drain) |
| `in_base` | `IN pins` and `MOV x, pins` read from here up; relative `WAIT` pins count from here |
| `jmp_pin` | the pin tested by `JMP pin` and `JMP !pin` |
| `out_right`, `in_right` | shift direction: 1 = right (LSB first, as UART), 0 = left (MSB first, as SPI and I2C) |
| `fault_addr` | where a timed-out `WAIT` jumps to |
| `listen` | 1 = the engine drives no pin, whatever its program does; the directions the program sets are kept and come back when it is cleared |
| `sercfg`, `serdiv` | engine A only: the serialiser's settings (see "The serialiser") |

### Instruction word and timing

```
 31 30 29 28 | 27 | 26 25 24 | 23 ... 16 | 15 ............ 0
   opcode    | en |   side   |   delay   |     operand
```

- `en` = 1: the low `side_count` bits of `side` are written to the side pins on the step that executes the
  instruction. `en` = 0: the side pins are left alone.
- `delay`: 0-255 extra ticks after the instruction completes.
- An engine does one step per tick. A step either counts down a delay or executes the next instruction.
- An instruction that completes takes 1 tick, plus its delay field in extra ticks.
- Side-set pins take their value when the instruction first executes, even if it then stalls. If an instruction and
  the side-set write the same pin, the side-set wins.
- A stalled instruction (`WAIT` not met, `PULL` on an empty FIFO, `PUSH` on a full one) is tried again every tick; its
  delay starts only once it completes.
- After the instruction at `wrap_top`, the engine goes to `wrap_bottom` unless the instruction jumped.
- Program addresses are 8 bits in the encoding and taken modulo 64.
- A running stopwatch counts every tick, stalls and delays included.
- Inputs reach the engines 5 chip clocks after they change at the pin with the filter at its shortest setting
  (`FILTER` = 0); a longer filter setting adds its hold time. The delay is the same for rising and falling edges, so
  measured widths are not changed by it. For the first clocks after reset every input reads 0, so a program that looks
  for a falling edge first waits for the idle level.

### The instructions

| Op | Instruction | Operand | What it does |
|---|---|---|---|
| 0 | `JMP` | `[15:12]` condition, `[11]` clear, `[10:8]` flag, `[7:0]` address | Jump if the condition holds: always; `!x` (x = 0); `x--` (x not 0, then x decrements either way); `!y`; `y--`; `x!=y`; `pin` (`jmp_pin` high); `!osre` (OSR not empty); `flag n` (and clear it, with `[11]`); `!flag n`; `!pin`; `x<y`; `x==y`; `tx` (a `PULL` would take a word now) |
| 1 | `WAIT` | `[15]` level, `[14]` timeout, `[13:11]` source, `[10]` clear, `[4:0]` index | Stall until the source is at the level. Sources: pin `index`; pin `in_base + index`; flag `index` (cleared as the wait completes, with `[10]`); on engine A the serialiser's busy flag (`ser`) and the receiver's frame-ready flag (`rx`). With timeout set: on each tick spent waiting, if `y` = 0 jump to `fault_addr`, otherwise decrement `y` |
| 2 | `IN` | `[15:13]` source, `[3:0]` bit count (0 = 16) | Shift the low n bits of the source into the ISR. Sources: pins, `x`, `y`, zeros, `isr`, `osr`, stopwatch, and source 7, the CRC register, which reads 0 on this chip |
| 3 | `OUT` | `[15:13]` destination, `[3:0]` bit count (0 = 16) | Shift n bits out of the OSR to: pins, `x`, `y`, pin directions, `pc` (a computed jump), `isr` |
| 4 | `PUSH` / `PULL` | `[15]` pull, `[14]` if-full / if-empty, `[13]` block | `PUSH`: ISR to the RX FIFO, ISR cleared. `PULL`: TX FIFO to the OSR; a non-blocking pull from an empty FIFO copies `x` instead. Block = stall until there is room or data |
| 5 | `MOV` | `[15:12]` destination, `[10:8]` op, `[3:0]` source | Into pins, `x`, `y`, `ser`, `pc`, `isr` or `osr`. Ops: copy, invert, bit-reverse, add, subtract, xor, and, or (the last five on `x`, `y`, `isr` and `osr`: destination op source). `MOV ser, src` on engine A starts a frame of `src` words (0 stops it). Sources: 16 pins from `in_base`, `x`, `y`, zero, stopwatch, status (TX FIFO level in bits 3:0, saturating at 15; RX in 7:4; serialiser busy in 8 and underrun in 9), `isr`, `osr`, the 8 flags |
| 6 | `SET` | `[15:13]` destination, `[4:0]` value | Write a 5-bit value to `set_count` pins, their directions, `x` or `y` |
| 7 | `TIME` | `[15:13]` action | Stopwatch: start (from 0), stop, capture into `x`, into `y`, or into the ISR ready to push. Capture does not stop it. Action 5 (reset the CRC register) does nothing on this chip |
| 8, 9 | `SETX`, `SETY` | `[15:0]` value | `x` (or `y`) = value |
| 10, 11 | `ADDX`, `ADDY` | `[15:0]` value | `x` (or `y`) = itself + value, modulo 65536 (`add x, -1` counts down) |
| 12 | `FLAG` | `[15:14]` action, `[2:0]` flag | Set the flag; clear it; or set it and stall until it reads clear (a handshake) |
| 13-15 | reserved | | one step, nothing else; side-set and delay apply |

The stopwatch adds 1 on each tick before the instruction executes, so a capture gives exactly the number of ticks
since `time start`. At `clkdiv` 0 and 60 MHz that is 16.7 ns resolution over 1.09 ms; a larger `clkdiv` trades
resolution for range. The exact rules for every field, including the reserved encodings and the CRC unit that other
builds include, are in [`docs/isa.md`](https://github.com/markstanners1-arch/protocol-asic/blob/main/docs/isa.md) of the
design repository.

### Flags and the FIFO patch

- **Flags.** Eight flags, shared by the four engines and the host, all 0 after reset. In each clock every set and
  clear (from `FLAG`, `JMP` and `WAIT` with clear, and the host's FLAGS writes) is applied together; a set beats a
  clear in the same clock, and the change is seen from the next clock. Two engines waiting on the same flag with clear
  both complete in the clock it is first seen. A stopped engine never changes a flag. The host reads and writes the
  flags in FLAGS (0x3D) and can have any of them raise IRQ (IRQEN, 0x3E).
- **Group start.** RUN (0x3F) starts or stops any set of engines in one clock; or engines start with `wait 1, flag n`
  and the host or another engine sets flag n.
- **FIFO patch.** With an engine's TXSRC (0x0B) set to on and a source engine s, its TX FIFO is fed from engine s's RX
  FIFO instead of from the host: each clock, if s's RX FIFO holds a word and this engine's TX FIFO has room, one word
  moves. While patched, host writes to this engine's TXFIFO are dropped (ERR bit 1), host reads of engine s's RXFIFO
  read 0 and take nothing, and s's RX FIFO does not raise IRQ. A stopped engine takes no word: the word waits in s's
  RX FIFO and ERR bit 1 is set. If two engines name the same source, the lower-numbered one takes the word.

### The serialiser, receiver and capture (engine A)

The serialiser sends whole frames from engine A's 1024-word buffer without the program touching each bit. It runs
on the chip clock: a half-bit is `serdiv + 1` clocks and a bit is two half-bits, so 10 Mbit/s Manchester at 60 MHz is
`serdiv` = 2.

- **Start.** The host pushes a word count and then that many words into engine A's TX FIFO, in one burst. The program
  pulls the count and runs `mov ser, osr`. Nothing goes out until the FIFO holds the whole frame (up to 1024 words), so
  the host's SPI may be far slower than the wire.
- **Data.** Each word goes out bit 0 first with `out_right`, bit 15 first without, with no gap between words. If the
  FIFO runs dry mid-frame the serialiser stops, lets go of the pins and sets its underrun flag.
- **Coding.** NRZ, or Manchester: a 1 is a rising edge mid-bit (IEEE 802.3, DALI). With the differential option,
  `out_base + 1` carries the inverse of `out_base`. An end marker holds the line high for 6 half-bits (Ethernet's
  TP_IDL).
- **Ethernet on this chip.** The frame check sequence (FCS) is computed by the host and sent as the last two words:
  this chip is built without the CRC units that could append it. A minimum frame (preamble, 60 bytes, FCS) is 36
  words; a full-size one (1518 bytes and the preamble) is 763, so it fits the 1024-word buffer whole. `programs/eth_tx.asm` is the program.
- **Receive and full duplex.** Engine A's buffer can instead hold received Manchester frames (receive mode), or be
  split 512 + 512 between transmit and receive (full duplex). The mode is chosen with a keyed write to SERCFG.
- **Capture.** In capture mode engine A's `PUSH` writes the whole 1024-word buffer instead of its RX FIFO; the host
  reads the words out in order from RXDATA (0x37), RXWORDS counts them, and frame ready (RXSTAT bit 0, `wait 1, rx`,
  IRQ) is set when the buffer is full. `in pins, 16` then `push` in a loop takes a sample of 16 pins every 2 ticks.

| Register | Bits |
|---|---|
| SERCFG (0x2B) | `[0]` enable, `[1]` Manchester (else NRZ), `[2]` differential, `[3]` end marker; `[4]` CRC append must stay 0 on this chip; `[6:5]` and `[12:10]` affect only the CRC; `[8:7]` the buffer's mode (transmit, receive, full duplex, capture), changed only by a write with `[15:13]` = 101 while the engine is idle |
| SERDIV (0x2C) | half-bit period in chip clocks, minus 1 |
| SERSTAT (0x33) | `[6:0]` TX FIFO level saturating at 127 (exact: SERLEVEL, 0x38), `[8]` busy, `[9]` underrun |

For 10BASE-T framing at 60 MHz: SERCFG = 0x000F (enable, Manchester, differential, end marker), SERDIV = 2,
`out_right` = 1; a frame of W words drives the pair for `(32 W + 6) x 3` clocks.

### Assembly language

Programs are written in a small assembly language and assembled by `model/asm.py` in the design repository:

```
label:
    opname args        [side N] [D]     ; comment
.side_set N [opt] [pindirs]             ; side-set width, optional, write directions
.wrap_target / .wrap                    ; mark wrap_bottom / wrap_top
```

`set x, n` with n over 31 assembles as `SETX`; `nop` is `mov y, y`. The UART transmitter is five instructions. One
bit is eight ticks, so the baud rate is `f_clk / (8 x (clkdiv + 1))`:

```
.side_set 1 opt
    set    pindirs, 1   side 1          ; drive the TX pin, idle high
.wrap_target
    pull   block        side 1 [7]      ; wait for a byte; line high; this is also the stop bit
    set    x, 7         side 0 [7]      ; start bit: low for 8 ticks; 8 data bits to go
bitloop:
    out    pins, 1                      ; next data bit                (1 tick)
    jmp    x--, bitloop        [6]      ; loop                         (7 ticks) -> 8 per bit
.wrap
```

Assembled: `69008001 4907A000 68072007 30000001 00062003`.

### Open-drain buses

An open-drain line is driven by its direction bit, not its level: direction 1 with the level at 0 pulls the line low,
direction 0 lets the pull-up take it high. `SET pindirs`, `OUT pindirs` and, with `side_dir`, the side-set all write
directions, so I2C and other open-drain buses run from the engine pins with only pull-up resistors. Only `uio[7:0]`
(engine pins 0-7) can be both driven and read, so open-drain buses use those pins.

### Glitch filter

One chip-wide setting, register `FILTER` (0x29), applies to every input. A new input level must hold for N + 1
consecutive filter ticks, one filter tick every 2^P chip clocks, before the engines see it; a shorter pulse never gets
through. The delay is the same on rising and falling edges.

| N | P | Hold time at 60 MHz | Use |
|---|---|---|---|
| 0 | 0 | 16.7 ns | effectively off (the reset value) |
| 15 | 4 | about 4.3 µs | electrical spikes |
| 15 | 14 | about 4.4 ms | switch bounce |

### Power-on

From the chip's reset every engine's program memory is cleared: a counter writes 0 into all 64 instructions of every
engine, one a clock, through reset and for 64 clocks after it. The instruction 0 is `jmp 0`, so an engine started
before it is loaded loops at word 0 and drives nothing. For those 64 clocks the chip refuses writes to RUN, PDATA and
PADDR; a host cannot send a command and two words that fast (at least 256 clocks at SCK = clk / 8).

SIG (0x3C) is 0 after reset and otherwise holds whatever the host last wrote. A host that writes it once everything
is set up and reads it back later sees a 0 or a wrong value if the chip has been reset or its registers disturbed, and
can then reset the chip (`rst_n`) and set it up again.

### Host port

| Chip pin | Signal | Direction |
|---|---|---|
| `ui_in[0]` | CS, active low | in |
| `ui_in[1]` | SCK | in |
| `ui_in[2]` | MOSI | in |
| `uo_out[0]` | MISO | out |
| `uo_out[1]` | IRQ: high while an enabled engine's RX FIFO holds a word (engine A: or a frame is ready), or an enabled flag is set (IRQEN, 0x3E) | out |

SPI mode 0: SCK idles low, data is sampled on the rising edge, MSB first. MISO changes only just after a falling edge,
so a host may sample it anywhere between the rising edge and the next falling edge. The chip samples SCK with its own
clock, so SCK must be at most 1/8 of the chip clock (7.5 MHz at 60 MHz).

A transaction is CS low, a 16-bit command, any number of 16-bit words, CS high. The command is:

```
[15] 1 = read, 0 = write    [14:12] engine (0 = A ... 3 = D)    [11:6] cluster (0)    [5:0] register
```

After each word the register number moves on by one, except for the three ports, PDATA, TXFIFO and RXFIFO, which stay
put. A whole program loads with one command: PADDR (0), then two words per instruction, high half first. On a read the
chip sends each word while the host clocks out zeros. An engine number past the last one, or a cluster number other
than 0, is harmless: writes are ignored and reads return 0, except for the chip-wide registers, which any engine number
reaches.

Per engine:

| Reg | Name | R/W | Contents |
|---|---|---|---|
| 0x00 | PADDR | R/W | `[5:0]` program address for PDATA; writing it also restarts the half-word order |
| 0x01 | PDATA | W | the high half then the low half of the instruction at PADDR, then PADDR + 1 (modulo 64); taken only while the engine is stopped; reads 0 |
| 0x02 | START | R/W | `[7:0]` first instruction after the engine starts |
| 0x03 | FAULT | R/W | `[7:0]` fault_addr |
| 0x04 | PC | R | `[5:0]` the program counter |
| 0x05-0x08 | X, Y, ISR, OSR | R | the engine's registers as they are now |
| 0x09 | COUNTS | R | `[4:0]` isr_count, `[12:8]` osr_count |
| 0x0A | ERR | R/W | sticky, write 1 to clear; kept while the engine is stopped and through a start: `[0]` a non-blocking PUSH was dropped (RX FIFO or capture buffer full), `[1]` a host TXFIFO write was dropped (FIFO full, receive mode, patched, or the engine stopped), or the patch holds a word for this engine while it is stopped, `[2]` a host RXFIFO read found the FIFO empty |
| 0x0B | TXSRC | R/W | `[3]` patch on, `[2:0]` source engine |
| 0x20 | CTRL | R/W | bit 0 RUN: 1 = run, 0 = stopped and held in reset |
| 0x21 | CLKDIV | R/W | 16 bits |
| 0x22 | WRAP | R/W | `[7:0]` wrap_bottom, `[15:8]` wrap_top |
| 0x23 | OUTCFG | R/W | `[4:0]` out_base, `[9:5]` out_count (0-16), `[14:10]` set_base |
| 0x24 | MISC | R/W | `[2:0]` set_count, `[7:3]` side_base, `[9:8]` side_count, `[10]` LISTEN, `[11]` out_right, `[12]` in_right, `[13]` side_dir |
| 0x25 | INCFG | R/W | `[4:0]` in_base, `[9:5]` jmp_pin |
| 0x26 | TXFIFO | W | push a word to the engine (dropped if the FIFO is full: ERR bit 1); engine A's holds 1024 words, the others 4 |
| 0x27 | RXFIFO | R | pop a word from the engine (reads 0 if empty) |
| 0x28 | STATUS | R | `[2:0]` TX level, saturating at 7, `[6:4]` RX level, `[8]` running, `[13:9]` pc's low 5 bits, `[14]` serialiser busy, `[15]` underrun (both 0 on engines B-D) |
| 0x2B | SERCFG | R/W | engine A only (the serialiser; reads 0 on B-D) |
| 0x2C | SERDIV | R/W | engine A only |
| 0x2D-0x32 | CRC registers | R | read 0 on this chip (no CRC units) |
| 0x33 | SERSTAT | R | engine A: `[6:0]` TX FIFO level saturating at 127, `[8]` busy, `[9]` underrun |
| 0x34-0x37 | RXCFG, RXGAP, RXSTAT, RXDATA | | engine A's receiver, receive mode, full duplex and capture: see `docs/host_port.md` in the design repository |
| 0x38 | SERLEVEL | R | engine A: `[10:0]` the TX FIFO level, exact (0-1024; in full duplex the transmit ring's, 0-512) |
| 0x39 | RXWORDS | R | engine A: `[10:0]` words received in this frame, exact |

Chip-wide (any engine number reaches them):

| Reg | Name | R/W | Contents |
|---|---|---|---|
| 0x29 | FILTER | R/W | `[3:0]` N, `[7:4]` P |
| 0x2A | ID | R | `[7:4]` version (3), `[3:0]` number of engines (4), so 0x0034 |
| 0x3C | SIG | R/W | `[15:0]` the host's signature: 0 after reset, otherwise what the host last wrote |
| 0x3D | FLAGS | R/W | read: `[7:0]` the flags. Write: `[7:0]` set these, `[15:8]` clear these |
| 0x3E | IRQEN | R/W | `[7:0]` flags that raise IRQ, `[15:8]` engines whose RX FIFO (engine A: or frame ready) raises IRQ; 0xFF00 after reset |
| 0x3F | RUN | R/W | `[3:0]` every engine's RUN bit in one write; a read gives them all |

Unlisted registers read 0 and ignore writes. Every setting resets to 0 with the chip (IRQEN to 0xFF00), engines
stopped. Settings are changed while an engine is stopped and take effect when RUN goes to 1. A host push and an engine
pull in the same clock both happen, as do an engine push and a host pop.

### Pins shared between engines

Every engine can read every input. An engine drives a pin only where its direction bit is 1 and LISTEN is 0; if
several engines drive the same pin, the lowest-numbered wins (A over B over C over D). Stopping and reloading one
engine does not disturb the others: a stopped engine is held in reset, drives no pin, changes no flag and takes no word
from a FIFO patch.

## How to test

### First contact

Any SPI master can drive the chip: on the Tiny Tapeout demo board, the RP2040 driving `ui_in[2:0]` and reading
`uo_out[1:0]`. Keep SCK at or below clk / 8. Byte sequences below are shown as they go out on MOSI.

1. **Read the ID register.** Send `80 2A 00 00`; the last two bytes back on MISO are `00 34`: version 3 (instruction
   set v1.0), four engines.
2. **Write and read back a setting.** `00 21 12 34` writes CLKDIV of engine A; `80 21 00 00` reads back `12 34`.
3. **Send a UART byte from engine A on engine pin 0 (`uio[0]`).**
   - Load the program in one transaction: `00 00 00 00` (PADDR 0), then the halves
     `6900 8001 4907 A000 6807 2007 3000 0001 0006 2003`.
   - CLKDIV (0x21) = 64 for 115,385 baud at 60 MHz (0.16 % from 115,200), or 0 for a 7.5 Mbaud line that a
     simulation can decode.
   - WRAP (0x22) = 0x0401 (wrap 1 to 4; START stays 0); OUTCFG (0x23) = 0x0020 (out_base 0, out_count 1, set_base 0);
     MISC (0x24) = 0x0901 (set_count 1, side-set 1 pin, LSB first).
   - CTRL (0x20) = 1. STATUS (0x28) now reads with bit 8 set and `uio[0]` idles high.
   - Push a byte to TXFIFO: `00 26 00 55` sends 'U' as 8N1 on `uio[0]`.
4. **Read the glitch filter register through another engine number.** Write `00 29 00 2F`, read `90 29 00 00`: the
   same `00 2F` comes back, because FILTER is chip-wide.

The cocotb test in this repository (`test/test.py`) drives the chip through its pins only: the ID; CLKDIV written and
read back on every engine; an unloaded engine started straight after reset looping at word 0 and driving nothing;
SIG 0 after reset, holding the host's value and the same through any engine number; a 64-instruction program loaded
in one transaction and run (1000 + 234 read back through the debug window and the RX FIFO, with IRQ); one engine
waiting on a host flag, clearing it and setting another that raises IRQ through IRQEN; and LISTEN holding a running
program's pin off and giving it back. To run it:

It needs Icarus Verilog and Python:

```sh
cd test
pip install -r requirements.txt
make -B
```

The same test runs on the gate-level netlist (`make -B GATES=yes`, after hardening) in the GitHub workflow.

The design repository has ready-made host code: MicroPython for the Raspberry Pi Pico 2 (`pico/chip_host.py` and the
scripts beside it) and an ESP32 sketch (`esp32/chip_test`), each with the assembled programs and their settings.

### Engine programs that exist

All in `programs/` in the design repository, sizes in instructions from the v1.0 assembler:

| Program | Words | Does |
|---|---|---|
| `uart_tx.asm` | 5 | UART 8N1 transmit, 8 ticks a bit |
| `uart_rx.asm` | 13 | UART 8N1 receive; the stop bit comes back in bit 8, so the host sees framing errors |
| `measure_baud.asm` | 7 | times a start bit with the stopwatch |
| `measure_pulse.asm`, `measure_high.asm` | 6, 6 | time low pulses, high pulses |
| `i2c_master.asm` | 19 | I2C master, open drain on both lines, clock stretching honoured; one host word per START, byte or STOP; every ACK reported |
| `i2c_sniff.asm` | 29 | watches an I2C bus and reports every byte with its ACK bit |
| `i2c_slave_data.asm`, `i2c_slave_watch.asm` | 59, 15 | I2C slave on two engines: one watches for START and STOP and signals them with flags, the other takes the address and the bytes |
| `spi_master.asm` | 14 | SPI master, mode 0, MSB first |
| `onewire.asm` | 20 | Dallas 1-Wire master, standard speed, one open-drain pin |
| `can_tx.asm`, `can_rx.asm` | 41, 63 | CAN 2.0A node on two engines (transmit on engine A), standard identifiers, 0-8 data bytes |
| `keypad.asm` | 16 | 4x4 keypad scanner, open-drain columns, reports the 16-key map on change |
| `lcd1602.asm` | 28 | HD44780 character display in 4-bit mode, write only |
| `ir_nec.asm` | 29 | NEC infrared remote decoder, including repeat frames |
| `ir_tx.asm` | 27 | NEC infrared transmitter with a 38 kHz carrier made in software |
| `dali_tx.asm` | 13 | DALI forward frame transmitter, 1200 bit/s Manchester |
| `dali_rx.asm` | 26 | DALI backward frame receiver with listening window and framing errors |
| `eth_tx.asm` | 16 | engine A: sends Ethernet frames through the serialiser, link pulses between them |
| `ser_tx.asm` | 5 | engine A: one serialiser frame per host count (DALI-rate Manchester and others) |
| `capture16.asm` | 3 | engine A: a sample of 16 pins every 2 ticks into the 1024-word buffer (capture mode) |
| `flag_handshake.asm` | 11 | waits for a host flag, sets another and waits for the host to clear it, then pushes a result |
| `read_pins.asm` | 3 | pushes the raw level of every pin (a bench check for leads) |

### How it has been verified

The design is proven three ways after every change, and each new test is checked by planting a bug and seeing it fail.

- **Reference model.** `model/engine.py` is a clock-by-clock Python model of one engine, serialiser and receiver
  included, written from the instruction set rules; `model/cluster.py` adds the shared flags, the FIFO patch, IRQEN
  and RUN; `model/glitch_filter.py` models the filter. Program-level tests run the protocol programs on the model
  against model partner devices (UART, I2C master and slave, SPI, 1-Wire, CAN, NEC, DALI, the serialiser's frames
  decoded back from the pins).
- **Side-by-side random test.** `model/cosim.py` runs random programs, random settings, random pin activity and
  random host traffic on the model and on the Verilog together and compares the whole engine state on every clock:
  1000 programs x 400 clocks, with flip-flop memories and with IHP's SRAM block model, identical.
- **Whole-chip test.** `test/tb_chip.v` drives the chip only through its SPI pins, with a host sampling MISO early and
  one sampling late, and passes in six builds. Among its checks: the power-on clear (every program word 0 after 64
  clocks, an unloaded engine looping at word 0), SIG, LISTEN, a stopped engine changing no flag and taking no word,
  ERR kept until the host clears it, flags set and cleared in the same clock, the FIFO patch, settings read back,
  program writes while running ignored, the pin priority chain, IRQ, and an Ethernet frame through the serialiser
  decoded from the differential pair. 12 of 12 planted bugs caught.
- **Tiny Tapeout flow.** The cocotb test (31 checks) passes on the RTL and on the gate-level netlist. Each of its new
  checks was shown to fail on a planted bug: SIG not cleared by reset, LISTEN ignored, the power-on clear switched off
  (with an SRAM model that powers up to 0xFFFF). The gds, gate-level test and precheck jobs pass for this commit's
  design.

### Layout figures

From the Tiny Tapeout flow's layout run of this design (GitHub Actions run 44540085171: IHP SG13 CMOS5L, 8x4 tiles,
60 MHz clock). Every job passed: layout, the gate-level test and the precheck.

| Item | Value |
|---|---|
| Die | 1724.16 x 710.64 µm (8x4 tiles) |
| Core area | about 1.208 mm² |
| Standard cells | 35,097 |
| SRAM blocks | 8 x RM_IHPSG13_1P_64x16_c2 (the program memories, two per engine), 1 x RM_IHPSG13_1P_1024x16_c2_bm_bist (engine A's buffer) |
| Block placement | engine A's buffer in the bottom-left corner; each engine's two program blocks, one on the bottom edge and one on the top |
| Utilisation | 53.4 % |
| Setup, worst slack | +0.449 ns (slow corner), +5.74 ns (typical), +8.27 ns (fast) |
| Hold, worst slack | +0.078 ns (fast corner) |
| Routing DRC, KLayout DRC, LVS, antenna | 0 |

## External hardware

- **A host:** any microcontroller with SPI mode 0 and one input for IRQ, such as the RP2040 on the Tiny Tapeout demo
  board. Keep SCK at or below 7.5 MHz for a 60 MHz chip clock.
- **For I2C, 1-Wire and other open-drain buses:** pull-up resistors to 3.3 V on the bus lines, which go on engine
  pins 0-7 (`uio`).
- **Something to talk to**, optional: a UART, I2C or SPI device, a 1-Wire sensor, a CAN transceiver, a 4x4 keypad, a
  character display, an infrared receiver module or LED.
- **For the serialiser's differential output on a real 10BASE-T link:** an Ethernet transformer (magnetics) between the
  pair and the cable.
- **Optional instruments:** a logic analyser or oscilloscope on the protocol pins.
