"""disasm.py - one objdump (Intel syntax, --no-show-raw-insn) instruction text -> ir.Insn.

The grammar is what objdump 2.46 prints for x86-64 code. Anything outside it raises DecodeError, which analysis.py
reports as `0x<addr>: cannot decode: <text>` when (and only when) the instruction is reachable.
"""
from __future__ import annotations

import re

from ir import Imm, Insn, Mem, Operand, R8, R8H, R16, R32, R64, Reg

MASK64 = 0xFFFFFFFFFFFFFFFF


class DecodeError(Exception):
    """The instruction text is outside the grammar; args[0] says why."""


_REGS = frozenset(R64) | frozenset(R32) | frozenset(R16) | frozenset(R8) | frozenset(R8H) \
    | frozenset(f"xmm{i}" for i in range(16))
_ST = re.compile(r"^st(?:\(([0-7])\))?$")
_SIZES = {"BYTE": 8, "WORD": 16, "DWORD": 32, "QWORD": 64, "TBYTE": 80, "XMMWORD": 128}
_SEGS = ("es", "cs", "ss", "ds")

# words objdump prints before the mnemonic
_KEEP_PREFIXES = frozenset(("rep", "repz", "repe", "repnz", "repne", "lock", "bnd", "notrack", "xacquire", "xrelease"))
_DROP_PREFIXES = frozenset(("cs", "ds", "es", "ss", "data16", "addr32"))   # redundant on the nop padding only
_BAD_PREFIXES = frozenset(("fs", "gs"))
_PREFIXES = _KEEP_PREFIXES | _DROP_PREFIXES | _BAD_PREFIXES

_COND_JUMPS = frozenset(("jo", "jno", "jb", "jae", "je", "jne", "jbe", "ja", "js", "jns", "jp", "jnp", "jl", "jge",
                         "jle", "jg", "jrcxz", "jecxz", "loop", "loope", "loopne"))

_COMMENT = re.compile(r"\s+#\s*(?:0x)?([0-9a-f]+)(?:\s+<[^>]*>)?\s*$")           # "   # 6cbafd4 <ui_mx>"
_TARGET = re.compile(r"^([0-9a-f]+)(?:\s+<[^>]*>)?$")                             # "402670 <foo+0x20>"
_MEM = re.compile(r"^(?:(BYTE|WORD|DWORD|QWORD|TBYTE|XMMWORD)\s+PTR\s+)?(?:([a-z]{2}):)?(?:\[(.*)\]|(0x[0-9a-f]+))$")
_PIECE = re.compile(r"[+-]?[^+-]+")
_NUM = re.compile(r"^(?:0x[0-9a-f]+|\d+)$")


def is_branch_mnemonic(mnem: str) -> bool:
    return mnem in ("call", "jmp") or mnem in _COND_JUMPS


def split_operands(text: str) -> list[str]:
    """Split at the commas outside [], () and <>."""
    out: list[str] = []
    depth = 0
    cur: list[str] = []
    for ch in text:
        if ch in "[(<":
            depth += 1
        elif ch in "])>":
            depth -= 1
        if ch == "," and depth == 0:
            out.append("".join(cur).strip())
            cur = []
        else:
            cur.append(ch)
    tail = "".join(cur).strip()
    if tail or out:
        out.append(tail)
    return out


def _number(tok: str) -> int:
    return int(tok, 16) if tok.startswith("0x") else int(tok, 10)


def _signed64(v: int) -> int:
    v &= MASK64
    return v - (1 << 64) if v >> 63 else v


def _register(name: str) -> Reg | None:
    if name in _REGS:
        return Reg(name)
    m = _ST.match(name)
    if m:
        return Reg(f"st({m.group(1) or 0})")
    return None


