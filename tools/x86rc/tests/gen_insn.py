#!/usr/bin/python3
"""gen_insn.py - the instruction-level differential test program of x86rc.

  gen_insn.py --asm OUT.asm --meta OUT.meta

OUT.asm is a self-contained NASM program (`default rel`, `global main`). Each test case is a function called from
`main`: it sets a flag precondition, loads 15 GPRs and the xmm registers it needs, runs ONE instruction under test
(plus the scaffolding that makes control-flow instructions observable) and dumps the machine state into a record.
`main` writes all records to fd 1. The program is built and run natively, and again after the x86rc translation;
cmpdump.py compares the two dumps.

Record (REC bytes, one per case, in case order):
    0    16 x u64   GPRs in RAX RCX RDX RBX RSP RBP RSI RDI R8..R15 order; RSP is stored as rsp - the rsp
                    value right before the instruction under test
    128  8 bytes    OF CF ZF SF PF (one byte each, 0/1), then 3 zero bytes
    136  16 x 16 B  xmm0..xmm15
    392  8 bytes    x87 slot: ST0 as a float32 (fstp dword), then 4 zero bytes; zero when the case has no x87 result
    400  64 bytes   the case's memory buffer
OUT.meta has one JSON object per line:
    {"case": i, "form": "add r32,i", "text": "add eax, 5", "flags": <defined-flag mask>, "x87": bool}
flags: bit0 CF, bit1 PF, bit2 ZF, bit3 SF, bit4 OF; a flag outside the mask is architecturally undefined after
the instruction and is not compared. "form" is the spelling of ir.Insn.form() for the instruction under test.

Flag preconditions (`cmp`): P0 equal values (ZF=PF=1, rest 0); P1 0x7fffffff vs 0xffffffff (CF=OF=SF=PF=1,
ZF=0); P2 0 vs 1 (CF=SF=PF=1); P3 3 vs 1 (all clear); P4 0x80000000 vs 1 (OF=PF=1). The condition-code
families (jcc, setcc, cmovcc) run every case under all five, so that each of the 16 conditions is seen both
true and false; the other families alternate P0 and P1.
The state dump is one shared routine (insn_dump) that every case jumps to; the case tells it where its record and
buffer are through t_rec and t_buf.
Memory forms address a 64-byte per-case buffer through rbx; push/pop/call/ret/leave use that buffer as the stack
(rsp = buffer + 32), so the stack contents are part of the dump.
"""
from __future__ import annotations

import argparse
import json
import os
import random
import re
import struct
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from ir import R8, R8H, R16, R32, R64  # noqa: E402

CF, PF, ZF, SF, OF = 1, 2, 4, 8, 16
ALLF = 0x1F
REC = 464
OFF_FLAGS, OFF_XMM, OFF_X87, OFF_BUF = 128, 136, 392, 400
M = {8: 0xFF, 16: 0xFFFF, 32: 0xFFFFFFFF, 64: (1 << 64) - 1, 128: (1 << 128) - 1}
REGTAB = {64: R64, 32: R32, 16: R16, 8: R8}
SIZEKW = {8: "byte", 16: "word", 32: "dword", 64: "qword", 128: "oword"}
LOAD_ORDER = (0, 1, 2, 3, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15)   # R64 indices; rsp (4) is never loaded
POOL = (0, 1, 2, 7, 8, 9, 10, 11, 12, 13, 14, 15, 5)               # data registers: not rbx (buffer), rsp, rsi (index)
RBX, RSP, RBP, RSI = 3, 4, 5, 6
CONDS = ("o", "no", "b", "ae", "e", "ne", "be", "a", "s", "ns", "p", "np", "l", "ge", "le", "g")

PRECOND = (
    ("    cmp eax, eax",),
    ("    mov eax, 0x7fffffff", "    cmp eax, -1"),
    ("    xor eax, eax", "    cmp eax, 1"),
    ("    mov eax, 3", "    cmp eax, 1"),
    ("    mov eax, 0x80000000", "    cmp eax, 1"),
)

# memory operand variants: (address text, offset in the buffer, value of rsi or None)
MEMV = (("rbx", 0, None), ("rbx+8", 8, None), ("rbx+rsi*4+8", 16, 2))
MEMV_ALIGNED = (("rbx+16", 16, None), ("rbx+rsi*8+16", 32, 2))


def sx(v: int, w: int) -> int:
    v &= M[w]
    return v - (1 << w) if v >> (w - 1) else v


def sel(lst, n, key):
    """n consecutive entries of lst, starting at a key-dependent rotation."""
    if n >= len(lst):
        return list(lst)
    r = sum(map(ord, key)) % len(lst)
    return [lst[(r + j) % len(lst)] for j in range(n)]


# ---- operand classification: the form spelling shared with ir.Insn.form() ---------------------------------------
_REGKIND = {}
for _tab, _k in ((R64, "r64"), (R32, "r32"), (R16, "r16"), (R8, "r8"), (R8H, "r8h")):
    for _n in _tab:
        _REGKIND[_n] = _k
_MEMBITS = {"byte": 8, "word": 16, "dword": 32, "qword": 64, "tword": 80, "oword": 128}


def opkind(tok: str, mnem: str) -> str:
    t = tok.strip()
    if t in _REGKIND:
        return _REGKIND[t]
    if re.fullmatch(r"xmm\d+", t):
        return "x"
    if re.fullmatch(r"st\d", t):
        return "st"
    if "[" in t:
        if mnem == "lea":
            return "m"
        kw = t.split("[")[0].split()
        return f"m{_MEMBITS[kw[-1]]}"
    if re.fullmatch(r"-?(0x[0-9a-fA-F]+|\d+)", t):
        return "i"
    raise ValueError(f"cannot classify operand {tok!r}")


def form_of(line: str) -> str:
    parts = line.strip().split(None, 1)
    mnem = parts[0]
    if len(parts) == 1:
        return mnem
    return f"{mnem} {','.join(opkind(o, mnem) for o in parts[1].split(','))}"


def kind_w(k: str) -> int:
    if k == "r8h":
        return 8
    if k[0] in "rm":
        return int(k[1:])
    raise ValueError(k)


def imm_text(v: int, w: int) -> str:
    if w == 64:
        return str(sx(v, 32))
    return hex(v & M[w])


