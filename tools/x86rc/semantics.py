"""semantics.py - C for one x86 instruction (S3).

emit(insn, e) writes, through the ir.Emitter `e`, the C statements that perform one non-control instruction.
It translates exactly the forms in FORMS (Appendix A of docs/superpowers/plans/2026-11-27-assemblycraft-web-build.md,
minus call/jmp/jXX/ret, which codegen.py owns; setXX and cmovXX take every condition of ir.CONDS); any other form
raises ir.Unsupported(insn). cond(cc, e) is the C condition of jXX, setXX and cmovXX.

Flags follow Appendix B: a flag the architecture leaves undefined is not touched. The helpers the emitted C
calls live in runtime/rc_ops.h (all prefixed rc_).

Shape of the emitted C: every operand is first read into a fresh, initialised temporary (`uint32_t t3 = ...;`),
then the result and the flags are computed from the temporaries and written with e.put and the flag locals. So a
destination register that also appears in a source address, or an operand that is both read and written, is
always read before it is written. Each line ends with ';' except the one-line loops of the string instructions.
"""
from __future__ import annotations

from ir import CONDS, Emitter, Imm, Insn, Mem, Reg, Unsupported

__all__ = ["emit", "cond", "FORMS"]

_U = {8: "uint8_t", 16: "uint16_t", 32: "uint32_t", 64: "uint64_t"}
_S = {8: "int8_t", 16: "int16_t", 32: "int32_t", 64: "int64_t"}

# ---- the forms this module translates (Insn.form() keys) -------------------------------------------------------
# Appendix A without control flow; "-" = no operands. setXX / cmovXX are added for every condition below.

_FORM_TABLE = {
    "adc": "r32,i",
    "add": "m32,i m32,r32 m64,i m64,r64 m8,r8 r32,i r32,m32 r32,r32 r64,i r64,m64 r64,r64 r8,i",
    "addsd": "x,m64 x,x",
    "addss": "x,m32 x,x",
    "and": "m16,i m32,i m32,r32 m8,i r32,i r32,m32 r32,r32 r8,i r8,m8 r8,r8",
    "andnps": "x,x",
    "andpd": "x,m128",
    "andps": "x,m128 x,x",
    "bsf": "r32,r32",
    "bsr": "r32,r32",
    "bt": "m32,i m32,r32 m64,r64 r32,i r32,r32 r64,r64",
    "btr": "m32,i m32,r32 r32,r32",
    "bts": "m16,r16 m32,i m32,r32 m64,r64 r32,i r32,r32 r64,r64",
    "cdq": "-",
    "cmp": "m16,i m16,r16 m32,i m32,r32 m64,i m64,r64 m8,i m8,r8 r16,m16 r32,i r32,m32 r32,r32 r64,i r64,m64 "
           "r64,r64 r8,i r8,m8 r8,r8 r8h,i",
    "cmpltss": "x,x",
    "cmpunordss": "x,x",
    "comisd": "x,m64 x,x",
    "comiss": "x,m32 x,x",
    "ucomiss": "x,m32 x,x",
    "cvtsd2si": "r32,x",
    "cvtsd2ss": "x,x",
    "cvtsi2sd": "x,m32 x,r32 x,r64",
    "cvtsi2ss": "x,m32 x,r32 x,r64",
    "cvtss2sd": "x,m32 x,x",
    "cvtss2si": "r32,x r64,x",
    "cvttsd2si": "r32,x r64,x",
    "cvttss2si": "r32,m32 r32,x",
    "dec": "m16 m32 m8 r32 r64",
    "inc": "m16 m32 m8 r32 r64 r8 r8h",
    "div": "m32 r32 r64",
    "idiv": "m32 r32",
    "divsd": "x,x",
    "divss": "x,m32 x,x",
    "f2xm1": "-",
    "faddp": "st,st",
    "fld": "m32 st",
    "fld1": "-",
    "fmul": "m64",
    "fpatan": "-",
    "frndint": "-",
    "fscale": "-",
    "fsincos": "-",
    "fstp": "m32 st",
    "fsub": "st,st",
    "fxch": "st",
    "imul": "r32,m32 r32,m32,i r32,r32 r32,r32,i r64,r64 r64,r64,i",
    "lea": "r32,m r64,m",
    "leave": "-",
    "maxsd": "x,x",
    "maxss": "x,m32 x,x",
    "minsd": "x,m64",
    "minss": "x,m32 x,x",
    "mov": "m16,i m16,r16 m32,i m32,r32 m64,i m64,r64 m8,i m8,r8 r16,m16 r32,i r32,m32 r32,r32 r64,i r64,m64 "
           "r64,r64 r8,i r8,m8",
    "movabs": "r64,i",
    "movapd": "x,x",
    "movaps": "x,x",
    "movd": "r32,x x,r32",
    "movdqa": "x,m128",
    "movdqu": "m128,x x,m128",
    "movsd": "m64,x x,m64 x,x",
    "movss": "m32,x x,m32 x,x",
    "movups": "m128,x x,m128",
    "movsx": "r32,m16 r32,m8 r32,r16",
    "movsxd": "r64,r32",
    "movzx": "r32,m16 r32,m8 r32,r16 r32,r8 r32,r8h",
    "mulsd": "x,m64 x,x",
    "mulss": "x,m32 x,x",
    "neg": "r32 r64",
    "not": "r32",
    "nop": "- m16 m32",
    "or": "m32,i m32,r32 m8,i m8,r8 r32,i r32,m32 r32,r32 r64,m64 r64,r64 r8,i r8,m8 r8,r8",
    "pcmpeqb": "x,m128 x,x",
    "pmovmskb": "r32,x",
    "pxor": "x,x",
    "pop": "r64",
    "push": "m64 r64",
    "rdtsc": "-",
    "rep movs": "m32,m32 m64,m64 m8,m8",
    "rep stos": "m32,r32 m64,r64 m8,r8",
    "repz cmps": "m32,m32 m64,m64 m8,m8",
    "repz scas": "r32,m32 r64,m64",
    "rol": "r16,i",
    "roundsd": "x,x,i",
    "roundss": "x,m32,i x,x,i",
    "sar": "r32,i r32,r8",
    "shl": "m32,i r32,i r32,r8 r64,i r64,r8",
    "shr": "r32,i r32,r8 r64,i",
    "sqrtss": "x,x",
    "sub": "m32,i m32,r32 m8,r8 r32,i r32,m32 r32,r32 r64,i r64,m64 r64,r64 r8,i r8,m8",
    "subsd": "x,m64 x,x",
    "subss": "x,m32 x,x",
    "syscall": "-",
    "test": "m16,i m32,i m32,r32 m8,i r32,i r32,r32 r64,r64 r8,i r8,r8",
    "xchg": "m32,r32 r16,r16 r32,r32 r64,r64",
    "xor": "m32,i m32,r32 r32,i r32,m32 r32,r32",
    "xorpd": "x,x",
    "xorps": "x,x",
}
_CMOV_SHAPES = ("r32,r32", "r32,m32", "r64,r64", "r64,m64")