def _memory(op: str, next_addr: int, comment: int | None) -> Mem | None:
    m = _MEM.match(op)
    if not m:
        return None
    size, seg, inner, absolute = m.groups()
    if seg is not None and seg not in _SEGS:
        raise DecodeError(f"unsupported segment override {seg}:")
    width = _SIZES[size] if size else 0
    if absolute is not None:                                  # ds:0x1234
        return Mem(width, None, None, 1, int(absolute, 16), seg)
    base: str | None = None
    index: str | None = None
    scale = 1
    disp = 0
    rip = False
    for piece in _PIECE.findall(inner.replace(" ", "")):
        sign = -1 if piece[0] == "-" else 1
        body = piece.lstrip("+-")
        if _NUM.match(body):
            disp += sign * _number(body)
        elif sign < 0:
            raise DecodeError(f"negative register term in [{inner}]")
        elif body == "rip":
            rip = True
        elif "*" in body:
            reg, _, sc = body.partition("*")
            if sc not in ("1", "2", "4", "8") or index is not None:
                raise DecodeError(f"bad index term {body} in [{inner}]")
            scale = int(sc)
            if reg in ("riz", "eiz"):
                scale = 1                                      # a SIB index that is always zero: no index
            elif reg in _REGS:
                index = reg
            else:
                raise DecodeError(f"unknown index register {reg} in [{inner}]")
        elif body in _REGS and base is None:
            base = body
        else:
            raise DecodeError(f"cannot parse [{inner}]")
    if rip:
        if base is not None or index is not None:
            raise DecodeError(f"rip with another register in [{inner}]")
        target = (next_addr + _signed64(disp)) & MASK64
        if comment is not None and comment != target:
            raise DecodeError(f"rip-relative operand resolves to {target:#x} but objdump says {comment:#x} "
                              "(wrong instruction length?)")
        return Mem(width, None, None, 1, target, seg)
    return Mem(width, base, index, scale, _signed64(disp) if disp >= 1 << 63 else disp, seg)


def _operand(text: str, next_addr: int, comment: int | None) -> Operand:
    reg = _register(text)
    if reg is not None:
        return reg
    if _NUM.match(text):
        return Imm(_number(text))
    mem = _memory(text, next_addr, comment)
    if mem is not None:
        return mem
    raise DecodeError(f"cannot parse operand {text!r}")


def decode(addr: int, size: int, body: str) -> Insn:
    """The Insn at `addr` of `size` bytes whose objdump text is `body` ("mov    rdi,0x421fe0")."""
    text = " ".join(body.split())
    head = body
    comment: int | None = None
    m = _COMMENT.search(head)
    if m:
        comment = int(m.group(1), 16)
        head = head[:m.start()]
    rest = head.strip()
    prefixes: list[str] = []
    while True:
        word, _, tail = rest.partition(" ")
        if word not in _PREFIXES:
            break
        if not tail.strip():
            raise DecodeError(f"stray prefix {word}")
        prefixes.append(word)
        rest = tail.lstrip()
    mnem, _, ops_text = rest.partition(" ")
    ops_text = ops_text.strip()
    if not mnem or mnem.startswith(("(", ".", "rex")):
        raise DecodeError(f"{mnem or 'empty text'} is not an instruction (a bad encoding or a stray prefix)")
    for p in prefixes:
        if p in _BAD_PREFIXES:
            raise DecodeError(f"{p}: segment (thread-local) accesses are not supported")
    drop = [p for p in prefixes if p in _DROP_PREFIXES]
    if drop and mnem != "nop":
        raise DecodeError(f"unexpected prefix {drop[0]} before {mnem}")
    keep = [p for p in prefixes if p in _KEEP_PREFIXES]
    if keep:
        mnem = " ".join(keep + [mnem])
    if "fs:" in ops_text or "gs:" in ops_text:
        raise DecodeError("fs:/gs: segment (thread-local) accesses are not supported")

    nxt = addr + size
    if is_branch_mnemonic(mnem) and ops_text and ops_text not in _REGS:
        t = _TARGET.match(ops_text)
        if t:
            return Insn(addr, size, mnem, (), int(t.group(1), 16), text)
    ops = tuple(_operand(o, nxt, comment) for o in split_operands(ops_text)) if ops_text else ()
    return Insn(addr, size, mnem, ops, None, text)
