# timing

How fast the design actually goes, measured instead of estimated: tighten
the clock constraint and rerun the whole flow until routing gives up.
vivado/fmax_sweep.tcl does one period per invocation (fresh vivado process,
nothing shared between attempts) through the same synth / opt / place /
phys_opt / route steps as the real build. All numbers are post route,
xc7a35tcpg236-1 (the Basys 3 part, slowest speed grade), Vivado 2019.2.

The sweep was run 9/1. The key registers became write only on 12/21, which
removed the key readback mux, so the LUT count here is a bit higher than the
README's (2365). The sweep has not been rerun since.

Everything down to "the fix" is about that version of the design.

## results

| period  | clock     | WNS     | result |
|--------:|----------:|--------:|--------|
| 10.0 ns | 100.0 MHz | +0.566  | met - this is the board build |
|  8.5 ns | 117.6 MHz | +0.069  | met |
|  7.6 ns | 131.6 MHz | +0.015  | met |
|  7.0 ns | 142.9 MHz | -0.457  | failed |
|  6.0 ns | 166.7 MHz | -1.561  | failed |

So 131.6 MHz is demonstrated and the wall is between 7.46 ns (what the
7.0 ns failure implies the path needs) and 7.6 ns. Call it ~132 MHz.
The board runs at 100 MHz because that is the Basys 3 oscillator, with
comfortable margin.

Utilization does not move across the sweep: ~2410 LUT / 2470 FF, no BRAM,
no DSP.

## the critical path

The same path at every period, which is a result in itself - nothing else
ever gets close, so this one path is the design's ceiling:

    key_expand: rnd (round counter) -> round_keys mux -> sbox -> xor
                -> round_keys_reg

7 logic levels, and 75-80% of the delay is routing, not logic. The shape
makes sense: key_expand holds all 11 round keys in registers, and the
expansion step muxes the previous round key out by the round counter, runs
four bytes of it through the sbox (rotword/subword), and xors down the
words. The round counter fans out across the whole 128 bit mux select,
which is where the routing delay piles up - the worst path spends ~2 ns
just getting from the counter to the mux and from the mux to the sbox
luts.

If I wanted it faster: put a register between the mux and the sbox, so the
counter-to-mux and sbox-to-xor legs are separate cycles. That is the maybe
item on the checklist (a pipelined comparison). It would cost one cycle
per round of key expansion - key_load goes from 10 cycles to ~20 - and
nothing during encryption, since the encryption path reads round keys that
are already sitting in registers. Worth doing only as an experiment, the
board only has a 100 MHz oscillator anyway.

## the fix (12/21)

The register between the mux and the sbox would have cost a cycle per round.
There's a cheaper way: the round key coming out of that mux is always the one
that was computed on the cycle before. So key_expand now keeps a second copy of
the last round key in its own register (prev) and the sboxes read that. No
mux, no counter in the path, and key expansion still takes 10 cycles.

    before:  rnd -> 11 to 1 mux -> sbox -> xor -> round_keys_reg
    after:   prev ----------------> sbox -> xor -> prev / round_keys_reg

Both versions swept on the same day, same script, same Vivado:

| period  | clock     | before | after  |
|--------:|----------:|-------:|-------:|
|  7.6 ns | 131.6 MHz | +0.056 |        |
|  7.0 ns | 142.9 MHz | -0.701 |        |
|  6.6 ns | 151.5 MHz |        | +0.199 |
|  6.2 ns | 161.3 MHz |        | +0.358 |
|  5.8 ns | 172.4 MHz |        | +0.160 |
|  5.4 ns | 185.2 MHz |        | +0.113 |
|  5.0 ns | 200.0 MHz |        | -0.292 |
|  4.6 ns | 217.4 MHz |        | -0.454 |

(WNS in ns.) So 131.6 -> 185.2 MHz, 41% faster. 5.0 ns failed by 0.292, which
says the path needs about 5.29 ns, so the wall is somewhere between 185 and
189 MHz.

What the slowest path is now depends on how hard it's pushed:

- 6.6 to 5.8 ns: the reset, going out to flops all over the chip. zero logic
  levels, over 90% routing. vivado had no reason to do better, it met timing.
- 5.4 ns and under: key_expand again, but the short version, prev -> sbox ->
  xor, 4-5 logic levels instead of 7. At 4.6 ns the encrypt round
  (state_reg -> sbox -> mixcolumns -> state_reg) is only 0.08 ns behind it.

That second one is why this is a good place to stop. The two halves of the
design are about equally slow now, so going faster means pipelining both of
them, and the encrypt round can't be pipelined without spending more cycles
per block.

Board build, before and after:

|      | before | after |
|------|-------:|------:|
| LUT  | 2365   | 1863  |
| FF   | 2471   | 2602  |
| BRAM | 0      | 1.5   |

The BRAM was a surprise. A register right in front of a lookup table is
exactly what a block RAM is, so once prev was there Vivado moved the four key
expansion sboxes into block RAM by itself (3 of the half size ones). It only
does that when there's time to spare, like the 100 MHz board build. From 5.8 ns
down they're back in LUTs, because a block RAM is slower to read. The 16
sboxes in the encrypt path are always LUTs.

## what the key wipe cost

The wipe gives every key and state flop one more way to be cleared, so I
reran the board build and the 5.4 ns point with it in:

|               | before | with the wipe |
|---------------|-------:|--------------:|
| LUT           | 1863   | 2017          |
| FF            | 2602   | 2606          |
| BRAM          | 1.5    | 1.5           |
| WNS at 100 MHz| +2.516 | +2.462        |
| WNS at 5.4 ns | +0.113 | +0.181        |

About 150 LUTs, and 185.2 MHz still passes. The 5.4 ns slack going up isn't
the wipe making it faster, that's just run to run variance. I didn't rerun
5.0 ns with the wipe in.

## what CTR mode cost

|               | before | with CTR mode |
|---------------|-------:|--------------:|
| LUT           | 2017   | 2305          |
| FF            | 2606   | 2871          |
| BRAM          | 1.5    | 1.5           |
| WNS at 100 MHz| +2.462 | +2.115        |
| WNS at 5.4 ns | +0.181 | +0.053        |

256 of the 265 new flops are the counter and the copy of DIN. 185.2 MHz still
passes and the slowest path is still the sbox in key_expand, not the counter.
That's what the 32 bit counter was for, a 128 bit one has a carry chain four times
as long. I didn't rerun 5.0 ns, it already failed before this.

## notes on the measurement, learned the hard way

- Slack from a run that met timing understates what the design can do.
  Vivado stops optimizing once the constraint is met, so +0.069 at 8.5 ns
  reads like the edge and is not - 7.6 ns went on to pass. The failing
  runs are the honest data points: extrapolating from the 6 ns failure
  (6.0 + 1.561 = 7.56 ns) predicted the floor almost exactly.
- Run to run variance is real. The same design at 10 ns closed with
  +0.566 from the batch script and +0.194 from the project flow - same
  rtl, same constraints, same steps, different placement seed. Quote
  ranges, not single numbers.
- Two bugs in fmax_sweep.tcl before it told the truth, both in the log
  (9/1): create_clock can't call get_ports before synth_design in
  non-project mode (no design open yet - the override lives in a
  generated xdc instead, which is evaluated at synth time), and the
  override xdc needs the period in its filename or two parallel sweeps
  read whichever file was written last. The tell for the second one was
  a "6 ns" run and a "7 ns" run returning bit-identical WNS.