def _build_forms() -> frozenset[str]:
    forms = set()
    for mn, kinds in _FORM_TABLE.items():
        for k in kinds.split():
            forms.add(mn if k == "-" else f"{mn} {k}")
    for cc in CONDS:
        forms.add(f"set{cc} r8")
        for k in _CMOV_SHAPES:
            forms.add(f"cmov{cc} {k}")
    return frozenset(forms)


FORMS: frozenset[str] = _build_forms()


# ---- emission context ------------------------------------------------------------------------------------------

class _G:
    """The instruction being translated and its emitter."""

    def __init__(self, insn: Insn, e: Emitter):
        self.insn = insn
        self.e = e
        self.ops = insn.ops

    def line(self, c: str) -> None:
        self.e.line(c)

    def lines(self, cs: list[str]) -> None:
        for c in cs:
            self.e.line(c)

    def tmp(self, ctype: str, expr: str) -> str:
        n = self.e.fresh()
        self.e.line(f"{ctype} {n} = {expr};")
        return n

    def rd(self, op, w: int) -> str:
        """Temporary of the unsigned type of width w holding the operand's value."""
        t = _U[w]
        return self.tmp(t, f"({t}){self.e.get(op, w)}")

    def fw(self, f: str) -> str:
        return self.e.flag(f, True)

    def fr(self, f: str) -> str:
        return self.e.flag(f)


_H = {}


def _h(*mnemonics):
    def deco(fn):
        for m in mnemonics:
            _H[m] = fn
        return fn
    return deco


# ---- flag computations (statement lists, so the string loops can inline them) ------------------------------------

def _zsp(g: _G, w: int, r: str) -> list[str]:
    return [f"{g.fw('zf')} = {r} == 0;",
            f"{g.fw('sf')} = {r} >> {w - 1};",
            f"{g.fw('pf')} = rc_pf({r});"]


def _sub_flags(g: _G, w: int, a: str, b: str, r: str) -> list[str]:
    """CF OF ZF SF PF of r = a - b. After a subtraction SF != OF is exactly the signed a < b, so OF is written as
    SF ^ (a < b): C compilers then fold jl/jge/jle/jg/setl/cmovl after cmp/sub into a single compare, which the
    bit-trick form ((a ^ b) & (a ^ r)) >> (w-1) does not allow."""
    s = _S[w]
    return [f"{g.fw('cf')} = {a} < {b};",
            f"{g.fw('of')} = (({s}){a} < ({s}){b}) ^ ({r} >> {w - 1});"] + _zsp(g, w, r)


# ---- moves -----------------------------------------------------------------------------------------------------

@_h("mov", "movabs")
def _mov(g: _G) -> None:
    dst, src = g.ops
    if isinstance(dst, Reg) and isinstance(src, Reg) and dst.kind == "r64" and dst.name == src.name:
        return                                     # mov r64,r64 onto itself changes nothing
    g.e.put(dst, dst.width, g.e.get(src, dst.width))


@_h("movzx")
def _movzx(g: _G) -> None:
    dst, src = g.ops
    g.e.put(dst, 32, f"(uint32_t){g.e.get(src, src.width)}")


