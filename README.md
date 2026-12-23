# aes128-axi-fpga

[![sim](https://github.com/cvanegas98/aes128-axi-fpga/actions/workflows/sim.yml/badge.svg)](https://github.com/cvanegas98/aes128-axi-fpga/actions/workflows/sim.yml)

AES-128 core in SystemVerilog with CTR mode, an AXI4-Lite wrapper and a
UART command bridge, running on a Basys 3. Iterative, one round per clock:
11 cycles per block in the core at 100 MHz on the board, measured Fmax 185 MHz.
Everything is verified against a python model that is itself checked against
FIPS-197 and pycryptodome, and the testbenches were mutation tested.

## at a glance

| | |
|---|---|
| what | AES-128 encrypt core + CTR mode + AXI4-Lite slave + UART-to-AXI bridge, on a Basys 3 (Artix-7 xc7a35t) |
| architecture | iterative, one round per clock, round keys expanded once and held in registers |
| core throughput | 128 bits per 11 cycles: 1.16 Gb/s at the board's 100 MHz, 2.15 Gb/s at the measured 185.2 MHz Fmax |
| over the AXI bus | 39 cycles per block with a simple one-transaction-at-a-time master: 0.33 Gb/s at 100 MHz |
| latency | 10 cycles start to done |
| area | 2305 LUT (11.1% of the part), 2871 FF (6.9%), 1.5 BRAM, 0 DSP |
| verified against | all 284 NIST AESAVS AES-128 known answer vectors, the FIPS-197 vector, the NIST SP 800-38A and RFC 3686 CTR examples, 1000 random vectors from a python model |
| verification | self checking tb per module, AXI protocol assertions, randomized bus skew/stall soak, functional coverage, every tb mutation tested |
| on hardware | bring-up ladder + all 284 NIST vectors + all 1000 random vectors over serial, 0 failures. CTR messages encrypted and decrypted |
| modes | CTR, which encrypts and decrypts with the same core, and plain ECB |
| security | key registers are write only, so the key never comes back out over the bus. a wipe command (or a reset) zeros the key, every round key and the AES state, even in the middle of a block |

Vivado 2019.2, part xc7a35tcpg236-1 (the Basys 3 Artix-7). No IP cores
anywhere, on purpose - nothing to regenerate or version-match, the whole
design is the .sv files in this repo.

Scope was cut to stay finishable: the cipher only goes in the encrypt
direction (CTR mode doesn't need the other one), key expanded up front into
registers. docs/STATUS.md is the running
log of how it got built, including the wrong turns.

## what it is

![block diagram](docs/block_diagram.svg)

aes_core is the cipher: a 3 state FSM (idle/expand/round) around one copy of
subbytes/shiftrows/mixcolumns reused every cycle, with addroundkey inlined
as the xor it is. key_expand computes one round key per cycle and holds all
11 in registers, so the key is expanded once and blocks stream at 11 cycles
each - that is the reason key_load and start are separate controls instead
of one.

aes_axi_lite wraps it in 18 registers in a 128 byte aperture. The bridge
speaks six commands over serial and drives the wrapper as a real AXI master - it is the register map's "how software drives it"
sequence built in hardware. The board top adds a reset synchronizer, a
heartbeat led, and sticky error leds, because when the serial link is what
broke, leds are the only output left.

| command | what it does | answer |
|---|---|---|
| 'K' + 16 bytes | load a key | none |
| 'E' + 16 bytes | encrypt one block, ECB | 16 bytes |
| 'N' + 16 bytes | load the nonce and starting counter | none |
| 'C' + 16 bytes | encrypt or decrypt the next block, CTR mode | 16 bytes |
| 'S' | read STATUS | 1 byte |
| 'Z' | wipe the key | none |

### CTR mode

ECB encrypts every block by itself, so equal blocks come out equal and patterns
in the data survive. In CTR mode the core encrypts a counter instead and the data
gets xored with the result. The counter is different for every block, so the same
16 bytes never come out the same way twice. Doing it again with the same counter
undoes the xor, so it decrypts too, without building the inverse cipher.

It sits in aes_axi_lite, aes_core didn't change at all. The counter is a 96 bit
nonce plus a 32 bit count that goes up by itself, so software writes it once per
message. The one rule: never use a nonce twice with the same key.
docs/register_map.md says why, and what CTR mode doesn't protect against.

## register map

| offset    | name   | access | what it does                       |
|-----------|--------|--------|------------------------------------|
| 0x00      | CTRL   | rw     | KEY_LOAD / START / KEY_WIPE / CTR (write 1 to pulse), IRQ_EN |
| 0x04      | STATUS | ro     | KEY_READY, BUSY, DONE              |
| 0x08-0x14 | KEY0-3 | wo     | key, msb word first - reads 0, the key never comes back out |
| 0x18-0x24 | DIN0-3 | rw     | data in, msb word first            |
| 0x28-0x34 | DOUT0-3| ro     | data out - a holding register captured on the done edge, never the core's live state |
| 0x40-0x4C | CTR0-3 | rw     | nonce and block count for CTR mode |

Details, edge cases, and the word order convention are in
docs/register_map.md - it was written before the RTL and the RTL was built
to it. The short version of the contract: load a key once, then per block
write DIN, pulse START, poll DONE, read DOUT. START is dropped if no key is
loaded; both ctrl bits together means KEY_LOAD wins. KEY_WIPE beats both and
works at any time.

## how it's verified

The part of this project I actually care about. The full history is in
docs/STATUS.md; the rules that came out of it:

The python model is the judge for everything. aes_ref.py checks itself
against pycryptodome and the FIPS-197 appendix vectors, then generates the
vector files everything downstream reads - nothing in a testbench compares
against a value I typed in twice.

NIST's own answers are the judge of the judge. vectors/nist/ holds the
AESAVS known answer files for AES-128 ECB (GFSbox, KeySbox, VarKey, VarTxt,
straight from NIST's CAVP set), and gen_vectors.py refuses to write
aesavs_kat.txt unless the model agrees with all 284 encrypt vectors. GFSbox
and VarTxt hold the key at 0 and walk the plaintext, KeySbox and VarKey hold
the plaintext at 0 and walk the key, so between them every sbox input is hit
on both the data path and the key schedule. tb_aes_core runs all 284, and
host/board_kat.py --nist runs them on the board.

Every module has its own self checking testbench, verified bottom up before
anything was stacked on top: sbox against all 256 entries, key_expand
against all 11 Appendix A round keys (with two different keys, after
learning that reruns under the same key can pass on stale state), the round
function steps against per-step model output, then the core against the
FIPS KAT plus 1000 random vectors plus the 284 NIST AESAVS vectors plus key
reuse and reset recovery - 1290 blocks.

No testbench drives a DUT with its sibling. The uart_rx tb bit-bangs its
stimulus straight from the 8N1 definition and the uart_tx tb decodes with
its own bit-banged decoder - if rx were tested against tx, a shared
misunderstanding (lsb vs msb first) would cancel out and both would pass
wrong. Same reasoning at the bus: the AXI wrapper is tested by a hand
written BFM, but the protocol assertions watching the wires are written
from IHI 0022 A3.2, not from what my BFM happens to do, and the UART bridge
is a second, independently written AXI master run against the same slave
under the same assertions.

The key wipe is checked at the flops, not at the ports. A core that only
dropped KEY_READY would look exactly the same over the bus, so the tbs read the
registers directly: tb_aes_core wipes on every single cycle of a key load and
of an encryption, and tb_aes_uart_top sends 'Z' and goes through everything that
ever held the key, down to the serial receiver. All 19 bugs I planted in it were
caught, like leaving just one round key behind.

CTR mode is checked against the examples in NIST SP 800-38A and RFC 3686, then
random messages from the model (which has to agree with pycryptodome), including one
where the counter wraps. The tests write the counter once per message, so they only
pass if it really counts by itself. They also decrypt everything back, and try to
move the counter in every way that shouldn't work: START while busy, with no key,
with KEY_LOAD in the same write. I planted 26 bugs and 25 were caught. The last one
stored the CTR bit on every CTRL write instead of only on a START, and that can't
change anything because the bit is only looked at in the cycle START fires.

Coverage is measured, not assumed. tb_aes_axi_lite has covergroups on the
bus: every register region written and read (including writes to read only
and unmapped addresses), each byte enable pattern the tests depend on, every
CTRL encoding plus CTRL writes that land while the core is busy, all three
AW/W orderings, both response channels held off by the master, and the irq
in both states. The tb fails if any group is under 100%, so a test that
quietly stops reaching its case turns red instead of staying green.
Mutation testing (next) answers the opposite question - coverage says the
stimulus got there, mutation says the checks would notice if the RTL were
wrong once it did.

Everything is mutation tested. Break the RTL on purpose in a scratch copy
and the tb has to fail; a test that cannot fail is not a test. This is not
hypothetical rigor - a fresh eyes review partway through found 4 of 5
planted RTL bugs survived the then-current testbenches, all the same
disease (sticky status levels polled after the fact instead of watching
edges). The tbs were rebuilt until every mutant died, the assertions were
mutation tested too (an assertion that never fires is decoration), and the
one surviving mutant was proven functionally equivalent and documented
instead of hand-waved. Later rounds caught real RTL bugs before the board
ever saw them: DOUT exposing mid-round state, VALIDs held through reset,
and a bridge that would wedge the board on an 'E' with no key loaded.

The bus gets stressed, not just exercised. The wrapper answers combinationally,
so a stall injector hides VALID from the slave for random cycles - without
it, a master that dropped VALID early is untestable because READY is always
already there. Channel skew, delayed responses, and a randomized soak run
under multiple seeds.

The board demo is a diagnostic, not a victory lap. host/board_kat.py runs a
bring-up ladder ordered so the first failing rung names the broken path:
all-zero key and plaintext first (word order cannot matter), then plaintext
only, then key only, then both, then the FIPS KAT, then all 1000 random
vectors. On real hardware: 0 failures, from both the batch-built and the
gui-built bitstream.

## numbers

Post route on the xc7a35t-1: 2305 LUT (11.1% of the part), 2871 FF (6.9%), 1.5
BRAM (the four key expansion sboxes), zero DSP. 11 cycles per block, 10 cycles start-to-done latency, key
expansion ~11 cycles once per key. That is 128 bits every 110 ns, 1.16 Gb/s
of core throughput at 100 MHz (2.15 Gb/s at 185.2 MHz).

That is the core by itself. Over the bus every block also needs 4 DIN
writes, the START write, STATUS polls and 4 DOUT reads. tb_aes_axi_lite
times it: 39 cycles per block with a master that does one transaction at a
time, which is 0.33 Gb/s at 100 MHz. The bus is the bottleneck there, not
the cipher.

The board demo is limited
by the 115200 baud serial link long before the core, about 2.9 ms of
serial time per block (33 bytes at 10 bits each) against 0.11 us of
encryption.

Timing closes at the board's 100 MHz with 2.1 ns to spare (WNS +2.115 ns).
To see how fast it can really go, vivado/fmax_sweep.tcl tightens the clock and
reruns the whole flow:

| | fastest clock met | slowest path |
|---|---|---|
| before | 131.6 MHz | round counter -> round key mux -> sbox -> xor |
| after  | 185.2 MHz | sbox -> xor in key_expand, with the encrypt round right behind it |

The fix was noticing that the round key coming out of that mux is always the
one computed on the cycle before, so key_expand keeps it in a register and the
mux is gone. Same 10 cycles, 41% faster. It fails at 5.0 ns (200 MHz), so the
limit is about 185-190 MHz. docs/timing.md has the whole table and what the
numbers taught me about trusting failing runs over passing ones.

The vivado reports for this build are in docs/reports (I only took my laptop's
name and folder path out of them):

- [timing.rpt](docs/reports/timing.rpt): every constraint met at 100 MHz
- [fmax_185MHz.rpt](docs/reports/fmax_185MHz.rpt): the slowest paths of the
  5.4 ns run, all met
- [utilization.rpt](docs/reports/utilization.rpt): LUTs, FFs and BRAM
- [drc.rpt](docs/reports/drc.rpt): vivado's design rule check, 0 violations

## what it looks like running

![one block over the bus, round by round, and a wipe in the middle](docs/waveform.png)

This is tb_aes_axi_lite running the FIPS-197 example, so the states and round
keys can be checked against the tables in the standard. The top part is where the
39 clocks per block go: mostly bus traffic, and the software only finds out it's
done on its next STATUS read. The bottom part starts the same block again and
writes KEY_WIPE while it's running. scripts/plot_wave.py draws it from the
simulation's vcd file.

## trying it yourself, all in the gui

1. Tools > Run Tcl Script on vivado/create_project.tcl. only needed once,
   the project lands in vivado/aes128 (gitignored).
2. Run Simulation. the default sim top is tb_aes_uart_top - the whole board
   design simulated pin to pin, serial in to serial out. it prints PASS per
   test and one PASS at the end. to run any other testbench, right click it
   under Simulation Sources and Set as Top - they are all in the project and
   all self checking.
3. Run Synthesis -> Run Implementation -> Generate Bitstream.
4. Open Hardware Manager -> Open Target -> Auto Connect -> Program Device.
5. talk to the board:

       pip install pyserial
       python host/board_kat.py COM5        (whatever port the board got)

   that runs the bring-up ladder, the CTR messages and the key wipe; add --nist to run all 284 NIST AESAVS
   vectors, and --vectors 1000 to push every line of random_1000.txt through
   the board with the python model as the judge.

note: create_project.tcl enables post-place phys_opt_design on impl_1 so the
gui runs the same implementation steps as the batch script below. the
default gui strategy skips that step, and the setup slack at 100 MHz is a
few tenths of a ns depending on the run - not enough to give a whole
optimization step away.

## same thing without the gui

every testbench in xsim, with one PASS or FAIL line for each:

    vivado -mode batch -source vivado/run_all_tbs.tcl

or one at a time, from the repo root (each tb header has its exact compile line):

    xvlog -sv rtl/*.sv rtl/axi/*.sv rtl/uart/*.sv tb/tb_aes_uart_top.sv
    xelab tb_aes_uart_top -s top_sim
    xsim top_sim -R

bitstream and program, non-project mode (reports land in vivado/build):

    vivado -mode batch -source vivado/build_bitstream.tcl
    vivado -mode batch -source vivado/program.tcl

every testbench also runs under verilator (free, no vivado needed), which is
what CI runs on every push - the model check, a lint check of the rtl and all
11 tbs:

    ./sim/lint.sh                     (every warning on, any warning fails)
    ./sim/run_tbs.sh                  (or ./sim/run_tbs.sh tb_aes_core for one)

the few lint warnings that are fine (like awprot, which the spec wants and
nothing here uses) are listed in sim/lint.vlt with the reason.

it needs verilator 5.054 or newer. ubuntu's apt package (5.020) wakes the tb
threads at a different point in the clock edge than xsim does, so the AXI
BFM misses every handshake and hangs, and it has no covergroup support. CI
pulls a current verilator from conda-forge instead. xsim is still the main
simulator; this is the second opinion that runs on every push.

and the fmax sweep, one period per run:

    vivado -mode batch -source vivado/fmax_sweep.tcl -tclargs 7.6

## layout

    model/        python golden model + vector generator
    vectors/      generated test vectors (committed, so nothing to regenerate)
    vectors/nist/ NIST AESAVS known answer files, the one input not from my model
    rtl/          the core, rtl/axi/ the wrapper, rtl/uart/ uart + bridge
    tb/           one self checking testbench per module
    constraints/  basys3 pins + timing
    vivado/       project/build/program/fmax scripts
    sim/          verilator scripts CI runs (run_tbs.sh, lint.sh)
    host/         serial demo script
    docs/         register map, timing writeup, running log, vivado reports
    scripts/      draws docs/waveform.png from a simulation
