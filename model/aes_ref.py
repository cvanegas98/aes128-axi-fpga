"""AES-128 encrypt reference model (FIPS-197), plus CTR mode on top of it.

Golden model for checking the RTL. I implemented the algorithm from the spec
instead of just calling pycryptodome because I need the round keys and the
state after every round step to debug key_expand.sv and the round function
against the tables in FIPS-197 Appendix A/B. Every encryption still gets
compared against pycryptodome so I know this model itself is correct.

Run this file directly to run the FIPS-197 known answer test.

State bytes follow the FIPS-197 layout: byte i of the block is state[r][c]
with r = i % 4, c = i // 4. I just keep the state as a flat 16-byte list in
block order, so each column is 4 consecutive bytes.
"""

from Crypto.Cipher import AES
from Crypto.Util import Counter

SBOX = [
    0x63, 0x7C, 0x77, 0x7B, 0xF2, 0x6B, 0x6F, 0xC5, 0x30, 0x01, 0x67, 0x2B, 0xFE, 0xD7, 0xAB, 0x76,
    0xCA, 0x82, 0xC9, 0x7D, 0xFA, 0x59, 0x47, 0xF0, 0xAD, 0xD4, 0xA2, 0xAF, 0x9C, 0xA4, 0x72, 0xC0,
    0xB7, 0xFD, 0x93, 0x26, 0x36, 0x3F, 0xF7, 0xCC, 0x34, 0xA5, 0xE5, 0xF1, 0x71, 0xD8, 0x31, 0x15,
    0x04, 0xC7, 0x23, 0xC3, 0x18, 0x96, 0x05, 0x9A, 0x07, 0x12, 0x80, 0xE2, 0xEB, 0x27, 0xB2, 0x75,
    0x09, 0x83, 0x2C, 0x1A, 0x1B, 0x6E, 0x5A, 0xA0, 0x52, 0x3B, 0xD6, 0xB3, 0x29, 0xE3, 0x2F, 0x84,
    0x53, 0xD1, 0x00, 0xED, 0x20, 0xFC, 0xB1, 0x5B, 0x6A, 0xCB, 0xBE, 0x39, 0x4A, 0x4C, 0x58, 0xCF,
    0xD0, 0xEF, 0xAA, 0xFB, 0x43, 0x4D, 0x33, 0x85, 0x45, 0xF9, 0x02, 0x7F, 0x50, 0x3C, 0x9F, 0xA8,
    0x51, 0xA3, 0x40, 0x8F, 0x92, 0x9D, 0x38, 0xF5, 0xBC, 0xB6, 0xDA, 0x21, 0x10, 0xFF, 0xF3, 0xD2,
    0xCD, 0x0C, 0x13, 0xEC, 0x5F, 0x97, 0x44, 0x17, 0xC4, 0xA7, 0x7E, 0x3D, 0x64, 0x5D, 0x19, 0x73,
    0x60, 0x81, 0x4F, 0xDC, 0x22, 0x2A, 0x90, 0x88, 0x46, 0xEE, 0xB8, 0x14, 0xDE, 0x5E, 0x0B, 0xDB,
    0xE0, 0x32, 0x3A, 0x0A, 0x49, 0x06, 0x24, 0x5C, 0xC2, 0xD3, 0xAC, 0x62, 0x91, 0x95, 0xE4, 0x79,
    0xE7, 0xC8, 0x37, 0x6D, 0x8D, 0xD5, 0x4E, 0xA9, 0x6C, 0x56, 0xF4, 0xEA, 0x65, 0x7A, 0xAE, 0x08,
    0xBA, 0x78, 0x25, 0x2E, 0x1C, 0xA6, 0xB4, 0xC6, 0xE8, 0xDD, 0x74, 0x1F, 0x4B, 0xBD, 0x8B, 0x8A,
    0x70, 0x3E, 0xB5, 0x66, 0x48, 0x03, 0xF6, 0x0E, 0x61, 0x35, 0x57, 0xB9, 0x86, 0xC1, 0x1D, 0x9E,
    0xE1, 0xF8, 0x98, 0x11, 0x69, 0xD9, 0x8E, 0x94, 0x9B, 0x1E, 0x87, 0xE9, 0xCE, 0x55, 0x28, 0xDF,
    0x8C, 0xA1, 0x89, 0x0D, 0xBF, 0xE6, 0x42, 0x68, 0x41, 0x99, 0x2D, 0x0F, 0xB0, 0x54, 0xBB, 0x16,
]

RCON = [0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80, 0x1B, 0x36]