@_h("movsx")
def _movsx(g: _G) -> None:
    dst, src = g.ops
    sw = src.width
    g.e.put(dst, 32, f"(uint32_t)(int32_t)({_S[sw]})({_U[sw]})({g.e.get(src, sw)})")


@_h("movsxd")
def _movsxd(g: _G) -> None:
    dst, src = g.ops
    g.e.put(dst, 64, f"(uint64_t)(int64_t)(int32_t)(uint32_t)({g.e.get(src, 32)})")


@_h("lea")
def _lea(g: _G) -> None:
    dst, m = g.ops
    g.e.put(dst, dst.width, f"({_U[dst.width]})({g.e.addr(m)})")


@_h("xchg")
def _xchg(g: _G) -> None:
    a, b = g.ops
    if isinstance(a, Mem):                         # xchg m32,r32: implicitly locked
        v = g.rd(b, 32)
        ua = g.tmp("uint64_t", g.e.addr(a))
        old = g.tmp("uint32_t", f"rc_xchg32({ua}, {v})")
        g.e.put(b, 32, old)
        return
    w = a.width
    x = g.rd(a, w)
    y = g.rd(b, w)
    g.e.put(a, w, y)
    g.e.put(b, w, x)


@_h("push")
def _push(g: _G) -> None:
    t = g.tmp("uint64_t", g.e.get(g.ops[0], 64))   # read before rsp moves: push rsp and push [rsp+8] see the old rsp
    rsp = g.e.reg("rsp", True)
    g.line(f"{rsp} -= 8;")
    g.line(f"rc_st64({rsp}, {t});")


@_h("pop")
def _pop(g: _G) -> None:
    rsp = g.e.reg("rsp", True)
    t = g.tmp("uint64_t", f"rc_ld64({rsp})")
    g.line(f"{rsp} += 8;")
    g.e.put(g.ops[0], 64, t)                       # pop rsp ends with the popped value


@_h("leave")
def _leave(g: _G) -> None:
    rsp = g.e.reg("rsp", True)
    rbp = g.e.reg("rbp", True)
    g.line(f"{rsp} = {rbp};")
    g.line(f"{rbp} = rc_ld64({rsp});")
    g.line(f"{rsp} += 8;")


@_h("cdq")
def _cdq(g: _G) -> None:
    rax = g.e.reg("rax")
    rdx = g.e.reg("rdx", True)
    g.line(f"{rdx} = ((uint32_t){rax} >> 31) ? 0xffffffffull : 0ull;")


@_h("nop")
def _nop(g: _G) -> None:
    pass


@_h("rdtsc")
def _rdtsc(g: _G) -> None:
    t = g.tmp("uint64_t", "rc_rdtsc()")
    g.line(f"{g.e.reg('rax', True)} = (uint32_t){t};")
    g.line(f"{g.e.reg('rdx', True)} = {t} >> 32;")


@_h("syscall")
def _syscall(g: _G) -> None:
    e = g.e
    args = ", ".join(f"(int64_t){e.reg(r)}" for r in ("rax", "rdi", "rsi", "rdx", "r10", "r8", "r9"))
    g.line(f"{e.reg('rax', True)} = (uint64_t)rc_syscall({args});")


# ---- conditions ------------------------------------------------------------------------------------------------

_CC_ALIAS = {"z": "e", "nz": "ne", "c": "b", "nc": "ae", "nae": "b", "nb": "ae", "na": "be", "nbe": "a",
             "pe": "p", "po": "np", "nge": "l", "nl": "ge", "ng": "le", "nle": "g"}


def cond(cc: str, e: Emitter) -> str:
    """C int expression (0/1) of condition code cc over the flag locals."""
    c = _CC_ALIAS.get(cc, cc)
    if c == "o": return e.flag("of")
    if c == "no": return f"!{e.flag('of')}"
    if c == "b": return e.flag("cf")
    if c == "ae": return f"!{e.flag('cf')}"
    if c == "e": return e.flag("zf")
    if c == "ne": return f"!{e.flag('zf')}"
    if c == "be": return f"({e.flag('cf')} || {e.flag('zf')})"
    if c == "a": return f"!({e.flag('cf')} || {e.flag('zf')})"
    if c == "s": return e.flag("sf")
    if c == "ns": return f"!{e.flag('sf')}"
    if c == "p": return e.flag("pf")
    if c == "np": return f"!{e.flag('pf')}"
    if c == "l": return f"({e.flag('sf')} != {e.flag('of')})"
    if c == "ge": return f"({e.flag('sf')} == {e.flag('of')})"
    if c == "le": return f"({e.flag('zf')} || {e.flag('sf')} != {e.flag('of')})"
    if c == "g": return f"(!{e.flag('zf')} && {e.flag('sf')} == {e.flag('of')})"
    raise Unsupported(cc)


def _setcc(g: _G) -> None:
    g.e.put(g.ops[0], 8, f"(uint8_t)({cond(g.insn.mnem[3:], g.e)})")


def _cmovcc(g: _G) -> None:
    dst, src = g.ops
    w = dst.width
    t = _U[w]
    c = g.tmp("uint8_t", cond(g.insn.mnem[4:], g.e))
    # The destination is written either way: a 32-bit destination is zero-extended even when the condition is false.
    g.e.put(dst, w, f"{c} ? ({t}){g.e.get(src, w)} : ({t}){g.e.get(dst, w)}")