# ---- cases ------------------------------------------------------------------------------------------------------
class Case:
    def __init__(self, idx: int):
        self.idx = idx
        self.rng = random.Random(0xAC0000 + idx)
        self.regs = [self.rng.getrandbits(64) for _ in range(16)]     # indexed like R64
        self.xmm: dict[int, tuple[int, int]] = {}
        self.buf = bytearray(self.rng.getrandbits(8) for _ in range(64))
        self.bufaddr: dict[int, str] = {}                             # buffer offset -> label stored there (dq)
        self.usebuf = False                                           # rbx = buffer
        self.stack = False                                            # rsp = buffer + 32
        self.pre = idx % 2
        self.mask = ALLF
        self.pre_asm: list[str] = []
        self.insn: list[str] = []
        self.tail: list[str] = []                                     # code after the function's ret
        self.form = ""
        self.text = ""
        self.x87: tuple[list[int], int, bool] | None = None           # (pushed float32 bits, depth after, keep)
        self.xmm_next = (idx * 5) % 16
        self.insn_label = True

    def setreg(self, idx: int, val: int, w: int = 64) -> None:
        if w == 64:
            self.regs[idx] = val & M[64]
        else:
            self.regs[idx] = (self.regs[idx] & ~M[w] & M[64]) | (val & M[w])

    def put(self, off: int, val: int, w: int) -> None:
        self.buf[off:off + w // 8] = (val & M[w]).to_bytes(w // 8, "little")

    def pick(self, n: int, avoid=()) -> list[int]:
        out: list[int] = []
        k = self.idx
        while len(out) < n:
            r = POOL[k % len(POOL)]
            k += 1
            if r in avoid or r in out:
                continue
            out.append(r)
        return out

    def xpick(self) -> tuple[int, int]:
        d = (self.idx * 5) % 16
        return d, (d + 1 + self.idx % 7) % 16

    def mem(self, bits: int, mvar) -> tuple[str, int]:
        text, off, rsi = mvar
        self.usebuf = True
        if rsi is not None:
            self.regs[RSI] = rsi
        return f"{SIZEKW[bits]} [{text}]", off

    def done(self, insn, form=None, text=None) -> "Case":
        self.insn = [insn] if isinstance(insn, str) else list(insn)
        if any("[rbx" in l for l in self.insn):
            self.usebuf = True
        first = next(l for l in self.insn if not l.endswith(":"))
        self.text = text or first
        self.form = form or form_of(first)
        return self


CASES: list[Case] = []


def new_case() -> Case:
    c = Case(len(CASES))
    CASES.append(c)
    return c


# ---- the generic operand builder -------------------------------------------------------------------------------
def build_op(c: Case, kind: str, val, lane: int, used: set, mvar, immw: int) -> str:
    """Operand text for `kind`; places `val` (register, buffer or xmm lane) as a side effect."""
    if kind == "i":
        return imm_text(val, immw)
    if kind == "x":
        n = c.xmm_next
        c.xmm_next = (n + 1 + c.idx % 7) % 16
        while n in c.xmm:
            n = (n + 1) % 16
        lo, hi = c.rng.getrandbits(64), c.rng.getrandbits(64)
        if lane == 128:
            lo, hi = val & M[64], val >> 64
        elif lane == 64:
            lo = val
        else:
            lo = (lo & ~M[32] & M[64]) | val
        c.xmm[n] = (lo, hi)
        return f"xmm{n}"
    if kind == "r8h":
        idx = next(i for i in [(c.idx) % 3, 0, 1, 2] if i not in used)
        used.add(idx)
        c.regs[idx] = (c.regs[idx] & ~0xFF00 & M[64]) | ((val & 0xFF) << 8)
        return R8H[idx]
    if kind[0] == "r":
        w = int(kind[1:])
        idx = c.pick(1, used)[0]
        used.add(idx)
        c.setreg(idx, val, w)
        return REGTAB[w][idx]
    if kind[0] == "m":
        w = int(kind[1:])
        text, off = c.mem(w, mvar)
        if w == 128:
            c.buf[off:off + 16] = (val & M[128]).to_bytes(16, "little")
        else:
            c.put(off, val, w)
        return text
    raise ValueError(kind)


def gen(mn: str, sig: str, tuples, lanes=None, mask=ALLF, maskf=None, immw=None, aligned=False, mvars=None,
        pres=None):
    """One case per tuple of operand values (one value per operand of sig; xmm operands take a value of the
    lane width given in `lanes`)."""
    ks = sig.split(",") if sig else []
    lanes = lanes or [0] * len(ks)
    if immw is None:
        immw = next((kind_w(k) for k in ks if k not in ("i", "x")), 8)
    mv = mvars or (MEMV_ALIGNED if aligned else MEMV)
    for j, tup in enumerate(tuples):
        c = new_case()
        c.pre = pres[j % len(pres)] if pres else j % 2
        used: set = set()
        texts = [build_op(c, k, v, ln, used, mv[j % len(mv)], immw) for k, v, ln in zip(ks, tup, lanes)]
        c.mask = maskf(tup) if maskf else mask
        c.done(f"{mn} {', '.join(texts)}")


def int_pairs(w: int):
    m = M[w]
    mx = m >> 1
    mn = mx + 1
    return [(0, 0), (1, 1), (m, 1), (m, m), (mx, 1), (mn, 1), (mn, m), (mn, mn), (0, 1), (1, m), (mx, m),
            (0x55555555AAAAAAAA & m, 0x2AAAAAAA55555555 & m), (m, 0), (mx, mx)]


# ---- integer families --------------------------------------------------------------------------------------------
ALU = {
    "adc": "r32,i",
    "add": "m32,i m32,r32 m64,i m64,r64 m8,r8 r32,i r32,m32 r32,r32 r64,i r64,m64 r64,r64 r8,i",
    "and": "m16,i m32,i m32,r32 m8,i r32,i r32,m32 r32,r32 r8,i r8,m8 r8,r8",
    "cmp": "m16,i m16,r16 m32,i m32,r32 m64,i m64,r64 m8,i m8,r8 r16,m16 r32,i r32,m32 r32,r32 r64,i r64,m64 "
           "r64,r64 r8,i r8,m8 r8,r8 r8h,i",
    "or": "m32,i m32,r32 m8,i m8,r8 r32,i r32,m32 r32,r32 r64,m64 r64,r64 r8,i r8,m8 r8,r8",
    "sub": "m32,i m32,r32 m8,r8 r32,i r32,m32 r32,r32 r64,i r64,m64 r64,r64 r8,i r8,m8",
    "test": "m16,i m32,i m32,r32 m8,i r32,i r32,r32 r64,r64 r8,i r8,r8",
    "xor": "m32,i m32,r32 r32,i r32,m32 r32,r32",
}

def gen_alu():
    for mn, sigs in ALU.items():
        for sig in sigs.split():
            w = next(kind_w(k) for k in sig.split(",") if k != "i")
            n = 8 if mn in ("adc", "add", "sub", "cmp") else 6
            gen(mn, sig, sel(int_pairs(w), n, f"{mn} {sig}"))


def gen_unary():
    for mn, sigs in (("inc", "m16 m32 m8 r32 r64 r8 r8h"), ("dec", "m16 m32 m8 r32 r64"), ("neg", "r32 r64"),
                     ("not", "r32")):
        for sig in sigs.split():
            w = kind_w(sig)
            vals = [0, 1, M[w], M[w] >> 1, (M[w] >> 1) + 1, 0x80 & M[w], 0x55 & M[w]]
            gen(mn, sig, [(v,) for v in sel(vals, 6, f"{mn} {sig}")])


def gen_mov():
    for sig in "m16,r16 m32,r32 m64,r64 m8,r8 r16,m16 r32,m32 r32,r32 r64,m64 r64,r64 r8,m8".split():
        w = kind_w(sig.split(",")[0])
        gen("mov", sig, [(a, b) for a, b in sel(int_pairs(w), 4, f"mov {sig}")])
    for sig in "m16,i m32,i m64,i m8,i r32,i r8,i".split():
        w = kind_w(sig.split(",")[0])
        gen("mov", sig, sel(int_pairs(w), 4, f"mov {sig}"))
    # mov r64,i (sign-extended imm32): encodings that NASM would otherwise shorten to mov r32,i
    for v in (-1, -2, -0x80000000, -0x12345678):
        c = new_case()
        r = c.pick(1)[0]
        c.done(f"mov {R64[r]}, {v}")
    for v in (5, 0x7FFFFFFF):
        c = new_case()
        r = c.pick(1)[0]
        c.done(f"mov {R64[r]}, strict dword {v}", form="mov r64,i")
    for v in (0x123456789ABCDEF0, 0xFFFFFFFF00000000, 0x8000000000000000, 0x7FFFFFFFFFFFFFFF, 0x100000000,
              0xDEADBEEFCAFEBABE):
        c = new_case()
        r = c.pick(1)[0]
        c.done(f"movabs {R64[r]}, {v:#x}")
    # addressing: base-less scaled index with an absolute disp, REX bases/indices, rbp/r13 (mandatory disp), r12 (SIB)
    c = new_case()
    c.usebuf = True
    c.setreg(RSI, 2)
    c.done("mov eax, dword [rsi*8+@BUF]")
    c = new_case()
    c.setreg(RSI, 3)
    c.done("mov rdx, qword [rsi*8+@BUF+8]", form="mov r64,m64")
    for base, off in (("r12", 0), ("r13", 0), ("rbp", -8), ("r12", 16)):
        c = new_case()
        c.pre_asm += [f"lea {base}, [rel @BUF+{16 if off < 0 else 0}]"]
        c.done(f"mov r9d, dword [{base}{off:+d}]" if off else f"mov r9d, dword [{base}]", form="mov r32,m32")
    c = new_case()
    c.setreg(13, 4)
    c.pre_asm += ["lea r12, [rel @BUF]"]
    c.done("mov r9d, dword [r12+r13*2+8]", form="mov r32,m32")
    c = new_case()
    c.setreg(13, 1)
    c.pre_asm += ["lea r12, [rel @BUF+8]"]
    c.done("mov r10, qword [r12+r13*8-8]", form="mov r64,m64")


def gen_movx():
    vals8 = [0x00, 0x7F, 0x80, 0xFF, 0x5A]
    vals16 = [0x0000, 0x7FFF, 0x8000, 0xFFFF, 0x1234, 0x80FF]
    for mn in ("movzx", "movsx"):
        for sig, vals in (("r32,m8", vals8), ("r32,m16", vals16), ("r32,r16", vals16)):
            gen(mn, sig, [(0xDEADBEEF, v) for v in vals])
        if mn == "movzx":
            gen(mn, "r32,r8", [(0xDEADBEEF, v) for v in vals8])
    for v in vals8:
        c = new_case()
        d = (1, 2, 7, 5, 6)[c.idx % 5]               # ah cannot be encoded together with a REX register
        c.regs[0] = (c.regs[0] & ~0xFF00 & M[64]) | (v << 8)
        c.done(f"movzx {R32[d]}, ah")
    gen("movsxd", "r64,r32", [(0x123456789, v) for v in (0, 1, 0x7FFFFFFF, 0x80000000, 0xFFFFFFFF, 0x12345678,
                                                         0x80000001)])


def gen_lea():
    forms = [
        ("lea {d32}, [{b}+{i}*4+8]", "r32,m"), ("lea {d64}, [{b}+{i}*8-16]", "r64,m"),
        ("lea {d32}, [{i}*2+0x7fff0000]", "r32,m"), ("lea {d64}, [{i}*8+0x1234]", "r64,m"),
        ("lea {d64}, [{b}+{i}*2]", "r64,m"), ("lea {d32}, [{b}-1]", "r32,m"), ("lea {d64}, [{b}+0x12345678]", "r64,m"),
        ("lea {d32}, [{b}]", "r32,m"), ("lea {d64}, [{b}+{b}*2]", "r64,m"),
        ("lea {d32}, [{b32}+{i32}*2+7]", "r32,m"), ("lea {d64}, [{b32}+{i32}*2+7]", "r64,m"),
        ("lea {d64}, [rel @BUF+8]", "r64,m"),
    ]
    for t, _ in forms:
        for j in range(2):
            c = new_case()
            d, b, i = c.pick(3)
            if j:
                c.regs[b] = 0xFFFFFFFF_FFFFFFF0 | c.idx
                c.regs[i] = 0x80000000_00000003
            c.done(t.format(d32=R32[d], d64=R64[d], b=R64[b], i=R64[i], b32=R32[b], i32=R32[i]))


def gen_shift():
    vals32 = [0x80000001, 0xFFFFFFFF, 0x7FFFFFFF, 0x12345678, 1, 0]
    vals64 = [0x8000000000000001, 0xFFFFFFFFFFFFFFFF, 0x7FFFFFFFFFFFFFFF, 0x123456789ABCDEF0, 1, 0]
    vals16 = [0x8001, 0xFFFF, 0x7FFF, 0x1234, 1, 0]
    spec = [("sar", "r32,i", [0, 1, 2, 31, 7, 16], 32, vals32), ("sar", "r32,r8", [0, 1, 2, 31, 32, 33], 32, vals32),
            ("shl", "m32,i", [0, 1, 5, 31], 32, vals32), ("shl", "r32,i", [0, 1, 2, 31, 7, 16], 32, vals32),
            ("shl", "r32,r8", [0, 1, 2, 31, 32, 33], 32, vals32), ("shl", "r64,i", [0, 1, 2, 32, 63, 31], 64, vals64),
            ("shl", "r64,r8", [0, 1, 2, 63, 64, 65], 64, vals64), ("shr", "r32,i", [0, 1, 2, 31, 7, 16], 32, vals32),
            ("shr", "r32,r8", [0, 1, 2, 31, 32, 33], 32, vals32), ("shr", "r64,i", [0, 1, 2, 32, 63, 31], 64, vals64),
            ("rol", "r16,i", [0, 1, 4, 15, 16, 2], 16, vals16)]
    for mn, sig, counts, w, vals in spec:
        ks = sig.split(",")
        for j, cnt in enumerate(counts):
            c = new_case()
            used: set = set()
            if ks[1] == "r8":
                used = {1}
            dst = build_op(c, ks[0], vals[j % len(vals)], w, used, MEMV[j % 3], w)
            if ks[1] == "i":
                text = f"{mn} {dst}, {cnt}"
            else:
                c.setreg(1, cnt, 8)
                text = f"{mn} {dst}, cl"
            eff = cnt & (63 if w == 64 else 31)
            c.mask = ALLF if eff <= 1 else ALLF & ~OF
            c.done(text)


def gen_mul_div():
    p32 = [(1, 1), (0x10000, 0x10000), (0x7FFFFFFF, 2), (0xFFFFFFFF, 0xFFFFFFFF), (0x80000000, 0xFFFFFFFF),
           (0x12345, 0x6789A), (0, 5), (3, 0xFFFFFFFD)]
    p64 = [(1, 1), (1 << 32, 1 << 32), (0x7FFFFFFFFFFFFFFF, 2), (M[64], M[64]), (1 << 63, M[64]),
           (0x123456789, 0x987654321), (0, 5), (3, M[64] - 2)]
    ci = CF | OF
    for sig, w in (("r32,m32", 32), ("r32,r32", 32), ("r64,r64", 64)):
        gen("imul", sig, p32 if w == 32 else p64, mask=ci)
    imms32 = [(0x10000, 0x10000), (0x7FFFFFFF, 2), (0xFFFFFFFF, 0xFFFFFFFF), (0x80000000, 0xFFFFFFFF), (7, 0x1000),
              (0x12345, 0xFFFFFF9C), (0, 5), (3, 0x80000000)]
    for sig, w in (("r32,m32,i", 32), ("r32,r32,i", 32), ("r64,r64,i", 64)):
        src = imms32 if w == 32 else [(a | (a << 33 if a > 0xFFFF else 0), b) for a, b in imms32]
        gen("imul", sig, [(0xCCCC, a, b) for a, b in src], mask=ci, immw=w)

    def divcase(mn, sig, dx, ax, dv, w):
        c = new_case()
        c.setreg(2, dx, w)
        c.setreg(0, ax, w)
        used = {0, 2}
        k = sig
        if k[0] == "m":
            text, off = c.mem(32, MEMV[c.idx % 3])
            c.put(off, dv, 32)
            c.done(f"{mn} {text}")
        else:
            r = c.pick(1, used)[0]
            c.setreg(r, dv, w)
            c.done(f"{mn} {REGTAB[w][r]}")
        c.mask = 0

    d32 = [(0, 100, 7), (0, 0xFFFFFFFF, 1), (0, 0xFFFFFFFF, 0xFFFFFFFF), (5, 0x12345678, 0xFFFFFF00),
           (0xFFFFFFFE, 0xFFFFFFFF, 0xFFFFFFFF), (0, 0, 5), (0x7FFFFFFF, 0, 0x80000000)]
    for dx, ax, dv in d32:
        assert ((dx << 32) | ax) // dv < (1 << 32)
    for sig in ("r32", "m32"):
        for dx, ax, dv in d32:
            divcase("div", sig, dx, ax, dv, 32)
    d64 = [(0, 10 ** 18, 7), (1, 0, 2), (0, M[64], M[64]), (0x7FFFFFFF, 0x123456789ABCDEF, 0x80000000),
           (0, 0, 9), (0xFFFFFFFF, M[64], M[64]), (1 << 62, 5, 1 << 63)]
    for dx, ax, dv in d64:
        assert ((dx << 64) | ax) // dv < (1 << 64)
    for dx, ax, dv in d64:
        divcase("div", "r64", dx, ax, dv, 64)

    def idiv_ok(dx, ax, dv):
        n = (sx(dx, 32) << 32) | ax
        d = sx(dv, 32)
        q = abs(n) // abs(d)
        q = q if (n < 0) == (d < 0) else -q
        return -(1 << 31) <= q < (1 << 31)

    i32 = [(0xFFFFFFFF, 0xFFFFFF9C, 7), (0, 100, 0xFFFFFFF9), (0, 0x7FFFFFFF, 1), (0xFFFFFFFF, 0x80000000, 1),
           (0xFFFFFFFF, 0x80000000, 2), (0, 12345, 0x80000000), (0xFFFFFFFE, 0, 0x7FFFFFFF), (0, 5, 0xFFFFFFFF)]
    for dx, ax, dv in i32:
        assert idiv_ok(dx, ax, dv), (dx, ax, dv)
    for sig in ("r32", "m32"):
        for dx, ax, dv in i32:
            divcase("idiv", sig, dx, ax, dv, 32)


def gen_bits():
    srcs = [1, 0x80000000, 0x10, 0xFFFFFFFF, 0x00010000, 0x7FFFFFFF]
    for mn in ("bsf", "bsr"):
        gen(mn, "r32,r32", [(0xAAAAAAAA, v) for v in srcs], mask=ZF)
    off = {16: [0, 1, 15, 16, 17, M[16], M[16] - 16, 40, M[16] - 39],
           32: [0, 1, 31, 32, 33, M[32], M[32] - 32, 100, M[32] - 99, 95],
           64: [0, 1, 63, 64, 65, M[64], M[64] - 64, 130, M[64] - 129]}
    imms = [0, 1, 31, 32, 33, 255]
    btm = (("rbx+32", 32, None), ("rbx+rsi*4+24", 32, 2))
    cz = CF | ZF
    forms = {"bt": "m32,i m32,r32 m64,r64 r32,i r32,r32 r64,r64", "btr": "m32,i m32,r32 r32,r32",
             "bts": "m16,r16 m32,i m32,r32 m64,r64 r32,i r32,r32 r64,r64"}
    for mn, sigs in forms.items():
        for sig in sigs.split():
            ks = sig.split(",")
            w = kind_w(ks[0])
            if ks[1] == "i":
                tuples = [(0xA5C3E1F7A5C3E1F7 & M[w], v) for v in imms]
            elif ks[0][0] == "m":
                tuples = [(0xA5C3E1F7A5C3E1F7 & M[w], v) for v in off[w]]
            else:
                tuples = [(0xA5C3E1F7A5C3E1F7 & M[w], v) for v in off[w][:6]]
            # the memory operand's contents are the random buffer bytes; the register form takes the value
            gen(mn, sig, tuples, mask=cz, mvars=btm)


def gen_cond():
    pairs = [("a", "r32,r32"), ("a", "r64,r64"), ("ae", "r32,r32"), ("ae", "r64,r64"), ("b", "r32,r32"),
             ("b", "r64,r64"), ("e", "r32,r32"), ("e", "r64,r64"), ("ne", "r32,r32"), ("ne", "r64,r64"),
             ("g", "r32,m32"), ("g", "r32,r32"), ("l", "r32,m32"), ("l", "r32,r32"), ("l", "r64,r64"),
             ("le", "r32,r32"), ("ns", "r32,r32"), ("s", "r32,r32")]
    for cc, sig in pairs:
        w = kind_w(sig.split(",")[0])
        gen(f"cmov{cc}", sig, [(0x1111111122222222 & M[w] | 0x5A5A5A5A, 0x80000000A5A5A5A5 & M[w] | 0xC3)] * 5,
            pres=[0, 1, 2, 3, 4])
    for cc in CONDS:
        for p in range(5):
            c = new_case()
            c.pre = p
            r = c.pick(1)[0]
            c.done(f"set{cc} {R8[r]}")
    for cc in CONDS:
        for p in range(5):
            c = new_case()
            c.pre = p
            c.done([f"j{cc} .t", "    mov r14d, 0x1111", "    jmp .e", ".t:", "    mov r15d, 0x2222", ".e:"],
                   form=f"j{cc} rel", text=f"j{cc} .t")


def gen_misc():
    for v in (0, 1, 0x7FFFFFFF, 0x80000000, 0xFFFFFFFF, 0x12345678):
        c = new_case()
        c.setreg(0, v, 32)
        c.done("cdq")
    c = new_case()
    c.done("nop")
    c = new_case()
    c.done("nop word [rax+rax]", form="nop m16")
    c = new_case()
    c.done("nop dword [rax]", form="nop m32")
    c = new_case()
    c.done("db 0x66, 0x2e, 0x0f, 0x1f, 0x84, 0, 0, 0, 0, 0", form="nop m16", text="cs nop word [rax+rax+0]")
    # xchg
    for sig in ("m32,r32", "r16,r16", "r32,r32", "r64,r64"):
        w = kind_w(sig.split(",")[1] if sig.startswith("m") else sig.split(",")[0])
        gen("xchg", sig, [(a, b) for a, b in sel(int_pairs(w), 4, f"xchg {sig}")])
    c = new_case()
    c.setreg(0, 0x1234, 16)
    c.done("xchg ax, ax")
    # stack and control flow (the buffer is the stack: rsp = buffer + 32)
    for r in (0, 12, 5, 15, 7):
        c = new_case()
        c.stack = True
        c.done(f"push {R64[r]}")
    c = new_case()
    c.stack = True
    c.done("push qword [rbx+8]")
    c.usebuf = True
    for r in (0, 12, 5, 15, 3, 7):
        c = new_case()
        c.stack = True
        c.done(f"pop {R64[r]}")
    c = new_case()
    c.stack = True
    c.pre_asm += ["lea rbp, [rel @BUF+16]"]
    c.done("leave")
    c = new_case()
    c.stack = True
    c.done("call .sub", form="call rel")
    c.tail = [".sub:", "    mov r15d, 0xC0DE", "    ret"]
    c = new_case()
    c.stack = True
    c.done("call .sub", form="ret", text="ret")
    c.tail = [".sub:", "    mov r14d, 0xBEEF", ".insn:", "    ret"]
    c.insn_label = False
    for r in (0, 12):
        c = new_case()
        c.stack = True
        c.pre_asm += [f"lea {R64[r]}, [rel @CASE.sub]"]
        c.done(f"call {R64[r]}")
        c.tail = [".sub:", "    mov r15d, 0xC0DE", "    ret"]
    c = new_case()
    c.stack = True
    c.usebuf = True
    c.bufaddr[8] = "@CASE.sub"
    c.done("call qword [rbx+8]")
    c.tail = [".sub:", "    mov r15d, 0xC0DE", "    ret"]
    c = new_case()
    c.done(["jmp .t", "    mov r15d, 0xBAD1", ".t:", "    mov r14d, 0x600D"], form="jmp rel", text="jmp .t")
    for r in (0, 8):
        c = new_case()
        c.pre_asm += [f"lea {R64[r]}, [rel @CASE.t]"]
        c.done([f"jmp {R64[r]}", "    mov r15d, 0xBAD1", ".t:", "    mov r14d, 0x600D"])
    c = new_case()
    c.usebuf = True
    c.bufaddr[8] = "@CASE.t"
    c.done(["jmp qword [rbx+8]", "    mov r15d, 0xBAD1", ".t:", "    mov r14d, 0x600D"])


def gen_strings():
    for s, sfx, ireg in ((1, "b", "al"), (4, "d", "eax"), (8, "q", "rax")):
        bits = s * 8
        lay = list(dict.fromkeys([(0, 32), (0, s), (8, 0), (s, 0)]))
        for rcx in (0, 1, 3, 7):
            for so, do in lay:
                if rcx * s + max(so, do) > 64 or (rcx == 3 and s != 8) or (rcx == 7 and s == 8 and (so, do) == (0, 32)):
                    continue
                c = new_case()
                c.setreg(1, rcx)
                c.pre_asm += [f"lea rsi, [rel @BUF+{so}]", f"lea rdi, [rel @BUF+{do}]"]
                c.done(f"rep movs{sfx}", form=f"rep movs m{bits},m{bits}")
        for rcx in (0, 1, 3, 7):
            for off in (0, 8):
                if rcx * s + off > 64 or (rcx == 3 and s != 8):
                    continue
                c = new_case()
                c.setreg(1, rcx)
                c.pre_asm += [f"lea rdi, [rel @BUF+{off}]"]
                c.done(f"rep stos{sfx}", form=f"rep stos m{bits},r{bits}")
        for rcx in (0, 1, 7):
            for so, do in ((0, 32), (0, s)):
                if rcx * s + max(so, do) > 64:
                    continue
                for k in (None, 0, rcx - 1):
                    if k is not None and (k < 0 or k >= rcx):
                        continue
                    c = new_case()
                    v = c.rng.getrandbits(bits) | 1
                    for off in range(0, 64, s):
                        c.put(off, v, bits)
                    if k is not None:
                        c.put(so + k * s, v ^ (0x80 if s == 1 else 0x80000000), bits)
                    c.setreg(1, rcx)
                    c.pre_asm += [f"lea rsi, [rel @BUF+{so}]", f"lea rdi, [rel @BUF+{do}]"]
                    c.done(f"repe cmps{sfx}", form=f"repz cmps m{bits},m{bits}")
        if s == 1:
            continue
        for rcx in (0, 1, 7):
            for off in (0, 8):
                if rcx * s + off > 64:
                    continue
                for k in (None, 0, rcx - 1):
                    if k is not None and (k < 0 or k >= rcx):
                        continue
                    c = new_case()
                    v = c.rng.getrandbits(bits) | 1
                    for o in range(0, 64, s):
                        c.put(o, v, bits)
                    if k is not None:
                        c.put(off + k * s, v ^ 0x80000000, bits)
                    c.setreg(0, v, bits if bits == 32 else 64)
                    c.setreg(1, rcx)
                    c.pre_asm += [f"lea rdi, [rel @BUF+{off}]"]
                    c.done(f"repe scas{sfx}", form=f"repz scas r{bits},m{bits}")


# ---- SSE -------------------------------------------------------------------------------------------------------
def f32(x):
    return struct.unpack("<I", struct.pack("<f", x))[0]


def f64(x):
    return struct.unpack("<Q", struct.pack("<d", x))[0]


INF32, NINF32, NAN32, NNAN32, Z32, NZ32 = 0x7F800000, 0xFF800000, 0x7FC00000, 0xFFC00000, 0, 0x80000000
INF64, NINF64, NAN64, NNAN64, Z64, NZ64 = 0x7FF0000000000000, 0xFFF0000000000000, 0x7FF8000000000000, \
    0xFFF8000000000000, 0, 0x8000000000000000
MAX32, MAX64 = 0x7F7FFFFF, 0x7FEFFFFFFFFFFFFF
A32 = [(f32(1.5), f32(-2.25)), (Z32, NZ32), (NZ32, Z32), (MAX32, MAX32), (1, f32(1.5)), (INF32, NINF32),
       (INF32, INF32), (NAN32, f32(1.5)), (f32(1.5), NAN32), (NNAN32, Z32), (f32(1.0), f32(3.0)), (Z32, Z32),
       (f32(10.5), f32(2.0))]
A64 = [(f64(1.5), f64(-2.25)), (Z64, NZ64), (NZ64, Z64), (MAX64, MAX64), (1, f64(1.5)), (INF64, NINF64),
       (INF64, INF64), (NAN64, f64(1.5)), (f64(1.5), NAN64), (NNAN64, Z64), (f64(1.0), f64(3.0)), (Z64, Z64),
       (f64(10.5), f64(2.0))]
CMP32 = [(f32(1.0), f32(2.0)), (f32(2.0), f32(1.0)), (f32(1.0), f32(1.0)), (NAN32, f32(1.0)), (f32(1.0), NAN32),
         (Z32, NZ32), (INF32, INF32), (NINF32, INF32)]
CMP64 = [(f64(1.0), f64(2.0)), (f64(2.0), f64(1.0)), (f64(1.0), f64(1.0)), (NAN64, f64(1.0)), (f64(1.0), NAN64),
         (Z64, NZ64), (INF64, INF64), (NINF64, INF64)]
S32 = [f32(x) for x in (0.0, -0.0, 0.5, 1.5, 2.5, 3.5, -0.5, -1.5, -2.5, 2147483520.0, 2147483648.0, -2147483648.0,
                        1e20, 0.99999994, 8388609.0)] + [0xCF000001, NAN32, INF32, NINF32]
S32_64 = [f32(x) for x in (0.5, 1.5, 2.5, -2.5, 4294967296.0, 1e10, -1e10, 9.223371e18)] + [0x5F000000, 0xDF000000,
                                                                                            0xDF000001, NAN32, INF32]
S64 = [f64(x) for x in (0.0, -0.0, 0.5, 1.5, 2.5, 3.5, -0.5, -2.5, 2147483647.0, 2147483647.4, 2147483647.5,
                        2147483648.0, -2147483648.0, -2147483648.5, -2147483649.0, 1e20)] + [NAN64, INF64, NINF64]
S64_64 = [f64(x) for x in (0.5, 1.5, 2.5, -2.5, 4294967296.5, 1e10, 9.2233720368547748e18, 9.223372036854775807e18,
                           -9.2233720368547758e18, 1.8e19)] + [NAN64, INF64]
I_VALS32 = [0, 1, M[32], 0x7FFFFFFF, 0x80000000, 0x12345678, 16777217, M[32] - 16777216]
I_VALS64 = [0, 1, M[64], 0x7FFFFFFFFFFFFFFF, 1 << 63, 0x123456789ABCDEF0, (1 << 53) + 1, 16777217]
ROUND32 = [f32(x) for x in (2.5, -2.5, 3.5, 0.5, -0.5, 1.7, -1.7, 1e10, 8388609.5, -0.0)] + [NAN32, INF32]
ROUND64 = [f64(x) for x in (2.5, -2.5, 3.5, 0.5, -0.5, 1.7, -1.7, 1e18, 4503599627370497.5, -0.0)] + [NAN64, INF64]
SQRT32 = [f32(x) for x in (4.0, 2.0, 0.0, -0.0, -1.0, 1e-40, 3.0)] + [INF32, NAN32, MAX32]
CVTD2S = [f64(x) for x in (1.5, 1e40, -1e40, 1e-50, 1e-40, 16777217.0, 3.4028235677973366e38)] + [NAN64, INF64,
                                                                                                 NINF64]
CVTS2D = [f32(x) for x in (1.5, -2.25, 1e-40, 16777216.0)] + [1, NAN32, INF32, MAX32, NZ32, NNAN32]


def gen_sse():
    n8 = 8
    for mn, sig, w, lst in (("addss", "x,x", 32, A32), ("addss", "x,m32", 32, A32), ("addsd", "x,x", 64, A64),
                            ("addsd", "x,m64", 64, A64), ("subss", "x,x", 32, A32), ("subss", "x,m32", 32, A32),
                            ("subsd", "x,x", 64, A64), ("subsd", "x,m64", 64, A64), ("mulss", "x,x", 32, A32),
                            ("mulss", "x,m32", 32, A32), ("mulsd", "x,x", 64, A64), ("mulsd", "x,m64", 64, A64),
                            ("divss", "x,x", 32, A32), ("divss", "x,m32", 32, A32), ("divsd", "x,x", 64, A64)):
        gen(mn, sig, sel(lst, n8, f"{mn} {sig}"), lanes=[w, w])
    for mn, sig, w, lst in (("minss", "x,x", 32, A32), ("minss", "x,m32", 32, A32), ("maxss", "x,x", 32, A32),
                            ("maxss", "x,m32", 32, A32), ("minsd", "x,m64", 64, A64), ("maxsd", "x,x", 64, A64)):
        gen(mn, sig, lst, lanes=[w, w])
    for mn, sig, w, lst in (("comiss", "x,x", 32, CMP32), ("comiss", "x,m32", 32, CMP32), ("ucomiss", "x,m32", 32, CMP32),
                            ("ucomiss", "x,x", 32, CMP32),
                            ("comisd", "x,x", 64, CMP64), ("comisd", "x,m64", 64, CMP64)):
        gen(mn, sig, lst, lanes=[w, w])
    for mn in ("cmpltss", "cmpunordss"):
        gen(mn, "x,x", CMP32, lanes=[32, 32])
    gen("sqrtss", "x,x", [(0x1234, v) for v in SQRT32], lanes=[32, 32])
    for mn, w in (("roundss", 32), ("roundsd", 64)):
        lst = ROUND32 if w == 32 else ROUND64
        for sig in ("x,x,i",) + (("x,m32,i",) if w == 32 else ()):
            tuples = []
            imm = (0, 1, 2, 3, 4, 8, 9, 10, 11, 12)
            for j, v in enumerate(lst):
                tuples.append((0x1234, v, imm[j % len(imm)]))
                tuples.append((0x1234, v, imm[(j + 5) % len(imm)]))
            gen(mn, sig, tuples, lanes=[w, w, 0], immw=8)
    # conversions
    gen("cvtss2si", "r32,x", [(0xFFFFFFFF, v) for v in S32], lanes=[0, 32])
    gen("cvtss2si", "r64,x", [(0xFFFFFFFFFFFF, v) for v in S32 + S32_64], lanes=[0, 32])
    gen("cvttss2si", "r32,x", [(0xFFFFFFFF, v) for v in S32], lanes=[0, 32])
    gen("cvttss2si", "r32,m32", [(0xFFFFFFFF, v) for v in S32[:12]], lanes=[0, 32])
    gen("cvtsd2si", "r32,x", [(0xFFFFFFFF, v) for v in S64], lanes=[0, 64])
    gen("cvttsd2si", "r32,x", [(0xFFFFFFFF, v) for v in S64], lanes=[0, 64])
    gen("cvttsd2si", "r64,x", [(0xFFFFFFFFFFFF, v) for v in S64 + S64_64], lanes=[0, 64])
    gen("cvtsd2ss", "x,x", [(0x1234, v) for v in CVTD2S], lanes=[32, 64])
    gen("cvtss2sd", "x,x", [(f64(0.25), v) for v in CVTS2D], lanes=[64, 32])
    gen("cvtss2sd", "x,m32", [(f64(0.25), v) for v in CVTS2D], lanes=[64, 32])
    for mn, lane in (("cvtsi2ss", 32), ("cvtsi2sd", 64)):
        gen(mn, "x,r32", [(0x1234, v) for v in I_VALS32], lanes=[lane, 0])
        gen(mn, "x,m32", [(0x1234, v) for v in I_VALS32], lanes=[lane, 0])
        gen(mn, "x,r64", [(0x1234, v) for v in I_VALS64], lanes=[lane, 0])
    # moves
    for mn, sig, ln in (("movss", "x,x", 32), ("movss", "x,m32", 32), ("movss", "m32,x", 32), ("movsd", "x,x", 64),
                        ("movsd", "x,m64", 64), ("movsd", "m64,x", 64)):
        vals = A32 if ln == 32 else A64
        gen(mn, sig, [(a, b) for a, b in vals[:4]], lanes=[ln, ln])
    for mn in ("movaps", "movapd"):
        gen(mn, "x,x", [(0x1111 << 64 | 5, 0xAAAA << 64 | 0xBBBB), (0, M[128])], lanes=[128, 128])
    gen("movdqa", "x,m128", [(0, 0x0123456789ABCDEF_FEDCBA9876543210), (M[128], 1)], lanes=[128, 128], aligned=True)
    gen("movdqu", "x,m128", [(0, 0x0123456789ABCDEF_FEDCBA9876543210), (M[128], 1)], lanes=[128, 128])
    gen("movdqu", "m128,x", [(0x5555, 0x0123456789ABCDEF_FEDCBA9876543210), (M[128], 1)], lanes=[128, 128])
    gen("movups", "x,m128", [(0, 0x0123456789ABCDEF_FEDCBA9876543210), (M[128], 1)], lanes=[128, 128])
    gen("movups", "m128,x", [(0x5555, 0x0123456789ABCDEF_FEDCBA9876543210), (M[128], 1)], lanes=[128, 128])
    gen("movd", "r32,x", [(0xFFFFFFFF_00000000, v) for v in (0, 1, M[32], 0x80000000, 0x12345678)], lanes=[0, 32])
    gen("movd", "x,r32", [(0x1234, v) for v in (0, 1, M[32], 0x80000000, 0x12345678)], lanes=[32, 0])
    # bitwise
    LOG = [(0x0123456789ABCDEF_FEDCBA9876543210, 0xFF00FF00FF00FF00_00FF00FF00FF00FF), (M[128], 0), (0, M[128]),
           (0x8000000080000000_8000000080000000, 0x7FFFFFFFFFFFFFFF_FFFFFFFFFFFFFFFF), (M[128], M[128])]
    for mn, sig in (("andps", "x,m128"), ("andps", "x,x"), ("andpd", "x,m128"), ("andnps", "x,x")):
        gen(mn, sig, LOG, lanes=[128, 128], aligned=sig.endswith("m128"))
    for mn in ("xorps", "xorpd", "pxor"):
        gen(mn, "x,x", LOG[:3], lanes=[128, 128])
        c = new_case()
        c.xmm[2] = (0x1234, 0x5678)
        c.done(f"{mn} xmm2, xmm2")
    P = [(0x0102030405060708_090A0B0C0D0E0F10, 0x0102030405060708_090A0B0C0D0E0F10),
         (0x0102030405060708_090A0B0C0D0E0F10, 0x0102FF0405FF0708_09FF0B0CFF0E0F10), (0, M[128]), (M[128], M[128]),
         (0x80FF7F0180FF7F01_0000000000000080, 0x80FF7F0180FF7F01_0000000000000080)]
    gen("pcmpeqb", "x,x", P, lanes=[128, 128])
    gen("pcmpeqb", "x,m128", P, lanes=[128, 128], aligned=True)
    gen("pmovmskb", "r32,x", [(0xFFFFFFFF_00000000, v) for v in (0, M[128], 0x80FF7F0180FF7F01_8000000000000080,
                                                                 0x0000000000000080_8000000000000000)], lanes=[0, 128])


# ---- x87 -------------------------------------------------------------------------------------------------------
def gen_x87():
    def case(insn, pushes, depth, keep=True, form=None, text=None, buf=None):
        c = new_case()
        c.x87 = ([f32(p) if isinstance(p, float) else p for p in pushes], depth, keep)
        if buf:
            c.usebuf = True
            for off, val in buf.items():
                c.buf[off:off + 8] = struct.pack("<d", val)
        c.done(insn, form=form, text=text)
        return c

    for x in (0.5, -0.5, 0.25, 1.0, -1.0, 0.0, 0.0001, 0.75):
        case("f2xm1", [x], 1)
    for y, x in ((1.0, 1.0), (1.0, -1.0), (-1.0, 2.0), (0.0, 1.0), (0.0, -1.0), (2.0, 0.5), (-3.0, -4.0)):
        case("fpatan", [y, x], 1)
    for x in (2.5, -2.5, 3.5, 0.4, 1.5, -0.6, 1e8, 0.5, 0.0, -0.0):
        case("frndint", [x], 1)
    for n, x in ((2.5, 3.0), (-3.7, 3.0), (0.0, 1.5), (10.0, 0.001), (-1.0, 7.0), (1.9, 5.0)):
        case("fscale", [n, x], 2, keep=True)
    for x in (0.5, 1.0, 2.0, -1.0, 3.0, 0.0, 0.001, 100.0):
        case("fsincos", [x], 2, keep=False)                        # ST0 = cos
        case(["fsincos", "    fxch st1"], [x], 2, keep=False, form="fsincos", text="fsincos; fxch st1")  # ST0 = sin
    for x in (1.5, -2.25, 0.0, -0.0, 1e-40, 3.4028234e38, float("inf")):
        case("fld dword [rbx+8]", [], 1, buf={8: 0}, form="fld m32").buf[8:12] = struct.pack("<f", x)
    case("fld dword [rbx+8]", [], 1, form="fld m32").buf[8:12] = struct.pack("<I", NAN32)
    for i in (0, 1, 2):
        case(f"fld st{i}", [1.5, -2.25, 8.0], 4)
    case("fld1", [], 1)
    case("fld1", [3.0], 2)
    for x, d in ((1.5, 2.25), (3.0, 1e-10), (-2.0, 0.5), (1e30, 1e10), (0.0, 5.0)):
        case("fmul qword [rbx+8]", [x], 1, buf={8: d})
    for i in (1, 2):
        case(f"faddp st{i}, st0", [1.5, 2.25, 8.0], 2)
    case("faddp st1, st0", [1.5, 2.25], 1)
    for i in (0, 1, 2):
        case(f"fsub st0, st{i}", [1.5, 2.25, 8.0], 3)
    for i in (1, 2):                                               # dc e8+i: ST(i) -= ST0; the fstp makes ST(i) observable
        for pushes in ([1.5, 2.25, 8.0], [8.0, 2.25, 1.5], [-1.0, 4.0, 0.5]):
            case([f"fsub st{i}, st0", "    fstp st0"], pushes, 2, keep=True, form="fsub st,st",
                 text=f"fsub st({i}),st; fstp st(0)")
    for i in (1, 2):
        case(f"fxch st{i}", [1.5, 2.25, 8.0], 3)
    for x in (1.5, -2.25, 0.0, 3.4028234e38, 1e-40):
        case("fstp dword [rbx+8]", [x], 0, form="fstp m32")
    c = case("fstp dword [rbx+8]", [3.0], 0, form="fstp m32", buf={16: 1.0000000001})
    c.pre_asm += ["fmul qword [rbx+16]"]                          # a non-float32 ST0 rounds on the store
    for i in (1, 2):
        case(f"fstp st{i}", [1.5, 2.25, 8.0], 2)
    case("fstp st0", [1.5, 2.25, 8.0], 2)


# ---- output ----------------------------------------------------------------------------------------------------
def emit_case(c: Case, text: list[str], data: list[str]) -> None:
    i = c.idx
    R = i * REC
    L = text.append
    sub = {"@BUF": f"c{i}_buf", "@CASE": f"case_{i}"}

    def S(s: str) -> str:
        for k, v in sub.items():
            s = s.replace(k, v)
        return s

    L(f"case_{i}:    ; {c.text}")
    text.extend(PRECOND[c.pre])
    L("    mov [rel t_real_rsp], rsp")
    L(f"    mov qword [rel t_rec], out+{R}")
    L(f"    mov qword [rel t_buf], c{i}_buf")
    for k, r in enumerate(LOAD_ORDER):
        if r == RBX and c.usebuf:
            continue
        L(f"    mov {R64[r]}, [rel c{i}_in+{8 * k}]")
    xs = sorted(c.xmm)
    for n in range(16):
        if n in c.xmm:
            L(f"    movups xmm{n}, [rel c{i}_xin+{16 * xs.index(n)}]")
        else:
            L(f"    pxor xmm{n}, xmm{n}")
    if c.x87:
        for k in range(len(c.x87[0])):
            L(f"    fld dword [rel c{i}_fin+{4 * k}]")
    if c.usebuf:
        L(f"    lea rbx, [rel c{i}_buf]")
    if c.stack:
        L(f"    lea rsp, [rel c{i}_buf+32]")
    for l in c.pre_asm:
        L("    " + S(l))
    L("    mov [rel t_base_rsp], rsp")
    if c.insn_label:
        L(".insn:")
    for l in c.insn:
        L(S(l) if l.endswith(":") else "    " + S(l))
    # ---- dump: the x87 results first (they land in the record and in the buffer), then the shared routine
    if c.x87:
        depth = c.x87[1]
        if depth >= 1:
            L(f"    fstp dword [rel out+{R + OFF_X87}]")
            for k in range(depth - 1):
                if c.x87[2]:
                    L(f"    fstp dword [rel c{i}_buf+{32 + 4 * k}]")
                else:
                    L("    fstp st0")
    L("    jmp insn_dump")
    for l in c.tail:
        L(S(l) if l.endswith(":") else "    " + S(l))
    # ---- data
    data.append("align 16")
    data.append(f"c{i}_buf:")
    for k in range(0, 64, 8):
        if k in c.bufaddr:
            data.append(f"    dq {S(c.bufaddr[k])}")
        else:
            data.append(f"    dq {int.from_bytes(c.buf[k:k + 8], 'little'):#x}")
    data.append(f"c{i}_in:")
    for r in LOAD_ORDER:
        data.append(f"    dq {c.regs[r]:#x}")
    data.append("align 16")
    data.append(f"c{i}_xin:")
    for n in sorted(c.xmm):
        lo, hi = c.xmm[n]
        data.append(f"    dq {lo:#x}, {hi:#x}")
    if c.x87:
        data.append(f"c{i}_fin:")
        for p in c.x87[0]:
            data.append(f"    dd {p:#x}")


def dump_routine() -> list[str]:
    """insn_dump: store GPRs, flags, xmm and the buffer into the case's record, restore the host stack, return to
    main. Reached by `jmp` right after the instruction under test (or its x87 epilogue); it must not disturb any
    flag before they are read."""
    L = []
    a = L.append
    a("global insn_dump")
    a("insn_dump:")
    a("    mov [rel t_tmp], rax")
    a("    mov rax, [rel t_rec]")
    a("    mov [rax+8], rcx")
    for k, cc in enumerate(("o", "b", "e", "s", "p")):
        a(f"    set{cc} cl")
        a(f"    mov [rax+{OFF_FLAGS + k}], cl")
    a("    mov rcx, rsp")
    a("    sub rcx, [rel t_base_rsp]")
    a("    mov [rax+32], rcx")
    a("    mov rcx, [rel t_tmp]")
    a("    mov [rax], rcx")
    for r in range(2, 16):
        if r != RSP:
            a(f"    mov [rax+{8 * r}], {R64[r]}")
    for n in range(16):
        a(f"    movups [rax+{OFF_XMM + 16 * n}], xmm{n}")
    a("    mov rcx, [rel t_buf]")
    for k in range(4):
        a(f"    movups xmm0, [rcx+{16 * k}]")
        a(f"    movups [rax+{OFF_BUF + 16 * k}], xmm0")
    a("    mov rsp, [rel t_real_rsp]")
    a("    ret")
    return L


def meta_of(c: Case) -> dict:
    return {"case": c.idx, "form": c.form, "text": c.text, "flags": c.mask,
            "x87": bool(c.x87 and c.x87[1] >= 1)}


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--asm", required=True)
    ap.add_argument("--meta", required=True)
    args = ap.parse_args()

    gen_alu()
    gen_unary()
    gen_mov()
    gen_movx()
    gen_lea()
    gen_shift()
    gen_mul_div()
    gen_bits()
    gen_cond()
    gen_misc()
    gen_strings()
    gen_sse()
    gen_x87()

    n = len(CASES)
    text: list[str] = []
    data: list[str] = []
    for c in CASES:
        emit_case(c, text, data)
    head = [
        "; generated by tools/x86rc/tests/gen_insn.py - the x86rc instruction differential test; do not edit",
        "default rel", "global main", "section .text", "main:",
        "    push rbx", "    push rbp", "    push r12", "    push r13", "    push r14", "    push r15",
        "    sub rsp, 8",
    ]
    head += [f"    call case_{i}" for i in range(n)]
    head += [
        "    lea rsi, [rel out]",
        f"    mov edx, {n * REC}",
        ".w:",
        "    mov eax, 1",
        "    mov edi, 1",
        "    syscall",
        "    test rax, rax",
        "    jle .fail",
        "    add rsi, rax",
        "    sub rdx, rax",
        "    jne .w",
        "    xor eax, eax",
        ".out:",
        "    add rsp, 8", "    pop r15", "    pop r14", "    pop r13", "    pop r12", "    pop rbp", "    pop rbx",
        "    ret",
        ".fail:",
        "    mov eax, 1",
        "    jmp .out",
    ]
    head += dump_routine()
    tail = [
        "section .data", "align 16", "t_real_rsp: dq 0", "t_base_rsp: dq 0", "t_rec: dq 0", "t_buf: dq 0",
        "t_tmp: dq 0",
    ] + data + [
        "section .bss", "align 16", f"out: resb {n * REC}",
        "section .note.GNU-stack noalloc noexec nowrite progbits",
    ]
    with open(args.asm, "w", encoding="utf-8") as f:
        f.write("\n".join(head + text + tail) + "\n")
    with open(args.meta, "w", encoding="utf-8") as f:
        for c in CASES:
            f.write(json.dumps(meta_of(c), separators=(",", ":")) + "\n")
    print(f"gen_insn: {n} cases", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