def expand_key(key):
    """Expand a 16-byte key into the 11 round keys (16 bytes each)."""
    assert len(key) == 16
    w = [list(key[4 * i:4 * i + 4]) for i in range(4)]
    for i in range(4, 44):
        temp = list(w[i - 1])
        if i % 4 == 0:
            temp = temp[1:] + temp[:1]      # RotWord
            temp = [SBOX[b] for b in temp]  # SubWord
            temp[0] ^= RCON[i // 4 - 1]
        w.append([a ^ b for a, b in zip(w[i - 4], temp)])
    # group the words back into 16-byte round keys
    return [bytes(b for word in w[4 * r:4 * r + 4] for b in word) for r in range(11)]


def sub_bytes(s):
    return [SBOX[b] for b in s]


def shift_rows(s):
    # row r rotates left by r (state[r][c] = s[r + 4c])
    return [s[(i + 4 * (i % 4)) % 16] for i in range(16)]


def xtime(b):
    # multiply by 2 in GF(2^8)
    b <<= 1
    if b & 0x100:
        b ^= 0x11B
    return b


def mix_columns(s):
    out = []
    for c in range(4):
        col = s[4 * c:4 * c + 4]
        for r in range(4):
            # 2*col[r] + 3*col[r+1] + col[r+2] + col[r+3]
            out.append(xtime(col[r]) ^ xtime(col[(r + 1) % 4]) ^ col[(r + 1) % 4]
                       ^ col[(r + 2) % 4] ^ col[(r + 3) % 4])
    return out


def add_round_key(s, rk):
    return [a ^ b for a, b in zip(s, rk)]


def encrypt_block(key, pt, trace=False):
    """Encrypt one 16-byte block. If trace=True, also return a list of
    (label, state) pairs matching the FIPS-197 Appendix B round table."""
    assert len(key) == 16 and len(pt) == 16
    rks = expand_key(key)
    log = []

    s = add_round_key(list(pt), rks[0])
    log.append(("round 0 addroundkey", bytes(s)))
    for rnd in range(1, 11):
        s = sub_bytes(s)
        log.append((f"round {rnd} subbytes", bytes(s)))
        s = shift_rows(s)
        log.append((f"round {rnd} shiftrows", bytes(s)))
        if rnd < 10:  # last round has no mixcolumns
            s = mix_columns(s)
            log.append((f"round {rnd} mixcolumns", bytes(s)))
        s = add_round_key(s, rks[rnd])
        log.append((f"round {rnd} addroundkey", bytes(s)))
    ct = bytes(s)

    # double check against pycryptodome
    ref = AES.new(key, AES.MODE_ECB).encrypt(pt)
    assert ct == ref, f"model disagrees with pycryptodome: {ct.hex()} vs {ref.hex()}"

    if trace:
        return ct, log
    return ct


def ctr_crypt(key, ctr, data):
    """CTR mode, the same function encrypts and decrypts: encrypt a counter that
    goes up by one per block and xor that with the data. ctr is the first 16 byte
    counter block. Only its last 4 bytes count (and wrap), like the RTL."""
    nonce, count = ctr[:12], int.from_bytes(ctr[12:], "big")
    out = b""
    for i in range(0, len(data), 16):
        ks = encrypt_block(key, nonce + count.to_bytes(4, "big"))
        out += bytes(a ^ b for a, b in zip(data[i:i + 16], ks))
        count = (count + 1) % 2**32

    # same check as encrypt_block, pycryptodome has to agree
    c = Counter.new(32, prefix=nonce, initial_value=int.from_bytes(ctr[12:], "big"),
                    allow_wraparound=True)
    ref = AES.new(key, AES.MODE_CTR, counter=c).encrypt(data)
    assert out == ref, f"model disagrees with pycryptodome in CTR: {out.hex()} vs {ref.hex()}"
    return out


def self_test():
    # FIPS-197 Appendix A/B known answer test
    key = bytes.fromhex("2b7e151628aed2a6abf7158809cf4f3c")
    pt = bytes.fromhex("3243f6a8885a308d313198a2e0370734")

    rks = expand_key(key)
    assert rks[1].hex() == "a0fafe1788542cb123a339392a6c7605"
    assert rks[10].hex() == "d014f9a8c9ee2589e13f0cc8b6630ca6"

    ct, log = encrypt_block(key, pt, trace=True)
    assert ct.hex() == "3925841d02dc09fbdc118597196a0b32", ct.hex()

    print("round keys (FIPS-197 Appendix A):")
    for i, rk in enumerate(rks):
        print(f"  rk[{i:2}] = {rk.hex()}")
    print()
    print("round trace (FIPS-197 Appendix B):")
    for label, state in log:
        print(f"  {label:22} {state.hex()}")
    print()
    print("ciphertext =", ct.hex())
    print("PASS")


if __name__ == "__main__":
    self_test()