# ---- integer ALU -----------------------------------------------------------------------------------------------

@_h("add", "adc", "sub", "cmp", "and", "or", "xor", "test")
def _alu(g: _G) -> None:
    mn = g.insn.mnem
    dst, src = g.ops
    w = dst.width
    t = _U[w]
    a = g.rd(dst, w)
    b = g.rd(src, w)
    if mn == "add":
        r = g.tmp(t, f"({t})({a} + {b})")
        g.line(f"{g.fw('cf')} = {r} < {a};")
        g.line(f"{g.fw('of')} = (({a} ^ {r}) & ({b} ^ {r})) >> {w - 1};")
        g.lines(_zsp(g, w, r))
    elif mn == "adc":
        c = g.tmp("uint8_t", g.fr("cf"))
        r = g.tmp(t, f"({t})({a} + {b} + {c})")
        g.line(f"{g.fw('cf')} = ({r} < {a}) || ({c} && {r} == {a});")
        g.line(f"{g.fw('of')} = (({a} ^ {r}) & ({b} ^ {r})) >> {w - 1};")
        g.lines(_zsp(g, w, r))
    elif mn in ("sub", "cmp"):
        r = g.tmp(t, f"({t})({a} - {b})")
        g.lines(_sub_flags(g, w, a, b, r))
    else:
        op = {"and": "&", "or": "|", "xor": "^", "test": "&"}[mn]
        r = g.tmp(t, f"({t})({a} {op} {b})")
        g.line(f"{g.fw('cf')} = 0;")
        g.line(f"{g.fw('of')} = 0;")
        g.lines(_zsp(g, w, r))
    if mn not in ("cmp", "test"):
        g.e.put(dst, w, r)


@_h("neg")
def _neg(g: _G) -> None:
    dst, = g.ops
    w = dst.width
    t = _U[w]
    a = g.rd(dst, w)
    r = g.tmp(t, f"({t})(0 - {a})")
    g.line(f"{g.fw('cf')} = {a} != 0;")
    g.line(f"{g.fw('of')} = ({a} & {r}) >> {w - 1};")
    g.lines(_zsp(g, w, r))
    g.e.put(dst, w, r)


@_h("not")
def _not(g: _G) -> None:
    dst, = g.ops
    w = dst.width
    a = g.rd(dst, w)
    g.e.put(dst, w, f"({_U[w]})~{a}")


@_h("inc", "dec")
def _incdec(g: _G) -> None:                        # CF is not affected
    dst, = g.ops
    w = dst.width
    t, s = _U[w], _S[w]
    a = g.rd(dst, w)
    # OF = SF ^ (true result < 0), as for _sub_flags: a + 1 < 0 is a < -1, a - 1 < 0 is a < 1 (signed).
    if g.insn.mnem == "inc":
        r = g.tmp(t, f"({t})({a} + 1)")
        g.line(f"{g.fw('of')} = (({s}){a} < -1) ^ ({r} >> {w - 1});")
    else:
        r = g.tmp(t, f"({t})({a} - 1)")
        g.line(f"{g.fw('of')} = (({s}){a} < 1) ^ ({r} >> {w - 1});")
    g.lines(_zsp(g, w, r))
    g.e.put(dst, w, r)


@_h("shl", "shr", "sar")
def _shift(g: _G) -> None:
    mn = g.insn.mnem
    dst, cnt = g.ops
    w = dst.width
    t, s = _U[w], _S[w]
    a = g.rd(dst, w)
    if isinstance(cnt, Imm):
        n = cnt.value & (w - 1)
        if n == 0:                                 # no flag changes; a 32-bit register is still rewritten
            g.e.put(dst, w, a)
            return
        if mn == "shl":
            r = g.tmp(t, f"({t})({a} << {n})")
            g.line(f"{g.fw('cf')} = ({a} >> {w - n}) & 1;")
            of = f"({r} >> {w - 1}) ^ {g.fr('cf')}"
        elif mn == "shr":
            r = g.tmp(t, f"({t})({a} >> {n})")
            g.line(f"{g.fw('cf')} = ({a} >> {n - 1}) & 1;")
            of = f"{a} >> {w - 1}"
        else:
            r = g.tmp(t, f"({t})(({s}){a} >> {n})")
            g.line(f"{g.fw('cf')} = (({s}){a} >> {n - 1}) & 1;")
            of = "0"
        g.lines(_zsp(g, w, r))
        if n == 1:                                 # OF is defined for a count of 1 only
            g.line(f"{g.fw('of')} = {of};")
        g.e.put(dst, w, r)
        return
    n = g.tmp("unsigned", f"(unsigned)({g.e.get(cnt, 8)}) & {w - 1}u")
    if mn == "shl":
        r = g.tmp(t, f"({t})({a} << {n})")
        cfv = f"({a} >> ({w} - {n})) & 1"
        ofv = f"({r} >> {w - 1}) ^ {g.fr('cf')}"
    elif mn == "shr":
        r = g.tmp(t, f"({t})({a} >> {n})")
        cfv = f"({a} >> ({n} - 1)) & 1"
        ofv = f"{a} >> {w - 1}"
    else:
        r = g.tmp(t, f"({t})(({s}){a} >> {n})")
        cfv = f"(({s}){a} >> ({n} - 1)) & 1"
        ofv = "0"
    cf, zf, sf, pf, of = (g.fw(f) for f in ("cf", "zf", "sf", "pf", "of"))
    # A masked count of 0 changes no flag (the ?: arms keep the old value); the result is written either way.
    g.line(f"{cf} = {n} ? ({cfv}) : {cf};")
    g.line(f"{zf} = {n} ? ({r} == 0) : {zf};")
    g.line(f"{sf} = {n} ? ({r} >> {w - 1}) : {sf};")
    g.line(f"{pf} = {n} ? rc_pf({r}) : {pf};")
    g.line(f"{of} = {n} == 1 ? ({ofv}) : {of};")
    g.e.put(dst, w, r)


