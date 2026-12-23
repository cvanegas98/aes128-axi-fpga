"""Draws docs/waveform.png from a simulation of the axi wrapper.

1. build tb_aes_axi_lite and run it with +wave, that saves wave.vcd. in
   verilator (from the repo root, 5.054 or newer):
     mkdir -p sim/build/wave
     verilator --binary --timing --assert --trace -Wno-fatal -Wno-lint \\
       -Wno-style --Mdir sim/build/wave --top-module tb_aes_axi_lite -o sim \\
       rtl/*.sv rtl/axi/*.sv tb/tb_aes_axi_lite.sv
     (cd sim/build/wave && ./sim +wave)
2. python scripts/plot_wave.py sim/build/wave/wave.vcd

every value in the picture comes from the vcd, only the text is added here.
gtkwave opens the same file. (needs matplotlib)
"""

import os
import sys

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt

REPO = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
BLUE, ORANGE, GRAY, INK = "#2a78d6", "#eb6834", "#8a8983", "#33322e"

REGS = {0x00: "CTRL", 0x04: "STATUS"}
for i in range(4):
    REGS[0x08 + 4 * i] = "KEY%d" % i
    REGS[0x18 + 4 * i] = "DIN%d" % i
    REGS[0x28 + 4 * i] = "DOUT%d" % i

CORE = "u_aes_core."
KEYS = ["key_w[%d]" % i for i in range(4)]
NAMES = ["s_axi_aclk", "s_axi_awvalid", "s_axi_awready", "s_axi_awaddr", "s_axi_wdata",
         "s_axi_bvalid", "s_axi_bready", "s_axi_arvalid", "s_axi_arready", "s_axi_araddr",
         "s_axi_rvalid", "s_axi_rready", "s_axi_rdata",
         "start", "wipe", "busy", "done", "dout_r",
         CORE + "rnd", CORE + "state_reg", CORE + "round_keys"] + KEYS


def load(path):
    """value of every signal in NAMES, just before each rising edge of clk"""
    ids, scope, clocks = {}, [], []
    now = {n: 0 for n in NAMES}
    before = dict(now)          # values at the end of the last time step
    with open(path) as f:
        for line in f:
            t = line.split()
            if not t:
                continue
            if t[0] == "$scope":
                scope.append(t[2])
            elif t[0] == "$upscope":
                scope.pop()
            elif t[0] == "$var":
                if "dut" in scope:
                    inside = scope[scope.index("dut") + 1:]
                    name = ".".join(inside + [t[4]])
                    if name in now:
                        ids.setdefault(t[3], []).append(name)
            elif t[0][0] == "#":
                before = dict(now)
            elif t[0][0] in "01xzb" and ids:
                if t[0][0] == "b":
                    val, i = t[0][1:], t[1]
                else:
                    val, i = t[0][0], t[0][1:]
                for name in ids.get(i, []):
                    if name == "s_axi_aclk" and val == "1":
                        clocks.append(before)
                    now[name] = int(val.replace("x", "0").replace("z", "0"), 2)
    return clocks


def trace(ax, y, vals, x0):
    """one digital signal, 0.6 tall"""
    xs, ys = [], []
    for k, v in enumerate(vals):
        xs += [x0 + k, x0 + k + 1]
        ys += [y + 0.6 * v] * 2
    ax.plot(xs, ys, color=INK, lw=1.4, solid_joinstyle="miter")


def box(ax, x0, x1, y, h, text, color=BLUE, size=8.5, mono=False):
    ax.add_patch(plt.Rectangle((x0 + 0.05, y), x1 - x0 - 0.1, h, lw=0, color=color, alpha=0.28))
    ax.text((x0 + x1) / 2, y + h / 2, text, ha="center", va="center", fontsize=size,
            color=INK, family="monospace" if mono else None, linespacing=1.25)


def finish(ax, x0, x1, y1, ticks, title, xlabel):
    ax.set_xlim(x0, x1)
    ax.set_ylim(-0.2, y1)
    ax.set_yticks([t for t, _ in ticks], [n for _, n in ticks], fontsize=8.5)
    ax.tick_params(length=0, colors=INK, labelsize=8.5)
    for s in ax.spines.values():
        s.set_visible(False)
    ax.set_title(title, loc="left", fontsize=10.5, color=INK, fontweight="bold")
    ax.set_xlabel(xlabel, fontsize=8.5, color=INK)


def transfers(c, a, b, valid, resp, addr):
    """(first clock, last clock, register, clock index of the response)"""
    out, k = [], a
    while k < b:
        if c[k]["s_axi_%svalid" % valid]:
            e = k
            while not (c[e]["s_axi_%svalid" % resp] and c[e]["s_axi_%sready" % resp]):
                e += 1
            out.append((k, e + 1, REGS[c[k][addr]], e))
            k = e
        k += 1
    return out


