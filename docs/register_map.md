# Register map

The AXI4-Lite slave wrapper around aes_core. Writing this down before the RTL
so I'm not making it up as I go.

32-bit data bus, byte addressed, 128 byte aperture (so addr[6:2] picks the
register). Everything unused reads back 0. Writes to read only registers are
accepted and ignored. A slave is allowed to answer SLVERR there - I chose
OKAY-and-drop instead, since software is expected to poll STATUS and one
response path is less to get wrong.

Only addr[6:2] is decoded; anything above bit 6 is ignored because the
interconnect has already picked the window. If the wrapper is instantiated
with ADDR_WIDTH > 7 the map aliases every 128 bytes (0x80 is CTRL again).
(It was 64 bytes until CTR mode needed four more registers.)

AWPROT/ARPROT are present because AXI4-Lite requires them, and are ignored -
there's no privileged or secure distinction in this core.

| offset | name    | access | what it does           |
|--------|---------|--------|------------------------|
| 0x00   | CTRL    | rw     | kick off key expand / encrypt, wipe the key |
| 0x04   | STATUS  | ro     | key ready, busy, done  |
| 0x08   | KEY0    | wo     | key[127:96]            |
| 0x0C   | KEY1    | wo     | key[95:64]             |
| 0x10   | KEY2    | wo     | key[63:32]             |
| 0x14   | KEY3    | wo     | key[31:0]              |
| 0x18   | DIN0    | rw     | data in[127:96]        |
| 0x1C   | DIN1    | rw     | data in[95:64]         |
| 0x20   | DIN2    | rw     | data in[63:32]         |
| 0x24   | DIN3    | rw     | data in[31:0]          |
| 0x28   | DOUT0   | ro     | data out[127:96]       |
| 0x2C   | DOUT1   | ro     | data out[95:64]        |
| 0x30   | DOUT2   | ro     | data out[63:32]        |
| 0x34   | DOUT3   | ro     | data out[31:0]         |
| 0x40   | CTR0    | rw     | nonce[95:64]           |
| 0x44   | CTR1    | rw     | nonce[63:32]           |
| 0x48   | CTR2    | rw     | nonce[31:0]            |
| 0x4C   | CTR3    | rw     | block count, goes up by itself |

## CTRL (0x00)

| bit  | name     | access | what it does |
|------|----------|--------|--------------|
| 0    | KEY_LOAD | w1p    | expand the key currently in KEY0-3 |
| 1    | START    | w1p    | encrypt DIN0-3 with the loaded key |
| 2    | IRQ_EN   | rw     | let DONE drive the irq output |
| 3    | KEY_WIPE | w1p    | zero the key and everything made from it |
| 4    | CTR      | w1p    | set together with START: do this block in CTR mode |
| 31:5 | -        | ro     | reads 0 |

w1p means write 1 to pulse: the wrapper turns the write into a one cycle
pulse on aes_core's key_load / start / wipe and the bit reads back 0. Writing 0 does
nothing. I did it this way so software doesn't have to write the bit high and
then low again, which would be two AXI transactions and a race with done.

KEY_LOAD and START are both ignored while BUSY is high. START is also ignored
unless KEY_READY is high, since aes_core would just sit there. Nothing errors
out, the write is dropped - software is supposed to poll STATUS first.

If both bits are set in the same write, KEY_LOAD wins and START is dropped
(aes_core can't do both at once and key expansion is the one that has to
happen first anyway).

## CTR mode

START alone encrypts DIN by itself (ECB). The problem with that is equal blocks
give equal outputs, so patterns in the data show right through the encryption.

START and CTR together (write 0x12) encrypts CTR0-3 instead, and DOUT is that xor
DIN. Every block gets a different counter so equal blocks don't look equal anymore.
Then the counter goes up by one, so software writes it once per message.

- decrypting is the same operation. xor with the same thing twice and you're back
  where you started, so put the ciphertext in DIN with the same starting counter.
  that's how an encrypt only core gets to decrypt.