@_h("rol")
def _rol(g: _G) -> None:                           # rol r16,imm8
    dst, cnt = g.ops
    c = cnt.value & 31
    if c == 0:                                     # masked count 0: nothing changes
        return
    a = g.rd(dst, 16)
    rot = c & 15
    r = g.tmp("uint16_t", f"(uint16_t)(({a} << {rot}) | ({a} >> {16 - rot}))")
    g.line(f"{g.fw('cf')} = {r} & 1;")
    if c == 1:
        g.line(f"{g.fw('of')} = ({r} >> 15) ^ {g.fr('cf')};")
    g.e.put(dst, 16, r)


@_h("imul")
def _imul(g: _G) -> None:
    ops = g.ops
    dst = ops[0]
    w = dst.width
    s = _S[w]
    ao, bo = (dst, ops[1]) if len(ops) == 2 else (ops[1], ops[2])
    a = g.tmp(s, f"({s}){g.e.get(ao, w)}")
    b = g.tmp(s, f"({s}){g.e.get(bo, w)}")
    if w == 32:
        p = g.tmp("int64_t", f"(int64_t){a} * {b}")
        o = g.tmp("uint8_t", f"{p} != (int32_t){p}")
        g.e.put(dst, 32, f"(uint32_t){p}")
    else:
        p = g.tmp("int64_t", "0")
        o = g.tmp("uint8_t", f"__builtin_mul_overflow({a}, {b}, &{p})")
        g.e.put(dst, 64, f"(uint64_t){p}")
    g.line(f"{g.fw('cf')} = {o};")                 # CF = OF = the product does not fit; ZF SF PF are undefined
    g.line(f"{g.fw('of')} = {o};")


@_h("div", "idiv")
def _div(g: _G) -> None:
    src, = g.ops
    w = src.width
    site = f"0x{g.insn.addr:x}ull"
    rax = g.e.reg("rax", True)
    rdx = g.e.reg("rdx", True)
    signed = g.insn.mnem == "idiv"
    if w == 64 and signed:                         # only div r64 exists in FORMS; never fall into the unsigned path
        raise Unsupported(g.insn)
    if w == 64:                                    # div r64: rdx:rax / divisor, unsigned
        d = g.rd(src, 64)
        hi = g.tmp("uint64_t", rdx)
        lo = g.tmp("uint64_t", rax)
        g.line(f"if ({d} == 0 || {hi} >= {d}) rc_fault({site}, \"divide error\");")
        g.line(f"{rax} = rc_divq64({hi}, {lo}, {d});")
        g.line(f"{rdx} = rc_divr64({hi}, {lo}, {d});")
    elif not signed:                               # div r/m32: edx:eax / divisor
        d = g.rd(src, 32)
        n = g.tmp("uint64_t", f"((uint64_t)(uint32_t){rdx} << 32) | (uint32_t){rax}")
        g.line(f"if ({d} == 0 || ({n} >> 32) >= {d}) rc_fault({site}, \"divide error\");")
        g.line(f"{rax} = (uint32_t)({n} / {d});")
        g.line(f"{rdx} = (uint32_t)({n} % {d});")
    else:                                          # idiv r/m32: edx:eax / divisor, signed
        d = g.tmp("int32_t", f"(int32_t){g.e.get(src, 32)}")
        n = g.tmp("int64_t", f"(int64_t)(((uint64_t)(uint32_t){rdx} << 32) | (uint32_t){rax})")
        q = g.tmp("int64_t", "0")
        g.line(f"if ({d} == 0 || ({d} == -1 && {n} == INT64_MIN)) rc_fault({site}, \"divide error\");")
        g.line(f"{q} = {n} / {d};")
        g.line(f"if ({q} != (int32_t){q}) rc_fault({site}, \"divide error\");")
        g.line(f"{rax} = (uint32_t){q};")
        g.line(f"{rdx} = (uint32_t)({n} % {d});")


# ---- bit instructions ------------------------------------------------------------------------------------------

