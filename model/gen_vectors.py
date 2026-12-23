"""Generates the test vector files the SystemVerilog testbenches read.

Writes into vectors/:
  sbox.txt               - the 256 sbox values (for the sbox tb)
  fips197_kat.txt        - the FIPS-197 Appendix B known answer vector
  fips197_roundkeys.txt  - 11 round keys for the Appendix A key (for the key_expand tb)
  roundkeys2.txt         - 11 round keys for the Appendix C.1 key, so the
                           key_expand tb's second run uses a different key
  random_1000.txt        - random vectors, seeded so the files are reproducible
  roundstep.txt          - per-step vectors for the subbytes/shiftrows/mixcolumns tbs
  aesavs_kat.txt         - every AES-128 ECB encrypt vector from the NIST AESAVS
                           known answer files in vectors/nist/ (GFSbox, KeySbox,
                           VarKey, VarTxt - 284 vectors)
  ctr.txt                - CTR mode messages: the NIST SP 800-38A and RFC 3686
                           examples, one that wraps the counter, then random ones

Vector file format is one vector per line, three 32-digit hex values:
  <key> <plaintext> <ciphertext>
which the testbench reads with $fscanf(fd, "%h %h %h", key, pt, ct).

The roundkeys file is just 11 lines of 32-digit hex, rk[0] (= the key) first.

roundstep.txt is four 32-digit hex values per line:
  <state> <subbytes(state)> <shiftrows(state)> <mixcolumns(state)>
each transform applied to the same input state independently, so one file
covers all three module testbenches.

ctr.txt is one block per line, <new> <key> <counter> <in> <out>. new is 1 on the
first block of a message, that's when the tb loads the key and the counter.

usage: python gen_vectors.py [-n N] [--seed S]
"""

import argparse
import random
import re
from pathlib import Path

from aes_ref import SBOX, ctr_crypt, encrypt_block, expand_key, mix_columns, shift_rows, sub_bytes

FIPS_KEY = "2b7e151628aed2a6abf7158809cf4f3c"
FIPS_PT = "3243f6a8885a308d313198a2e0370734"
FIPS_CT = "3925841d02dc09fbdc118597196a0b32"

# CTR examples from the standards: key, first counter block, plaintext, ciphertext
CTR_KATS = [
    # NIST SP 800-38A, F.5.1
    ("2b7e151628aed2a6abf7158809cf4f3c", "f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff",
     "6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e51"
     "30c81c46a35ce411e5fbc1191a0a52eff69f2445df4f9b17ad2b417be66c3710",
     "874d6191b620e3261bef6864990db6ce9806f66b7970fdff8617187bb9fffdff"
     "5ae4df3edbd5d35e5b4f09020db03eab1e031dda2fbe03d1792170a0f3009cee"),
    # RFC 3686, test vectors 1 and 2
    ("ae6852f8121067cc4bf7a5765577f39e", "00000030000000000000000000000001",
     "53696e676c6520626c6f636b206d7367", "e4095d4fb7a7b3792d6175a3261311b8"),
    ("7e24067817fae0d743d6ce1f32539163", "006cb6dbc0543b59da48d90b00000001",
     "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f",
     "5104a106168a72d9790d41ee8edad388eb2e1efc46da57c8fce630df9141be28"),
]

# vectors/ dir next to model/
VECTORS_DIR = Path(__file__).resolve().parent.parent / "vectors"


AESAVS_SETS = ["GFSbox", "KeySbox", "VarKey", "VarTxt"]


def read_aesavs(path):
    """(key, pt, ct) for every vector in the [ENCRYPT] section of a NIST
    .rsp file. The [DECRYPT] half is skipped - this core only encrypts."""
    vecs, section, cur = [], None, {}
    for line in path.read_text().splitlines():
        line = line.strip()
        if line.startswith("["):
            section = line
            continue
        m = re.match(r"(KEY|PLAINTEXT|CIPHERTEXT) = ([0-9a-fA-F]+)$", line)
        if section == "[ENCRYPT]" and m:
            cur[m.group(1)] = bytes.fromhex(m.group(2))
            if len(cur) == 3:
                vecs.append((cur["KEY"], cur["PLAINTEXT"], cur["CIPHERTEXT"]))
                cur = {}
    return vecs


def vector_line(key, pt):
    ct = encrypt_block(key, pt)  # encrypt_block asserts against pycryptodome
    return f"{key.hex()} {pt.hex()} {ct.hex()}"