- only CTR3 counts, CTR0-2 never change. that's a 96 bit nonce and a 32 bit
  counter like RFC 3686 and GCM do it. past ffffffff it wraps to 0, so one nonce
  is good for 2^32 blocks (64 GiB). SP 800-38A lets you pick how many bits count,
  so other software (openssl's aes-128-ctr counts all 128) agrees with this until
  that wrap.
- never use the same nonce twice with the same key. two messages with the same
  counter values get xored with the same bits, and xoring the two ciphertexts then
  takes the encryption out completely. the core can't know what was used before, so
  this one is on the software. after a reset or a wipe CTR reads 0, so always write
  it before the first block.
- it hides the data but doesn't protect it from changes. flip a bit of the
  ciphertext and the same bit of the plaintext flips. that needs something like GCM
  on top.
- the CTR bit isn't stored, it goes with the START it's written with. a START that
  gets ignored (busy, no key, KEY_LOAD in the same write) doesn't move the counter,
  and neither does a normal block.
- DIN and CTR0-3 are copied when the block starts, so writing the next ones while
  it runs is fine.
- a message that isn't a multiple of 16 bytes doesn't need padding. fill up the last
  DIN with anything and throw those bytes of DOUT away.

## Wiping the key

KEY_WIPE is the one bit that also works while BUSY, and it wins over KEY_LOAD and
START. If you want the key gone, waiting for a block to finish is the wrong
answer. What it zeros:

- KEY0-3
- all 11 round keys, and the extra copy of the last one in key_expand. any single
  round key is enough to work backwards to the real key, so they all have to go
- the AES state in the core. right after round 0 it's plaintext ^ key
- DIN, DOUT and CTR. they aren't the key, but this way a wiped core reads the same as
  one that just came out of reset

It's done by the time the write response comes back. STATUS reads 0 after, so
START is ignored until there's a new key, and the next message has to write CTR
again. If it lands in the middle of a block,
that block never finishes and DONE never comes, so don't sit there polling for it.

A reset clears all of the same things. It didn't use to: KEY_READY went away but
the round keys were still in the flops.

This is about not leaving the key in the registers. It does nothing about someone
measuring power while the key is in use.

## STATUS (0x04)

| bit  | name      | access | what it does |
|------|-----------|--------|--------------|
| 0    | KEY_READY | ro     | round keys are expanded and valid |
| 1    | BUSY      | ro     | core is expanding or encrypting |
| 2    | DONE      | ro     | DOUT0-3 is valid |
| 31:3 | -         | ro     | reads 0 |

These are just aes_core's key_ready / busy / done brought out. DONE stays high
until the next START, same as the core, so software can poll it and then read
DOUT whenever it gets around to it. KEY_READY drops on KEY_LOAD and comes back
when the expansion finishes.

## DOUT (0x28-0x34)

DOUT is a holding register, not a live view of the core. aes_core drives its
ciphertext output straight off the state register, so the wrapper captures it
on the DONE edge instead of wiring it through. That means:

- before the first block finishes, DOUT reads 0 (not the X the raw state
  register would give in sim)
- during an encryption DOUT still holds the *previous* ciphertext, so a read
  that lands mid block gets a real earlier result rather than a half
  encrypted state
- DOUT is valid as soon as STATUS.DONE reads back set. The capture happens
  one cycle after the core's internal done, and a STATUS read can't get back
  to software in under about three cycles, so software can't outrun it.

Torn reads are still possible and software has to avoid them: DOUT0-3 are
four separate transactions, and if a block completes partway through that
sequence the four words come from two different blocks. My own testbench hit
this by accident - four back to back reads take ~14 cycles and a block only
takes 11. Read DOUT only after DONE and before starting the next block.

## Interrupt

irq is level high, `DONE & IRQ_EN`. Since DONE is cleared by the next START,
software clears the interrupt by starting the next block, or by clearing
IRQ_EN if it's done. No separate write-1-to-clear status register - felt like
overkill for a core with one interrupt source.

## Write only key

KEY0-3 are write only and always read back 0. (Changed after the first
version, which had them rw.) A crypto core that hands its key back over the
bus leaks it to every other master on the interconnect and to any software
bug that dumps the register space, so the key goes in and never comes out.
Software can't check what it wrote, and doesn't need to - KEY_READY says the
key was expanded and a known answer block says it was the right one. The
key is still sitting in plain flip flops inside the wrapper and the core;
this closes the bus path, not physical or side channel attacks.

## Word order

KEY0 is the *first* four bytes of the key as you'd write it in hex, i.e. for
the FIPS-197 Appendix A key 2b7e1516 28aed2a6 abf71588 09cf4f3c:

    KEY0 = 0x2b7e1516
    KEY1 = 0x28aed2a6
    KEY2 = 0xabf71588
    KEY3 = 0x09cf4f3c

so `{KEY0, KEY1, KEY2, KEY3}` is the 128 bit value aes_core wants. Same for
DIN and DOUT. This is the same MSB-first convention the python model and the
rest of the RTL use, so a hex string from the vector files drops straight in
without any byte swapping. Worth being explicit about because AXI is little
endian and it would be easy to end up mirrored.

## How software drives it

    write KEY0-3
    write CTRL.KEY_LOAD
    poll STATUS until KEY_READY
    for each block:
        write DIN0-3
        write CTRL.START
        poll STATUS until DONE   (or wait for the irq)
        read DOUT0-3

For CTR mode, write CTR0-3 once before the first block and write START and CTR (0x12)
instead of START.

When you're done with the key, write CTRL.KEY_WIPE.

The key only gets expanded once. That's the whole reason aes_core has separate
key_load and start.