@_h("bt", "bts", "btr")
def _bt(g: _G) -> None:
    mn = g.insn.mnem
    dst, off = g.ops
    w = dst.width
    t = _U[w]
    cf = g.fw("cf")                                # the only flag defined; PF SF OF are undefined, ZF unaffected
    if isinstance(dst, Reg):
        a = g.rd(dst, w)
        if isinstance(off, Imm):
            bit = str(off.value & (w - 1))
        else:
            bit = g.tmp("unsigned", f"(unsigned)({g.e.get(off, w)}) & {w - 1}u")
        g.line(f"{cf} = ({a} >> {bit}) & 1;")
        if mn == "bts":
            g.e.put(dst, w, f"({t})({a} | (({t})1 << {bit}))")
        elif mn == "btr":
            g.e.put(dst, w, f"({t})({a} & ~(({t})1 << {bit}))")
        return
    if isinstance(off, Imm):                       # memory, immediate offset: the operand itself, bit mod width
        ua = g.tmp("uint64_t", g.e.addr(dst))
        bit = str(off.value & (w - 1))
    else:                                          # memory, register offset: a bit string, signed offset
        lg = {16: 4, 32: 5, 64: 6}[w]
        o = g.tmp(_S[w], f"({_S[w]}){g.e.get(off, w)}")
        ua = g.tmp("uint64_t", f"rc_bt_unit({g.e.addr(dst)}, {o}, {lg})")
        bit = g.tmp("unsigned", f"(unsigned){o} & {w - 1}u")
    v = g.tmp(t, f"rc_ld{w}({ua})")
    g.line(f"{cf} = ({v} >> {bit}) & 1;")
    if mn == "bts":
        g.line(f"rc_st{w}({ua}, ({t})({v} | (({t})1 << {bit})));")
    elif mn == "btr":
        g.line(f"rc_st{w}({ua}, ({t})({v} & ~(({t})1 << {bit})));")


@_h("bsf", "bsr")
def _bsf(g: _G) -> None:                           # only ZF is defined; the destination is unchanged for a zero source
    dst, src = g.ops
    a = g.rd(src, 32)
    r = g.e.reg(dst.full, True)
    g.line(f"{g.fw('zf')} = {a} == 0;")
    idx = f"__builtin_ctz({a})" if g.insn.mnem == "bsf" else f"(31 - __builtin_clz({a}))"
    g.line(f"{r} = {a} ? (uint64_t){idx} : {r};")


# ---- SSE -------------------------------------------------------------------------------------------------------

def _lo(g: _G, op, w: int) -> str:
    """Bits of a scalar xmm source: the low half of an xmm register, or a w-bit load."""
    if isinstance(op, Reg):
        return g.e.xmm(op.num)[0]
    return g.e.get(op, w)


def _x128(g: _G, op) -> tuple[str, str]:
    """(lo, hi) expressions of a 128-bit xmm source: an xmm register or two 64-bit loads."""
    if isinstance(op, Reg):
        return g.e.xmm(op.num)
    ua = g.tmp("uint64_t", g.e.addr(op))
    return f"rc_ld64({ua})", f"rc_ld64({ua} + 8)"


_SCALAR = {   # mnemonic -> (helper, source width); lo = helper(lo, src), the high half is untouched
    "addss": ("rc_addss", 32), "subss": ("rc_subss", 32), "mulss": ("rc_mulss", 32), "divss": ("rc_divss", 32),
    "minss": ("rc_minss", 32), "maxss": ("rc_maxss", 32), "sqrtss": ("rc_sqrtss", 32),
    "cmpltss": ("rc_cmpltss", 32), "cmpunordss": ("rc_cmpunordss", 32),
    "addsd": ("rc_addsd", 64), "subsd": ("rc_subsd", 64), "mulsd": ("rc_mulsd", 64), "divsd": ("rc_divsd", 64),
    "minsd": ("rc_minsd", 64), "maxsd": ("rc_maxsd", 64),
    "cvtsd2ss": ("rc_cvtsd2ss", 64),
}


@_h(*_SCALAR)
def _scalar(g: _G) -> None:
    dst, src = g.ops
    helper, w = _SCALAR[g.insn.mnem]
    s = _lo(g, src, w)
    dlo, _ = g.e.xmm(dst.num, True)
    g.line(f"{dlo} = {helper}({dlo}, {s});")


@_h("cvtss2sd")
def _cvtss2sd(g: _G) -> None:
    dst, src = g.ops
    s = _lo(g, src, 32)
    dlo, _ = g.e.xmm(dst.num, True)
    g.line(f"{dlo} = rc_cvtss2sd({s});")


@_h("cvtsi2ss", "cvtsi2sd")
def _cvtsi2(g: _G) -> None:
    dst, src = g.ops
    w = src.width
    s = f"(int64_t)({_S[w]}){g.e.get(src, w)}"
    dlo, _ = g.e.xmm(dst.num, True)
    if g.insn.mnem == "cvtsi2ss":
        g.line(f"{dlo} = rc_cvtsi2ss({dlo}, {s});")
    else:
        g.line(f"{dlo} = rc_cvtsi2sd({s});")


_CVT2SI = {"cvtss2si": ("rc_cvtss2si", 32), "cvtsd2si": ("rc_cvtsd2si", 64),
           "cvttss2si": ("rc_cvttss2si", 32), "cvttsd2si": ("rc_cvttsd2si", 64)}


