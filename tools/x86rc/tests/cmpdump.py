#!/usr/bin/python3
"""cmpdump.py - compare two dumps of the x86rc instruction test (tests/gen_insn.py).

  cmpdump.py --meta insn.meta NATIVE.bin RC.bin

Both files hold one 464-byte record per case (layout in gen_insn.py). A case's flags are compared only where its
meta "flags" mask says they are defined, the x87 slot only when meta "x87" is true, and then as a float32 within
1 ulp; everything else is compared exactly. Prints one `FAIL case N <form> (<text>): <field> native=.. rc=..` line
per mismatching field, then `insn: N cases, M mismatches`; exits 1 when M > 0 or the files do not match the meta.
"""
from __future__ import annotations

import argparse
import json
import struct
import sys

REC = 464
GPRS = ("rax", "rcx", "rdx", "rbx", "rsp", "rbp", "rsi", "rdi", "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15")
FLAGS = (("of", 16), ("cf", 1), ("zf", 4), ("sf", 8), ("pf", 2))      # record order, with the meta mask bit
OFF_FLAGS, OFF_XMM, OFF_X87, OFF_BUF = 128, 136, 392, 400


def ordered(bits: int) -> int:
    """float32 bit pattern -> integer that orders like the float (sign-magnitude to two's complement)."""
    return bits if bits < 0x80000000 else -(bits & 0x7FFFFFFF)


def float_close(a: int, b: int) -> bool:
    fa, fb = struct.unpack("<f", struct.pack("<I", a))[0], struct.unpack("<f", struct.pack("<I", b))[0]
    if fa != fa and fb != fb:
        return True
    if fa == fb:                                  # includes +0 == -0
        return True
    if fa != fa or fb != fb:
        return False
    return abs(ordered(a) - ordered(b)) <= 1


def compare(meta: list[dict], a: bytes, b: bytes, out) -> int:
    bad = 0
    for m in meta:
        i = m["case"]
        ra, rb = a[i * REC:(i + 1) * REC], b[i * REC:(i + 1) * REC]
        if ra == rb:
            continue
        head = f"FAIL case {i} {m['form']} ({m['text']}): "

        def fail(field: str, x: str, y: str) -> None:
            nonlocal bad
            bad += 1
            print(f"{head}{field} native={x} rc={y}", file=out)

        for r, name in enumerate(GPRS):
            x, y = ra[8 * r:8 * r + 8], rb[8 * r:8 * r + 8]
            if x != y:
                fail(name, f"{int.from_bytes(x, 'little'):#x}", f"{int.from_bytes(y, 'little'):#x}")
        for k, (name, bit) in enumerate(FLAGS):
            if m["flags"] & bit and ra[OFF_FLAGS + k] != rb[OFF_FLAGS + k]:
                fail(name, str(ra[OFF_FLAGS + k]), str(rb[OFF_FLAGS + k]))
        for n in range(16):
            o = OFF_XMM + 16 * n
            if ra[o:o + 16] != rb[o:o + 16]:
                fail(f"xmm{n}", f"{int.from_bytes(ra[o:o + 16], 'little'):#034x}",
                     f"{int.from_bytes(rb[o:o + 16], 'little'):#034x}")
        if m["x87"]:
            x, y = struct.unpack_from("<I", ra, OFF_X87)[0], struct.unpack_from("<I", rb, OFF_X87)[0]
            if not float_close(x, y):
                fail("x87", f"{x:#010x}", f"{y:#010x}")
            if ra[OFF_X87 + 4:OFF_X87 + 8] != rb[OFF_X87 + 4:OFF_X87 + 8]:
                fail("x87.pad", ra[OFF_X87 + 4:OFF_X87 + 8].hex(), rb[OFF_X87 + 4:OFF_X87 + 8].hex())
        elif ra[OFF_X87:OFF_X87 + 8] != rb[OFF_X87:OFF_X87 + 8]:
            fail("x87", ra[OFF_X87:OFF_X87 + 8].hex(), rb[OFF_X87:OFF_X87 + 8].hex())
        if ra[OFF_BUF:OFF_BUF + 64] != rb[OFF_BUF:OFF_BUF + 64]:
            fail("buf", ra[OFF_BUF:OFF_BUF + 64].hex(), rb[OFF_BUF:OFF_BUF + 64].hex())
    return bad


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--meta", required=True)
    ap.add_argument("native")
    ap.add_argument("rc")
    args = ap.parse_args()
    with open(args.meta, encoding="utf-8") as f:
        meta = [json.loads(line) for line in f if line.strip()]
    with open(args.native, "rb") as f:
        a = f.read()
    with open(args.rc, "rb") as f:
        b = f.read()
    want = len(meta) * REC
    if len(a) != want or len(b) != want:
        print(f"insn: dump size mismatch: expected {want} bytes ({len(meta)} cases), native={len(a)} rc={len(b)}",
              file=sys.stderr)
        return 1
    bad = compare(meta, a, b, sys.stdout)
    print(f"insn: {len(meta)} cases, {bad} mismatches")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
