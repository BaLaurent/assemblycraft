"""ir.py - x86rc's shared model (contract: changed only by the orchestrator).

Insn and its operands are what disasm.py builds from objdump; Program and Region are what analysis.py hands to
codegen.py; Emitter is how semantics.py writes the C of one instruction inside a region function of codegen.py.
"""
from __future__ import annotations

from dataclasses import dataclass
from typing import Protocol, Union

from externs import Extern

R64 = ("rax", "rcx", "rdx", "rbx", "rsp", "rbp", "rsi", "rdi",
       "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15")
R32 = ("eax", "ecx", "edx", "ebx", "esp", "ebp", "esi", "edi",
       "r8d", "r9d", "r10d", "r11d", "r12d", "r13d", "r14d", "r15d")
R16 = ("ax", "cx", "dx", "bx", "sp", "bp", "si", "di",
       "r8w", "r9w", "r10w", "r11w", "r12w", "r13w", "r14w", "r15w")
R8 = ("al", "cl", "dl", "bl", "spl", "bpl", "sil", "dil",
      "r8b", "r9b", "r10b", "r11b", "r12b", "r13b", "r14b", "r15b")
R8H = ("ah", "ch", "dh", "bh")      # bits 8..15 of rax rcx rdx rbx
FLAGS = ("cf", "pf", "zf", "sf", "of")
CONDS = ("o", "no", "b", "ae", "e", "ne", "be", "a", "s", "ns", "p", "np", "l", "ge", "le", "g")


class X86rcError(Exception):
    """A failed x86rc step. .lines: one message per problem, starting with the hex address when there is one."""

    def __init__(self, lines: list[str]):
        super().__init__(f"{len(lines)} problem(s)")
        self.lines = lines


class Unsupported(Exception):
    """Raised by semantics.emit for an instruction form it does not translate. args[0] is the Insn."""


@dataclass(frozen=True)
class Reg:
    name: str           # objdump spelling (rax eax ax al ah r8d xmm3 ...); x87 registers: "st(0)".."st(7)"

    @property
    def kind(self) -> str:
        n = self.name
        if n in R64: return "r64"
        if n in R32: return "r32"
        if n in R16: return "r16"
        if n in R8: return "r8"
        if n in R8H: return "r8h"
        if n.startswith("xmm"): return "x"
        if n.startswith("st("): return "st"
        raise ValueError(f"unknown register {n}")

    @property
    def width(self) -> int:
        return {"r64": 64, "r32": 32, "r16": 16, "r8": 8, "r8h": 8, "x": 128, "st": 80}[self.kind]

    @property
    def num(self) -> int:
        """GPR: index in R64 (ah..bh -> 0..3); xmm: n; st(i): i."""
        k = self.kind
        if k == "x": return int(self.name[3:])
        if k == "st": return int(self.name[3])
        if k == "r8h": return R8H.index(self.name)
        return {"r64": R64, "r32": R32, "r16": R16, "r8": R8}[k].index(self.name)

    @property
    def full(self) -> str:
        """The 64-bit GPR that holds this register; xmm and st names are returned unchanged."""
        if self.kind in ("x", "st"): return self.name
        return R64[self.num]


@dataclass(frozen=True)
class Imm:
    value: int          # as objdump prints it: non-negative, already extended to the operand size


@dataclass(frozen=True)
class Mem:
    width: int          # bits from "BYTE/WORD/DWORD/QWORD/TBYTE/XMMWORD PTR"; 0 when objdump prints no size (lea)
    base: str | None    # 64- or 32-bit GPR name; None for absolute and RIP-relative operands
    index: str | None
    scale: int          # 1 2 4 8
    disp: int           # signed displacement; RIP-relative: the absolute target address (base None)
    seg: str | None     # "es" "ds" "cs" "ss" as printed; fs/gs never occur (disasm.py rejects them)


Operand = Union[Reg, Imm, Mem]


@dataclass(frozen=True)
class Insn:
    addr: int
    size: int
    mnem: str           # objdump mnemonic; string ops keep their prefix ("rep movs", "rep stos", "repz cmps",
                        # "repz scas"); a segment prefix printed as a mnemonic word ("cs nop") is dropped ("nop")
    ops: tuple[Operand, ...]
    target: int | None  # direct call/jmp/jcc target address; None otherwise
    text: str           # objdump's text of the instruction (for comments and messages)

    @property
    def next(self) -> int:
        return self.addr + self.size

    def form(self) -> str:
        """'add r32,i', 'movss x,m32', 'call rel', 'cdq' - the coverage key shared by codegen and the tests."""
        if self.target is not None:
            return f"{self.mnem} rel"
        if not self.ops:
            return self.mnem
        kinds = []
        for o in self.ops:
            if isinstance(o, Reg): kinds.append(o.kind)
            elif isinstance(o, Imm): kinds.append("i")
            else: kinds.append(f"m{o.width}" if o.width else "m")
        return f"{self.mnem} {','.join(kinds)}"


@dataclass
class Region:
    start: int
    name: str                 # symbol at start, else f"sub_{start:x}"
    module: str               # object file basename without .o ("abilities", "insn")
    insns: list[Insn]         # the region's reachable instructions, ascending address
    entries: list[int]        # sorted addresses entered from outside the region (call/dispatch/jump/fall-through)
    labels: set[int]          # entries + targets of direct branches from inside the region
    yields: bool              # may reach a yielding extern (analysis rules, S1)


@dataclass
class Program:
    regions: list[Region]                 # ascending start
    plt: dict[int, str]                   # PLT stub address -> extern name, for every PLT stub branched to
    sections: list[tuple[int, bytes]]     # every SHF_ALLOC non-NOBITS section: (address, contents)
    image_lo: int                         # lowest SHF_ALLOC address rounded down to 4 KiB
    bss_end: int                          # highest SHF_ALLOC end address (end of .bss)
    main: int                             # address of `main`
    externs: dict[str, Extern]            # web/externs.def


class Emitter(Protocol):
    """Implemented by codegen.py, used by semantics.py. Names returned are C locals of the region function;
    using them records the register/flag as used (write=True: also as written) for the region's syncs."""

    insn: Insn

    def line(self, c: str) -> None:
        """Append one C statement (include the ';')."""

    def fresh(self) -> str:
        """A new unique C identifier for a temporary (the caller declares it)."""

    def get(self, op: Operand, width: int) -> str:
        """uint64_t C expression: the low `width` bits of the operand, zero-extended. Reg: the register (r8h:
        bits 8..15). Imm: value & mask(width). Mem: a `width`-bit load at the operand's address."""

    def put(self, op: Operand, width: int, expr: str) -> None:
        """Write the low `width` bits of uint64_t `expr`. Reg r64: whole; r32: zero-extends to 64 bits; r16/r8/r8h:
        merge into the 64-bit register. Mem: a `width`-bit store at the operand's address."""

    def reg(self, name: str, write: bool = False) -> str:
        """uint64_t local of a 64-bit GPR by R64 name ("rax".."r15")."""

    def xmm(self, n: int, write: bool = False) -> tuple[str, str]:
        """(lo, hi) uint64_t locals of xmm n: bits 0..63 and 64..127."""

    def flag(self, f: str, write: bool = False) -> str:
        """uint8_t local (0/1) of one of FLAGS."""

    def addr(self, m: Mem) -> str:
        """uint64_t C expression: the effective address of m (RIP-relative resolved; a 32-bit base/index
        truncates the result to 32 bits)."""