@_h(*_CVT2SI)
def _cvt2si(g: _G) -> None:
    dst, src = g.ops
    helper, sw = _CVT2SI[g.insn.mnem]
    g.e.put(dst, dst.width, f"{helper}{dst.width}({_lo(g, src, sw)})")


@_h("roundss", "roundsd")
def _round(g: _G) -> None:
    dst, src, imm = g.ops
    dlo, _ = g.e.xmm(dst.num, True)
    if g.insn.mnem == "roundss":
        g.line(f"{dlo} = rc_roundss({dlo}, {_lo(g, src, 32)}, {imm.value & 0xff}u);")
    else:
        g.line(f"{dlo} = rc_roundsd({_lo(g, src, 64)}, {imm.value & 0xff}u);")


@_h("comiss", "ucomiss", "comisd")
def _comis(g: _G) -> None:
    dst, src = g.ops
    dbl = g.insn.mnem == "comisd"
    ct, cv, w = ("double", "rc_f64", 64) if dbl else ("float", "rc_f32", 32)
    a = g.tmp(ct, f"{cv}({g.e.xmm(dst.num)[0]})")
    b = g.tmp(ct, f"{cv}({_lo(g, src, w)})")
    u = g.tmp("uint8_t", f"__builtin_isunordered({a}, {b})")
    g.line(f"{g.fw('cf')} = {u} || {a} < {b};")    # unordered: ZF PF CF = 1; less: CF; equal: ZF; greater: none
    g.line(f"{g.fw('zf')} = {u} || {a} == {b};")
    g.line(f"{g.fw('pf')} = {u};")
    g.line(f"{g.fw('sf')} = 0;")
    g.line(f"{g.fw('of')} = 0;")


@_h("movss", "movsd")
def _movs(g: _G) -> None:
    dst, src = g.ops
    w = 32 if g.insn.mnem == "movss" else 64
    if isinstance(dst, Mem):                       # store the low scalar
        g.e.put(dst, w, f"({_U[w]}){g.e.xmm(src.num)[0]}")
    elif isinstance(src, Mem):                     # load: the rest of the register becomes 0
        dlo, dhi = g.e.xmm(dst.num, True)
        g.line(f"{dlo} = {g.e.get(src, w)};")
        g.line(f"{dhi} = 0;")
    else:                                          # register to register: only the low scalar moves
        if dst.num == src.num:
            return
        dlo, _ = g.e.xmm(dst.num, True)
        slo, _ = g.e.xmm(src.num)
        if w == 32:
            g.line(f"{dlo} = ({dlo} & 0xffffffff00000000ull) | ({slo} & 0xffffffffull);")
        else:
            g.line(f"{dlo} = {slo};")


@_h("movaps", "movapd", "movups", "movdqu", "movdqa")
def _mov128(g: _G) -> None:
    dst, src = g.ops
    if isinstance(dst, Mem):
        lo, hi = g.e.xmm(src.num)
        ua = g.tmp("uint64_t", g.e.addr(dst))
        g.line(f"rc_st64({ua}, {lo});")
        g.line(f"rc_st64({ua} + 8, {hi});")
        return
    if isinstance(src, Reg) and src.num == dst.num:
        return                                     # register onto itself
    slo, shi = _x128(g, src)
    dlo, dhi = g.e.xmm(dst.num, True)
    g.line(f"{dlo} = {slo};")
    g.line(f"{dhi} = {shi};")


@_h("movd")
def _movd(g: _G) -> None:
    dst, src = g.ops
    if isinstance(dst, Reg) and dst.kind == "r32":  # movd r32,x
        g.e.put(dst, 32, f"(uint32_t){g.e.xmm(src.num)[0]}")
        return
    dlo, dhi = g.e.xmm(dst.num, True)               # movd x,r32: the rest of the register becomes 0
    g.line(f"{dlo} = (uint32_t){g.e.get(src, 32)};")
    g.line(f"{dhi} = 0;")


@_h("andps", "andpd", "andnps", "xorps", "xorpd", "pxor", "pcmpeqb")
def _xlogic(g: _G) -> None:
    mn = g.insn.mnem
    dst, src = g.ops
    slo, shi = _x128(g, src)
    dlo, dhi = g.e.xmm(dst.num, True)
    for d, s in ((dlo, slo), (dhi, shi)):
        if mn in ("andps", "andpd"):
            g.line(f"{d} = {d} & {s};")
        elif mn == "andnps":
            g.line(f"{d} = ~{d} & {s};")
        elif mn == "pcmpeqb":
            g.line(f"{d} = rc_pcmpeqb({d}, {s});")
        else:
            g.line(f"{d} = {d} ^ {s};")


@_h("pmovmskb")
def _pmovmskb(g: _G) -> None:
    dst, src = g.ops
    lo, hi = g.e.xmm(src.num)
    g.e.put(dst, 32, f"rc_pmovmskb({lo}, {hi})")


# ---- x87 (the register stack lives in RC_CPU; see rc_ops.h) ------------------------------------------------------

@_h("fld")
def _fld(g: _G) -> None:
    op, = g.ops
    if isinstance(op, Mem):
        g.line(f"rc_x87_fld_m32({g.e.get(op, 32)});")
    else:
        g.line(f"rc_x87_fld_st({op.num});")