def words(v, n=4):
    """128 bits as 4 lines of 8 hex digits"""
    return "\n".join("%08x" % (v >> (96 - 32 * i) & 0xffffffff) for i in range(n))


def round_key(clock, i):
    return clock[CORE + "round_keys"] >> (128 * i) & (2 ** 128 - 1)


def bus(ax, c, a, b):
    """one block the way software sees it"""
    for s, e, reg, _ in transfers(c, a, b, "aw", "b", "s_axi_awaddr"):
        box(ax, s - a, e - a, 3.3, 0.8, "START" if reg == "CTRL" else reg)
    for s, e, reg, r in transfers(c, a, b, "ar", "r", "s_axi_araddr"):
        early = reg == "STATUS" and not c[r]["s_axi_rdata"] >> 2 & 1
        box(ax, s - a, e - a, 2.2, 0.8, "not\ndone" if early else "done" if reg == "STATUS" else reg,
            ORANGE if early else BLUE, 7.5 if reg == "STATUS" else 8.5)
    trace(ax, 1.1, [c[k]["busy"] for k in range(a, b)], 0)
    trace(ax, 0, [c[k]["done"] for k in range(a, b)], 0)
    finish(ax, 0, b - a, 4.3,
           [(3.7, "writes"), (2.6, "reads"), (1.4, "core busy"), (0.3, "done")],
           "1. one block over the axi bus takes %d clocks. the cipher only needs %d of them"
           % (b - a, sum(c[k]["busy"] or c[k]["start"] for k in range(a, b))),
           "clocks since the first write")


def rounds(ax, c, s):
    """the clocks of one encryption, state and round key in hex"""
    n = 12
    trace(ax, 5.2, [c[s + k]["start"] for k in range(n)], 0)
    trace(ax, 4.3, [c[s + k]["busy"] for k in range(n)], 0)
    trace(ax, 0, [c[s + k]["done"] for k in range(n)], 0)
    for k in range(1, n):
        now = c[s + k]
        last = now["done"]
        if not last:
            box(ax, k, k + 1, 0.8, 1.2, words(round_key(now, now[CORE + "rnd"])), GRAY, 7.5, True)
        box(ax, k, k + 1, 2.2, 1.2, words(now[CORE + "state_reg"]), ORANGE if last else BLUE, 7.5, True)
        ax.text(k + 0.5, 3.75, "answer" if last else "round %d" % now[CORE + "rnd"],
                ha="center", va="center", fontsize=8.5, color=INK)
    finish(ax, 0, n, 6,
           [(5.5, "start"), (4.6, "core busy"), (2.8, "state"), (1.4, "round key\nused"), (0.3, "done")],
           "2. inside the cipher, one round per clock. this is the example from FIPS-197",
           "clocks since start")


def wiped(ax, c, w):
    """the same block again, wiped in the middle of it"""
    a, b = w - 4, w + 4
    trace(ax, 5.2, [c[k]["wipe"] for k in range(a, b)], a - w)
    trace(ax, 4.3, [c[k]["busy"] for k in range(a, b)], a - w)
    for k in range(a, b):
        now, x = c[k], k - w
        key = sum(now[n] << (96 - 32 * i) for i, n in enumerate(KEYS))
        left = sum(round_key(now, i) != 0 for i in range(11))
        for y, v in ((2.9, key), (0, now[CORE + "state_reg"])):
            box(ax, x, x + 1, y, 1.2, words(v), BLUE if v else GRAY, 8, True)
        box(ax, x, x + 1, 1.5, 1.1, "%d of 11\nnot zero" % left, BLUE if left else GRAY, 8.5)
    finish(ax, a - w, b - w, 6,
           [(5.5, "wipe"), (4.6, "core busy"), (3.5, "KEY0-3"), (2.05, "round keys"), (0.6, "state")],
           "3. the same block, wiped in the middle. one clock later there's no key left",
           "clocks since the wipe")


def main():
    c = load(sys.argv[1])
    # the first DIN0 write of each block, and the start and wipe pulses
    first = [k for k in range(1, len(c)) if c[k]["s_axi_awvalid"]
             and not c[k - 1]["s_axi_awvalid"] and REGS[c[k]["s_axi_awaddr"]] == "DIN0"]
    start = [k for k in range(len(c)) if c[k]["start"]]
    wipe = [k for k in range(len(c)) if c[k]["wipe"]]

    fig, ax = plt.subplots(3, 1, figsize=(11, 11), height_ratios=[0.72, 1.1, 1.1])
    bus(ax[0], c, first[0], first[1])
    rounds(ax[1], c, start[0])
    wiped(ax[2], c, wipe[0])
    fig.tight_layout(h_pad=1.8)
    fig.savefig(os.path.join(REPO, "docs", "waveform.png"), dpi=130)
    print("saved docs/waveform.png, %d clocks per block" % (first[1] - first[0]))


if __name__ == "__main__":
    main()