def ctr_lines(key, ctr, data):
    """the ctr.txt lines for one message"""
    out = ctr_crypt(key, ctr, data)
    count = int.from_bytes(ctr[12:], "big")
    lines = []
    for i in range(0, len(data), 16):
        block = ctr[:12] + ((count + i // 16) % 2**32).to_bytes(4, "big")
        lines.append(f"{int(i == 0)} {key.hex()} {block.hex()} "
                     f"{data[i:i + 16].hex()} {out[i:i + 16].hex()}")
    return lines


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("-n", type=int, default=1000, help="number of random vectors")
    ap.add_argument("--seed", type=int, default=1, help="rng seed")
    args = ap.parse_args()

    VECTORS_DIR.mkdir(exist_ok=True)

    # sbox table, one hex byte per line, for $readmemh in the sbox tb
    (VECTORS_DIR / "sbox.txt").write_text("".join(f"{b:02x}\n" for b in SBOX))
    print("wrote sbox.txt")

    # FIPS-197 known answer vector
    kat = vector_line(bytes.fromhex(FIPS_KEY), bytes.fromhex(FIPS_PT))
    assert kat.split()[2] == FIPS_CT
    (VECTORS_DIR / "fips197_kat.txt").write_text(kat + "\n")
    print("wrote fips197_kat.txt")

    # round keys for the key_expand testbench
    rks = expand_key(bytes.fromhex(FIPS_KEY))
    (VECTORS_DIR / "fips197_roundkeys.txt").write_text("".join(rk.hex() + "\n" for rk in rks))
    print("wrote fips197_roundkeys.txt")

    # second round key set (the appendix c.1 key) for the key_expand tb's
    # restart test. both runs using the same key meant a restart that quietly
    # kept the old keys still passed, so run 2 needs different expected values.
    rks2 = expand_key(bytes.fromhex("000102030405060708090a0b0c0d0e0f"))
    (VECTORS_DIR / "roundkeys2.txt").write_text("".join(rk.hex() + "\n" for rk in rks2))
    print("wrote roundkeys2.txt")

    # random vectors, plus a few edge cases first (all 0s, all FFs, counting)
    rng = random.Random(args.seed)
    edge = [bytes(16), bytes([0xFF] * 16), bytes(range(16))]
    lines = [vector_line(k, p) for k in edge for p in edge]
    while len(lines) < args.n:
        lines.append(vector_line(rng.randbytes(16), rng.randbytes(16)))
    (VECTORS_DIR / f"random_{args.n}.txt").write_text("\n".join(lines[:args.n]) + "\n")
    print(f"wrote random_{args.n}.txt (seed={args.seed})")

    # NIST AESAVS known answer vectors. these are the one input in the repo
    # that does not come from my model - the expected ciphertext is NIST's,
    # and the model has to agree with every one of them before the file is
    # written, so this checks the model as much as it feeds the tbs.
    avs_lines = []
    for name in AESAVS_SETS:
        vecs = read_aesavs(VECTORS_DIR / "nist" / f"ECB{name}128.rsp")
        for key, pt, ct in vecs:
            line = vector_line(key, pt)
            assert line.split()[2] == ct.hex(), f"model disagrees with NIST {name}: {line}"
            avs_lines.append(line)
        print(f"  {name}: {len(vecs)} encrypt vectors, model agrees")
    (VECTORS_DIR / "aesavs_kat.txt").write_text("\n".join(avs_lines) + "\n")
    print(f"wrote aesavs_kat.txt ({len(avs_lines)} vectors)")

    # per-step vectors for the round function modules. same edge cases, plus
    # the round 1 input state from appendix b so I can eyeball the tb output
    # against the spec table, then random states
    states = edge + [bytes.fromhex("193de3bea0f4e22b9ac68d2ae9f84808")]
    while len(states) < 500:
        states.append(rng.randbytes(16))
    step_lines = []
    for s in states:
        s = list(s)
        step_lines.append(f"{bytes(s).hex()} {bytes(sub_bytes(s)).hex()} "
                          f"{bytes(shift_rows(s)).hex()} {bytes(mix_columns(s)).hex()}")
    (VECTORS_DIR / "roundstep.txt").write_text("\n".join(step_lines) + "\n")
    print("wrote roundstep.txt")

    # CTR mode. the standards' own examples first and the model has to match them
    lines = []
    for key, ctr, pt, ct in CTR_KATS:
        key, ctr, pt = bytes.fromhex(key), bytes.fromhex(ctr), bytes.fromhex(pt)
        assert ctr_crypt(key, ctr, pt).hex() == ct
        lines += ctr_lines(key, ctr, pt)
    # the counter wraps in the middle of this one. the nonce is all ones, so if the
    # carry ever leaked into it every bit would flip
    lines += ctr_lines(rng.randbytes(16), bytes.fromhex("ff" * 15 + "fe"), rng.randbytes(64))
    for _ in range(20):
        lines += ctr_lines(rng.randbytes(16), rng.randbytes(16), rng.randbytes(16 * rng.randint(1, 8)))
    (VECTORS_DIR / "ctr.txt").write_text("\n".join(lines) + "\n")
    print(f"wrote ctr.txt ({len(lines)} blocks)")


if __name__ == "__main__":
    main()