@_h("fstp")
def _fstp(g: _G) -> None:
    op, = g.ops
    if isinstance(op, Mem):
        g.e.put(op, 32, "rc_x87_fstp_m32()")
    else:
        g.line(f"rc_x87_fstp_st({op.num});")


@_h("fmul")
def _fmul(g: _G) -> None:
    g.line(f"rc_x87_fmul_m64({g.e.get(g.ops[0], 64)});")


@_h("fxch")
def _fxch(g: _G) -> None:
    g.line(f"rc_x87_fxch({g.ops[0].num});")


@_h("faddp")
def _faddp(g: _G) -> None:                         # faddp st(i),st
    a, b = g.ops
    if b.num != 0:
        raise Unsupported(g.insn)
    g.line(f"rc_x87_faddp({a.num});")


@_h("fsub")
def _fsub(g: _G) -> None:                          # fsub A,B: A -= B (st,st(i) is D8 E0+i; st(i),st is DC E8+i)
    a, b = g.ops
    g.line(f"rc_x87_fsub({a.num}, {b.num});")


def _x87_noarg(name: str):
    def fn(g: _G) -> None:
        g.line(f"rc_x87_{name}();")
    return fn


for _n in ("fld1", "fsincos", "fpatan", "f2xm1", "fscale", "frndint"):
    _H[_n] = _x87_noarg(_n)


# ---- string instructions (DF = 0) ------------------------------------------------------------------------------

def _str_operand(g: _G, m, base: str) -> None:
    if not (isinstance(m, Mem) and m.base == base and m.index is None and m.disp == 0):
        raise Unsupported(g.insn)


@_h("rep movs")
def _rep_movs(g: _G) -> None:
    dst, src = g.ops
    _str_operand(g, dst, "rdi")
    _str_operand(g, src, "rsi")
    sz = dst.width // 8
    rcx, rsi, rdi = (g.e.reg(r, True) for r in ("rcx", "rsi", "rdi"))
    n = g.tmp("uint64_t", f"{rcx} * {sz}")
    g.line(f"rc_rep_movs({rdi}, {rsi}, {n}, {sz});")
    g.line(f"{rsi} += {n};")
    g.line(f"{rdi} += {n};")
    g.line(f"{rcx} = 0;")


@_h("rep stos")
def _rep_stos(g: _G) -> None:
    dst, acc = g.ops
    _str_operand(g, dst, "rdi")
    w = dst.width
    rcx, rdi = (g.e.reg(r, True) for r in ("rcx", "rdi"))
    g.line(f"rc_rep_stos{w}({rdi}, ({_U[w]}){g.e.get(acc, w)}, {rcx});")
    g.line(f"{rdi} += {rcx} * {w // 8};")
    g.line(f"{rcx} = 0;")


def _repz_loop(g: _G, w: int, a_load: str, b_load: str, advance: list[str]) -> None:
    """repz cmps/scas: compare a with b like `cmp a,b` while rcx != 0 and the operands are equal; the flags are
    those of the last compare, and stay unchanged when rcx is 0."""
    t = _U[w]
    rcx = g.e.reg("rcx", True)
    a, b, r = g.e.fresh(), g.e.fresh(), g.e.fresh()
    body = [f"{t} {a} = {a_load}, {b} = {b_load};", f"{t} {r} = ({t})({a} - {b});"]
    body += _sub_flags(g, w, a, b, r) + advance + [f"{rcx} -= 1;", f"if (!{g.e.flag('zf')}) break;"]
    g.line(f"while ({rcx}) {{ " + " ".join(body) + " }")


@_h("repz cmps")
def _repz_cmps(g: _G) -> None:
    a_op, b_op = g.ops                              # [rsi] compared with [rdi]
    _str_operand(g, a_op, "rsi")
    _str_operand(g, b_op, "rdi")
    w = a_op.width
    rsi, rdi = g.e.reg("rsi", True), g.e.reg("rdi", True)
    _repz_loop(g, w, f"rc_ld{w}({rsi})", f"rc_ld{w}({rdi})", [f"{rsi} += {w // 8};", f"{rdi} += {w // 8};"])


@_h("repz scas")
def _repz_scas(g: _G) -> None:
    acc, m = g.ops                                  # the accumulator compared with [rdi]
    _str_operand(g, m, "rdi")
    w = m.width
    rdi = g.e.reg("rdi", True)
    _repz_loop(g, w, f"({_U[w]}){g.e.get(acc, w)}", f"rc_ld{w}({rdi})", [f"{rdi} += {w // 8};"])


# ---- entry points ----------------------------------------------------------------------------------------------

def emit(insn: Insn, e: Emitter) -> None:
    """Write the C of one non-control instruction through e; Unsupported(insn) for any form outside FORMS."""
    if insn.form() not in FORMS:
        raise Unsupported(insn)
    mn = insn.mnem
    h = _H.get(mn)
    if h is None:
        h = _setcc if mn.startswith("set") else _cmovcc
    h(_G(insn, e))


def _check_tables() -> None:
    missing = [m for m in _FORM_TABLE if m not in _H]
    if missing:
        raise AssertionError(f"semantics.py: mnemonics without a handler: {missing}")


_check_tables()
