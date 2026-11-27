"""codegen.py - Program -> C (S2).

generate(prog, out_dir, allow_unsupported) turns the Program that analysis.py built into the C sources of the
recompiled game. It writes these files into out_dir, each only when its content changed so that unchanged objects are
not rebuilt (bridges.generate writes bridges_native.c and bridges_web.c first):

    m_<module>.c  the region functions of one object file of the game
    regions.h     uint64_t r_<hex>(uint64_t entry) per region, void b_<NAME>(void) per extern called through the PLT
    dispatch.c    rc_dispatch and rc_dispatch_ny: entry address -> region function
    image.c       rc_sections: the contents of the ELF's allocated sections
    rc_layout.h   RC_IMAGE_LO RC_BSS_END RC_STACK_LO RC_STACK_HI RC_GUEST_END RC_MAIN
    sources.txt   the .c files above, one per line, relative to out_dir (build.py adds the bridges and the runtime)
    yields.txt    "<hex start> <name>" per yielding region
    report.txt    counts and the largest regions
    forms.txt     the sorted instruction forms that were translated; written last, it is the stamp `make rc` checks

A region function r_<start>(entry) runs the region from `entry` until the guest leaves it:
  - `ret` stores the popped address in RC_CPU->ret and returns 0;
  - a jump or fall-through into another region returns the address to continue at (rc_run loops over these returns,
    so the C stack is as deep as the guest call stack and jump cycles between regions cannot grow it).
The registers and flags a region touches live in C locals, RC_CPU holds them across calls and region exits:
  SYNC_IN   loads every local the region uses from RC_CPU: at entry and after each call returns, because the callee
            may have changed any register
  SYNC_OUT  stores every local the region writes into RC_CPU: before each call, jump out of the region and return
A local that was loaded and not written holds the value RC_CPU holds, so storing it back is harmless and a path that
does not write a register leaves it as it was. x87 state is not a local: rc_ops.h works on RC_CPU->st directly.

A call to an extern through the PLT takes slim syncs instead (bridges.py: `b_<NAME>` is a host function). The bridge reads
rsp (the guest stack arguments, and the callback stack rc_after_poll builds), the argument registers its signature names
(integer-class kinds in rdi rsi rdx rcx r8 r9, float-class ones in the low lane of xmm0..7) and writes only its result,
rax or xmm0. A real call clobbers every other caller-saved register and the flags, so guest code cannot rely on them;
the callee-saved ones a bridge never changes, and rc_cb_drain (guest callbacks, run inside glfwPollEvents) restores all
of RC_CPU when it is done. So around that call:
  slim SYNC_OUT  stores rsp and the argument registers, those of them the region writes (a local that is not written
                 holds what RC_CPU holds); of an xmm register only the low lane, the one the bridge reads
  slim SYNC_IN   loads the result register when the region uses it: rax, both lanes of xmm0 for a float or double result
                 (the bridge clears the high lane), nothing for void; every other local keeps its value
The registers that are not synced are stale in RC_CPU until the next full SYNC_OUT, and nothing reads them meanwhile.
Under Asyncify the locals survive a yield (rc_after_poll and rc_after_swap yield), so a yielding bridge needs no more.
A jump to an extern leaves the region, so it takes the full SYNC_OUT (see _tail_extern).

Yielding (see Region.yields): a yielding region runs its callees with rc_run, a non-yielding one with rc_run_ny, which
dispatches only into non-yielding regions, so that Binaryen's call graph analysis instruments only the yielding paths.
"""
from __future__ import annotations

import os

import bridges
import semantics
from externs import FLOAT_KINDS
from ir import FLAGS, R32, R64, Imm, Insn, Mem, Operand, Program, Reg, Region, Unsupported, X86rcError

M64 = (1 << 64) - 1
GUEST_LIMIT = 3 << 30           # RC_GUEST_END must leave the wasm32 address space room for Emscripten's own memory
STACK_SIZE = 8 << 20
LINE_WIDTH = 100
INT_ARG_REGS = tuple(r[3:].lower() for r in bridges.INT_REGS)    # System V argument registers, as bridges.py reads them
N_INT_ARG_REGS = len(INT_ARG_REGS)      # arguments that travel in registers; the rest are stack-passed
N_FLOAT_ARG_REGS = bridges.N_FLOAT_REGS
SYNC_OUT = "@sync_out"          # placeholder lines, expanded once the register sets of the region are known
SYNC_IN = "@sync_in"
SLIM_OUT = "@slim_out:"         # + the locations a bridge reads, comma separated: stores those the region writes
SLIM_IN = "@slim_in:"           # + the locations a bridge writes, comma separated: loads those the region uses
LARGEST_REGIONS = 20

_GPR = {n: i for i, n in enumerate(R64)}
_LD = {8: "rc_ld8", 16: "rc_ld16", 32: "rc_ld32", 64: "rc_ld64"}
_ST = {8: "rc_st8", 16: "rc_st16", 32: "rc_st32", 64: "rc_st64"}
_UINT = {8: "uint8_t", 16: "uint16_t", 32: "uint32_t", 64: "uint64_t"}
# registers and flags in the order the syncs and the declarations list them; xmm n is tracked as "x<n>" (both halves)
_ORDER = {n: i for i, n in enumerate(R64)}
_ORDER.update({f"x{n}": 16 + n for n in range(16)})
_ORDER.update({f: 32 + i for i, f in enumerate(FLAGS)})
_BYTE_TEXT = [f"0x{i:02x}," for i in range(256)]


def hx(v: int) -> str:
    """A C uint64_t literal."""
    return f"0x{v:x}ull"


def mask(width: int) -> int:
    return (1 << width) - 1


def _round_up(v: int, align: int) -> int:
    return (v + align - 1) // align * align


def _comment(text: str) -> str:
    """objdump's text as the inside of a /* */ comment on one line."""
    return " ".join(text.split()).replace("*/", "* /").replace("/*", "/ *")


def _unparen(c: str) -> str:
    """`c` without the parentheses that enclose all of it: clang warns about `if ((a == b))` (-Wparentheses-equality)."""
    c = c.strip()
    while c.startswith("(") and c.endswith(")"):
        depth = 0
        for i, ch in enumerate(c):
            depth += (ch == "(") - (ch == ")")
            if depth == 0:
                break
        if i != len(c) - 1:
            break
        c = c[1:-1].strip()
    return c


def _wrap(items: list[str], sep: str, first: str = "", cont: str = "", last: str = "", width: int = LINE_WIDTH) -> list[str]:
    """`first`, the items joined by `sep`, then `last`, broken into lines of at most `width` columns (continuation
    lines start with `cont`)."""
    lines: list[str] = []
    cur = first
    for i, item in enumerate(items):
        piece = item + (last if i + 1 == len(items) else sep)
        if cur.strip() and len(cur) + len(piece.rstrip()) > width:
            lines.append(cur.rstrip())
            cur = cont
        cur += piece
    if cur.strip():
        lines.append(cur.rstrip())
    return lines


def _sync_statements(locs: list[str], store: bool, lanes: tuple[str, ...] = ("0", "1")) -> list[str]:
    """C statements that store (store=True) or load the register and flag locals `locs` to or from RC_CPU; of an xmm
    register only the lanes in `lanes` ("0" = bits 0..63, "1" = bits 64..127)."""
    stmts: list[str] = []
    for loc in locs:
        if loc in _GPR:
            cell = f"RC_CPU->r[RC_{loc.upper()}]"
            stmts.append(f"{cell} = {loc};" if store else f"{loc} = {cell};")
        elif loc[0] == "x":
            n = loc[1:]
            for lane in lanes:
                name = f"x{n}_{'lo' if lane == '0' else 'hi'}"
                cell = f"RC_CPU->x[{n}][{lane}]"
                stmts.append(f"{cell} = {name};" if store else f"{name} = {cell};")
        else:
            cell = f"RC_CPU->{loc}"
            stmts.append(f"{cell} = {loc};" if store else f"{loc} = {cell};")
    return stmts


def _declarations(used: list[str]) -> list[str]:
    gprs = [n for n in used if n in _GPR]
    xmms = [f"x{n[1:]}_{h}" for n in used if n[0] == "x" for h in ("lo", "hi")]
    flags = [n for n in used if n in FLAGS]
    out: list[str] = []
    for ctype, names in (("uint64_t", gprs), ("uint64_t", xmms), ("uint8_t", flags)):
        if names:
            out += _wrap(names, ", ", f"    {ctype} ", "        ", ";")
    return out


def _stack_args(params: tuple[str, ...]) -> bool:
    """Does an extern with these parameter kinds take stack-passed arguments? (System V classification, as bridges.py)"""
    floats = sum(1 for p in params if p in FLOAT_KINDS)
    return floats > N_FLOAT_ARG_REGS or len(params) - floats > N_INT_ARG_REGS


def _bridge_reads(params: tuple[str, ...]) -> list[str]:
    """The register locations that the bridge of an extern with these parameter kinds reads from RC_CPU (bridges.py's
    classification). Integer-class kinds (all but float and double; the cb: kinds too, they carry a guest function) take
    rdi rsi rdx rcx r8 r9 in turn, float-class kinds the low lane of xmm0..7; the rest is read from the guest stack,
    which is memory."""
    regs: list[str] = []
    ints = floats = 0
    for kind in params:
        if kind in FLOAT_KINDS:
            if floats < N_FLOAT_ARG_REGS:
                regs.append(f"x{floats}")
                floats += 1
        elif ints < N_INT_ARG_REGS:
            regs.append(INT_ARG_REGS[ints])
            ints += 1
    return regs


def _bridge_writes(ret: str) -> list[str]:
    """The register location that the bridge of an extern returning `ret` writes in RC_CPU: rax, or xmm0 for a float or a
    double (the bridge clears its high lane); none for void: the registers stay as they were."""
    if ret == "void":
        return []
    return ["x0"] if ret in FLOAT_KINDS else ["rax"]


def _slim_statements(line: str, prefix: str, have: list[str], store: bool) -> list[str]:
    """The statements of the slim sync placeholder `line` (after `prefix`): the locations it names that are in `have`,
    the region's written locations for a store and its used ones for a load. A bridge reads the low lane of an xmm
    argument and writes both lanes of its xmm0 result."""
    named = line[len(prefix):].split(",")
    keep = [loc for loc in have if loc in named]
    return _wrap(_sync_statements(keep, store, ("0",) if store else ("0", "1")), " ")


class _Skip(Exception):
    """An instruction with a recorded problem: its C is dropped, translation goes on to find the other problems."""


class RegionEmitter:
    """The ir.Emitter of one region function. It buffers the C of the instruction being translated and records which
    registers and flags the region reads or writes: they are the locals the function declares, loads and stores.
    begin() opens an instruction, commit() keeps what it recorded; an instruction that fails is dropped whole.

    Beyond ir.Emitter's contract, get() also reads an xmm register's low 32 or 64 bits, and put() writes them keeping
    the rest of the register (the same merge as the 8 and 16-bit GPR writes); x87 registers are not operands here."""

    def __init__(self, region: Region):
        self.region = region
        self.insn: Insn = region.insns[0]
        self.lines: list[str] = []
        self.used: set[str] = set()
        self.written: set[str] = set()
        self._used: set[str] = set()
        self._written: set[str] = set()
        self._temps = 0

    def begin(self, insn: Insn) -> None:
        self.insn = insn
        self.lines = []
        self._used = set()
        self._written = set()

    def commit(self) -> None:
        self.used |= self._used
        self.written |= self._written

    def locations(self, written: bool) -> list[str]:
        return sorted(self.written if written else self.used, key=_ORDER.__getitem__)

    # --- ir.Emitter ---

    def line(self, c: str) -> None:
        self.lines.append(c)

    def fresh(self) -> str:
        n = self._temps
        self._temps += 1
        return f"t{n}"

    def reg(self, name: str, write: bool = False) -> str:
        if name not in _GPR:
            raise ValueError(f"reg: {name!r} is not a 64-bit register name ({self.insn.text!r})")
        self._used.add(name)
        if write:
            self._written.add(name)
        return name

    def xmm(self, n: int, write: bool = False) -> tuple[str, str]:
        if not 0 <= n < 16:
            raise ValueError(f"xmm: no register xmm{n} ({self.insn.text!r})")
        self._used.add(f"x{n}")
        if write:
            self._written.add(f"x{n}")
        return f"x{n}_lo", f"x{n}_hi"

    def flag(self, f: str, write: bool = False) -> str:
        if f not in FLAGS:
            raise ValueError(f"flag: {f!r} is not one of {FLAGS} ({self.insn.text!r})")
        self._used.add(f)
        if write:
            self._written.add(f)
        return f

    def addr(self, m: Mem) -> str:
        regs = [n for n in (m.base, m.index) if n is not None]
        if m.seg in ("fs", "gs"):
            raise ValueError(f"addr: {m.seg} segment override in {self.insn.text!r}")
        if not regs:
            return hx(m.disp & M64)
        if all(n in _GPR for n in regs):
            terms = []
            if m.base is not None:
                terms.append(self.reg(m.base))
            if m.index is not None:
                idx = self.reg(m.index)
                terms.append(idx if m.scale == 1 else f"{idx} * {m.scale}ull")
            expr = " + ".join(terms)
            if m.disp > 0:
                expr += f" + {hx(m.disp)}"
            elif m.disp < 0:
                expr += f" - {hx(-m.disp)}"
            return expr if expr in _GPR else f"({expr})"
        if all(n in R32 for n in regs):
            # a 32-bit address: the sum wraps at 32 bits and the result is zero-extended
            terms = []
            if m.base is not None:
                terms.append(f"(uint32_t){self.reg(R64[R32.index(m.base)])}")
            if m.index is not None:
                idx = f"(uint32_t){self.reg(R64[R32.index(m.index)])}"
                terms.append(idx if m.scale == 1 else f"{idx} * {m.scale}u")
            if m.disp & 0xFFFFFFFF:
                terms.append(f"0x{m.disp & 0xFFFFFFFF:x}u")
            return f"(uint64_t)(uint32_t)({' + '.join(terms)})"
        raise ValueError(f"addr: base {m.base} and index {m.index} differ in size ({self.insn.text!r})")

    def get(self, op: Operand, width: int) -> str:
        if not 1 <= width <= 64:
            raise ValueError(f"get: width {width} is not 1..64 ({self.insn.text!r})")
        if isinstance(op, Imm):
            return hx(op.value & mask(width))
        if isinstance(op, Mem):
            if width not in _LD:
                raise ValueError(f"get: no {width}-bit memory access ({self.insn.text!r})")
            load = f"{_LD[width]}({self.addr(op)})"
            return load if width == 64 else f"(uint64_t){load}"
        return self._reg_get(op, width)

    def put(self, op: Operand, width: int, expr: str) -> None:
        if not 1 <= width <= 64:
            raise ValueError(f"put: width {width} is not 1..64 ({self.insn.text!r})")
        if isinstance(op, Mem):
            if width not in _ST:
                raise ValueError(f"put: no {width}-bit memory access ({self.insn.text!r})")
            value = f"({expr})" if width == 64 else f"({_UINT[width]})({expr})"
            self.line(f"{_ST[width]}({self.addr(op)}, {value});")
        elif isinstance(op, Reg):
            self._reg_put(op, width, expr)
        else:
            raise ValueError(f"put: {op!r} is not a destination ({self.insn.text!r})")

    # --- registers ---

    def _reg_get(self, r: Reg, width: int) -> str:
        k = r.kind
        if k == "st":
            raise ValueError(f"get: x87 register {r.name} is not an operand (use RC_CPU->st) ({self.insn.text!r})")
        if k == "x":
            if width > 64:
                raise ValueError(f"get: {width} bits of {r.name} do not fit a uint64_t ({self.insn.text!r})")
            lo, _hi = self.xmm(r.num)
            return lo if width == 64 else f"({lo} & {hx(mask(width))})"
        full = self.reg(r.full)
        if k == "r8h":
            return f"(({full} >> 8) & 0xffull)"
        w = min(width, r.width)
        return full if w == 64 else f"({full} & {hx(mask(w))})"

    def _reg_put(self, r: Reg, width: int, expr: str) -> None:
        k = r.kind
        if k == "st":
            raise ValueError(f"put: x87 register {r.name} is not an operand (use RC_CPU->st) ({self.insn.text!r})")
        if k == "x":
            if width > 64:
                raise ValueError(f"put: {width} bits of {r.name} do not fit a uint64_t ({self.insn.text!r})")
            lo, _hi = self.xmm(r.num, True)
            if width == 64:
                self.line(f"{lo} = {expr};")
            else:
                self.line(f"{lo} = ({lo} & {hx(M64 & ~mask(width))}) | (({expr}) & {hx(mask(width))});")
            return
        full = self.reg(r.full, True)
        w = min(width, r.width)
        if k == "r64":
            self.line(f"{full} = {expr};" if w == 64 else f"{full} = ({expr}) & {hx(mask(w))};")
        elif k == "r32":      # a 32-bit write zero-extends into the whole register
            self.line(f"{full} = (uint32_t)({expr});" if w == 32 else f"{full} = ({expr}) & {hx(mask(w))};")
        elif k == "r16":
            self.line(f"{full} = ({full} & {hx(M64 & ~0xFFFF)}) | (({expr}) & {hx(mask(w))});")
        elif k == "r8":
            self.line(f"{full} = ({full} & {hx(M64 & ~0xFF)}) | (({expr}) & {hx(mask(w))});")
        else:                 # r8h: bits 8..15
            self.line(f"{full} = ({full} & {hx(M64 & ~0xFF00)}) | ((({expr}) & {hx(mask(w))}) << 8);")


class _Generator:
    """The program-wide state of one generate() call."""

    def __init__(self, prog: Program, allow_unsupported: bool):
        self.prog = prog
        self.allow = allow_unsupported
        self.problems: list[tuple[int, str]] = []      # (address or -1, message)
        self.forms: set[str] = set()                    # forms of the translated instructions
        self.unsupported: dict[str, tuple[int, str]] = {}   # form -> (first address, text)
        self.n_unsupported = 0                          # instructions emitted as rc_fault (allow_unsupported)
        self.owner: dict[int, Region] = {}              # entry address -> its region
        self.any_yield = any(r.yields for r in prog.regions)
        self._index_regions()

    # --- problems ---

    def problem(self, addr: int, msg: str) -> None:
        self.problems.append((addr, msg))

    def skip(self, insn: Insn, msg: str) -> None:
        self.problem(insn.addr, msg)
        raise _Skip

    def raise_problems(self) -> None:
        if self.problems:
            ordered = sorted(self.problems, key=lambda p: (p[0], p[1]))
            raise X86rcError([f"0x{a:x}: {m}" if a >= 0 else m for a, m in ordered])

    # --- program-wide indexes and checks ---

    def _index_regions(self) -> None:
        starts: set[int] = set()
        for r in self.prog.regions:
            if r.start in starts:
                self.problem(r.start, f"region {r.name} is defined twice")
            starts.add(r.start)
            if not r.insns:
                self.problem(r.start, f"region {r.name} has no instructions")
            for a, b in zip(r.insns, r.insns[1:]):
                if b.addr < a.next:
                    self.problem(b.addr, f"region {r.name}: instructions overlap or are out of order here")
                    break
            if not r.entries:
                self.problem(r.start, f"region {r.name} has no entry")
            for e in r.entries:
                prev = self.owner.get(e)
                if prev is not None and prev is not r:
                    self.problem(e, f"entry of both {prev.name} and {r.name}")
                self.owner[e] = r
        if self.prog.main not in self.owner:
            self.problem(self.prog.main, "main is not an entry of any region")
        for addr, name in self.prog.plt.items():
            if name not in self.prog.externs:
                self.problem(addr, f"extern {name} is not declared in web/externs.def")

    def layout(self) -> dict[str, int]:
        stack_lo = _round_up(self.prog.bss_end, 64 << 10)
        stack_hi = stack_lo + STACK_SIZE
        guest_end = _round_up(stack_hi, 16 << 20)
        if guest_end > GUEST_LIMIT:
            self.problem(-1, f"guest layout: RC_GUEST_END 0x{guest_end:x} exceeds 3 GiB "
                             f"(the image ends at 0x{self.prog.bss_end:x})")
        return {"RC_IMAGE_LO": self.prog.image_lo, "RC_BSS_END": self.prog.bss_end, "RC_STACK_LO": stack_lo,
                "RC_STACK_HI": stack_hi, "RC_GUEST_END": guest_end, "RC_MAIN": self.prog.main}

    # --- one region ---

    def region_text(self, r: Region) -> str:
        em = RegionEmitter(r)
        ra = {i.addr for i in r.insns}
        for lab in sorted(r.labels):
            if lab not in ra:
                self.problem(lab, f"label of region {r.name} is not one of its instructions")
        body: list[str] = []
        for insn in r.insns:
            label = f"L_{insn.addr:x}:;  " if insn.addr in r.labels else "    "
            body.append(f"{label}/* {insn.addr:x}: {_comment(insn.text)} */")
            em.begin(insn)
            fault = False
            try:
                wrap = self._translate(r, em, ra, insn)
                part, em.lines = em.lines, []
                if insn.mnem not in ("jmp", "ret"):
                    self._fall_through(r, em, ra, insn)
                tail = em.lines
                em.commit()
            except Unsupported:
                if not self._unsupported(insn):
                    continue
                part, tail, wrap, fault = [f'rc_fault({hx(insn.addr)}, "unsupported instruction");'], [], False, True
            except _Skip:
                continue
            if not fault:
                self.forms.add(insn.form())
            if wrap and len(part) > 1:
                body.append("    {")
                body.extend(f"        {ln}" for ln in part)
                body.append("    }")
            else:
                body.extend(f"    {ln}" for ln in part)
            body.extend(f"    {ln}" for ln in tail)
        return self._function(r, em, body)

    def _unsupported(self, insn: Insn) -> bool:
        """Record an unsupported instruction; True when it becomes an rc_fault (allow_unsupported)."""
        if self.allow:
            self.n_unsupported += 1
            self.unsupported.setdefault(insn.form(), (insn.addr, " ".join(insn.text.split())))
            return True
        form = insn.form()
        if form not in self.unsupported:
            self.unsupported[form] = (insn.addr, " ".join(insn.text.split()))
            self.problem(insn.addr, f"unsupported {form}: {' '.join(insn.text.split())}")
        return False

    def _function(self, r: Region, em: RegionEmitter, body: list[str]) -> str:
        used, written = em.locations(False), em.locations(True)
        sync_in = _wrap(_sync_statements(used, False), " ")
        sync_out = _wrap(_sync_statements(written, True), " ")
        out = [f"/* {_comment(r.name)} ({_comment(r.module)}) */",
               f"uint64_t r_{r.start:x}(uint64_t entry)", "{"]
        out += _declarations(used)
        out.append("    RC_TRACE_ENTRY(entry);")
        out.extend(f"    {x}" for x in sync_in)
        if not (len(r.entries) == 1 and r.insns and r.entries[0] == r.insns[0].addr):
            out.append("    switch (entry) {")
            for e in sorted(r.entries):
                if e not in r.labels:
                    self.problem(e, f"entry of region {r.name} has no label")
                out.append(f"    case {hx(e)}: goto L_{e:x};")
            out += ["    default: rc_bad_target(entry);", "    }"]
        for ln in body:
            s = ln.lstrip()
            indent = ln[:len(ln) - len(s)]
            if s == SYNC_IN:
                out.extend(f"{indent}{x}" for x in sync_in)
            elif s == SYNC_OUT:
                out.extend(f"{indent}{x}" for x in sync_out)
            elif s.startswith(SLIM_OUT):
                out.extend(f"{indent}{x}" for x in _slim_statements(s, SLIM_OUT, written, True))
            elif s.startswith(SLIM_IN):
                out.extend(f"{indent}{x}" for x in _slim_statements(s, SLIM_IN, used, False))
            else:
                out.append(ln)
        out.append("}")
        return "\n".join(out)

    # --- instructions ---

    def _translate(self, r: Region, em: RegionEmitter, ra: set[int], insn: Insn) -> bool:
        """Emit the C of one instruction into em.lines. True when the lines may be put in a block of their own: the
        non-control instructions, whose temporaries are declared in it."""
        m = insn.mnem
        if m == "call":
            self._call(r, em, insn)
        elif m == "jmp":
            self._jmp(r, em, ra, insn)
        elif m == "ret":
            self._ret(em, insn)
        elif m.startswith("j"):
            self._jcc(r, em, ra, insn)
        else:
            semantics.emit(insn, em)
            return True
        return False

    def _run(self, r: Region) -> str:
        return "rc_run" if r.yields else "rc_run_ny"

    def _check_yield(self, r: Region, insn: Insn, callee_yields: bool, what: str) -> None:
        if callee_yields and not r.yields:
            self.skip(insn, f"non-yielding region {r.name} reaches {what}, which yields")

    def _check_indirect(self, r: Region, insn: Insn) -> None:
        if self.any_yield and not r.yields:
            self.skip(insn, f"non-yielding region {r.name} has an indirect branch while regions yield")

    def _entry_owner(self, r: Region, insn: Insn, target: int, what: str) -> Region:
        s = self.owner.get(target)
        if s is None:
            self.skip(insn, f"{what} 0x{target:x} is not an entry of any region")
        self._check_yield(r, insn, s.yields, f"region {s.name}")
        return s

    def _extern(self, r: Region, insn: Insn, name: str):
        e = self.prog.externs.get(name)
        if e is None:
            self.skip(insn, f"extern {name} is not declared in web/externs.def")
        self._check_yield(r, insn, e.yields, f"extern {name}")
        return e

    def _indirect_operand(self, insn: Insn) -> Operand:
        if len(insn.ops) == 1:
            op = insn.ops[0]
            if (isinstance(op, Reg) and op.kind == "r64") or (isinstance(op, Mem) and op.width in (0, 64)):
                return op
        raise Unsupported(insn)

    def _ret_check(self, insn: Insn) -> str:
        n = insn.next
        return f"if (RC_CPU->ret != {hx(n)}) rc_bad_ret({hx(insn.addr)}, {hx(n)}, RC_CPU->ret);"

    def _call(self, r: Region, em: RegionEmitter, insn: Insn) -> None:
        n = insn.next
        if insn.target is None:
            op = self._indirect_operand(insn)
            self._check_indirect(r, insn)
            target = em.fresh()
            rsp = em.reg("rsp", True)
            em.line("{")
            em.line(f"    uint64_t {target} = {em.get(op, 64)};")      # read before the return address is pushed
            em.line(f"    {rsp} -= 8;")
            em.line(f"    rc_st64({rsp}, {hx(n)});")
            em.line(f"    {SYNC_OUT}")
            em.line(f"    {self._run(r)}({target});")
            em.line(f"    {self._ret_check(insn)}")
            em.line(f"    {SYNC_IN}")
            em.line("}")
            return
        t = insn.target
        if t in self.prog.plt:
            name = self.prog.plt[t]
            e = self._extern(r, insn, name)
            em.line(SLIM_OUT + ",".join(["rsp", *_bridge_reads(e.params)]))
            em.line(f"b_{name}();")
            em.line(SLIM_IN + ",".join(_bridge_writes(e.ret)))
            return
        s = self._entry_owner(r, insn, t, "call target")
        rsp = em.reg("rsp", True)
        em.line(f"{rsp} -= 8;")
        em.line(f"rc_st64({rsp}, {hx(n)});")
        em.line(SYNC_OUT)
        em.line(f"{self._run(r)}(r_{s.start:x}({hx(t)}));")
        em.line(self._ret_check(insn))
        em.line(SYNC_IN)

    def _tail_extern(self, r: Region, em: RegionEmitter, insn: Insn, name: str, indent: str) -> None:
        """A jump to a PLT stub: the extern runs, then returns to the caller of this region's function. The region ends
        here, so it takes the full SYNC_OUT: everything it wrote must reach RC_CPU, and it comes before the bridge so
        that the bridge's result in rax or xmm0 is not overwritten by a stale local."""
        e = self._extern(r, insn, name)
        if _stack_args(e.params):
            self.skip(insn, f"tail jump to extern {name}, which takes stack-passed arguments")
        em.line(f"{indent}{SYNC_OUT}")
        em.line(f"{indent}b_{name}();")
        em.line(f"{indent}RC_CPU->ret = rc_ld64(RC_CPU->r[RC_RSP]);")
        em.line(f"{indent}RC_CPU->r[RC_RSP] += 8;")
        em.line(f"{indent}return 0;")

    def _leave(self, r: Region, em: RegionEmitter, ra: set[int], insn: Insn, indent: str) -> None:
        """The control transfer of a direct jmp (or taken jcc) to insn.target, after the condition is decided."""
        t = insn.target
        if t in self.prog.plt:
            self._tail_extern(r, em, insn, self.prog.plt[t], indent)
        elif t in ra:
            if t not in r.labels:
                self.skip(insn, f"branch target 0x{t:x} has no label in region {r.name}")
            em.line(f"{indent}goto L_{t:x};")
        else:
            self._entry_owner(r, insn, t, "jump target")
            em.line(f"{indent}{SYNC_OUT}")
            em.line(f"{indent}return {hx(t)};")

    def _jmp(self, r: Region, em: RegionEmitter, ra: set[int], insn: Insn) -> None:
        if insn.target is not None:
            self._leave(r, em, ra, insn, "")
            return
        op = self._indirect_operand(insn)
        self._check_indirect(r, insn)
        target = em.fresh()
        em.line("{")
        em.line(f"    uint64_t {target} = {em.get(op, 64)};")
        em.line(f"    {SYNC_OUT}")
        em.line(f"    return {target};")
        em.line("}")

    def _jcc(self, r: Region, em: RegionEmitter, ra: set[int], insn: Insn) -> None:
        if insn.target is None or insn.ops:
            raise Unsupported(insn)
        cond = _unparen(semantics.cond(insn.mnem[1:], em))
        t = insn.target
        if t in ra:
            if t not in r.labels:
                self.skip(insn, f"branch target 0x{t:x} has no label in region {r.name}")
            em.line(f"if ({cond}) goto L_{t:x};")
            return
        em.line(f"if ({cond}) {{")
        self._leave(r, em, ra, insn, "    ")
        em.line("}")

    def _ret(self, em: RegionEmitter, insn: Insn) -> None:
        if insn.ops or insn.target is not None:
            raise Unsupported(insn)
        rsp = em.reg("rsp", True)
        target = em.fresh()
        em.line("{")
        em.line(f"    uint64_t {target} = rc_ld64({rsp});")
        em.line(f"    {rsp} += 8;")
        em.line(f"    {SYNC_OUT}")
        em.line(f"    RC_CPU->ret = {target};")
        em.line("    return 0;")
        em.line("}")

    def _fall_through(self, r: Region, em: RegionEmitter, ra: set[int], insn: Insn) -> None:
        """An instruction that continues into another region hands the next address to the dispatcher."""
        n = insn.next
        if n in ra:
            return
        self._entry_owner(r, insn, n, "fall-through into")
        em.line(SYNC_OUT)
        em.line(f"return {hx(n)};")

    # --- whole files ---

    def build(self) -> dict[str, str | bytes]:
        prog = self.prog
        texts: dict[int, str] = {}
        for r in prog.regions:
            texts[r.start] = self.region_text(r)
        layout = self.layout()
        self.raise_problems()
        files: dict[str, str | bytes] = {}
        modules: dict[str, list[Region]] = {}
        for r in prog.regions:
            modules.setdefault(r.module, []).append(r)
        names: dict[str, str] = {}
        for module in sorted(modules):
            fname = "m_" + "".join(c if c.isalnum() or c == "_" else "_" for c in module) + ".c"
            if fname in names:
                raise X86rcError([f"modules {names[fname]} and {module} both map to {fname}"])
            names[fname] = module
            head = [f"/* {fname} - generated by tools/x86rc/codegen.py from the regions of the object `{_comment(module)}`. "
                    "Do not edit. */", '#include "rc.h"', '#include "regions.h"', ""]
            files[fname] = "\n".join(head) + "\n" + "\n\n".join(texts[r.start] for r in modules[module]) + "\n"
        files["regions.h"] = self._regions_h()
        files["dispatch.c"] = self._dispatch_c()
        files["image.c"] = self._image_c()
        files["rc_layout.h"] = self._layout_h(layout)
        files["sources.txt"] = "".join(f"{n}\n" for n in [*names, "dispatch.c", "image.c"])
        files["yields.txt"] = "".join(f"{r.start:x} {r.name}\n" for r in prog.regions if r.yields)
        files["report.txt"] = self._report(layout)
        files["forms.txt"] = "".join(f"{f}\n" for f in sorted(self.forms))
        return files

    def _regions_h(self) -> str:
        out = ["/* regions.h - generated by tools/x86rc/codegen.py: the region functions and the extern bridges. "
               "Do not edit. */", "#ifndef RC_REGIONS_H", "#define RC_REGIONS_H", '#include "rc.h"', ""]
        out += [f"uint64_t r_{r.start:x}(uint64_t entry);" for r in self.prog.regions]
        out.append("")
        out += [f"void b_{n}(void);" for n in sorted(set(self.prog.plt.values()))]
        out += ["", "#endif", ""]
        return "\n".join(out)

    def _dispatch_c(self) -> str:
        def table(name: str, bad: str, only_non_yielding: bool) -> list[str]:
            out = [f"uint64_t {name}(uint64_t addr)", "{", "    switch (addr) {"]
            for e in sorted(self.owner):
                r = self.owner[e]
                if r.yields and only_non_yielding:
                    continue
                out.append(f"    case {hx(e)}: return r_{r.start:x}({hx(e)});")
            out += [f"    default: {bad}(addr);", "    }", "}"]
            return out

        out = ["/* dispatch.c - generated by tools/x86rc/codegen.py: entry address -> region function. Do not edit. */",
               '#include "rc.h"', '#include "regions.h"', ""]
        out += table("rc_dispatch", "rc_bad_target", False)
        out.append("")
        out += table("rc_dispatch_ny", "rc_bad_target_ny", True)
        return "\n".join(out) + "\n"

    def _image_c(self) -> str:
        sections = [(a, d) for a, d in sorted(self.prog.sections, key=lambda s: s[0]) if d]
        out = ["/* image.c - generated by tools/x86rc/codegen.py: the allocated sections of the ELF, which the runtime "
               "copies to their addresses. Do not edit. */", '#include "rc.h"', ""]
        for i, (addr, data) in enumerate(sections):
            text = "".join(map(_BYTE_TEXT.__getitem__, data))
            step = 32 * 5
            out.append(f"/* 0x{addr:x} .. 0x{addr + len(data):x} */")
            out.append(f"static const unsigned char s_{i}[] = {{")
            out.extend("    " + text[k:k + step] for k in range(0, len(text), step))
            out.append("};")
            out.append("")
        out.append("const rc_section rc_sections[] = {")
        out.extend(f"    {{ {hx(a)}, {len(d)}ull, s_{i} }}," for i, (a, d) in enumerate(sections))
        if not sections:
            out.append("    { 0, 0, 0 },")       # an empty initializer is not ISO C; rc_nsections says there is nothing
        out.append("};")
        out.append(f"const unsigned rc_nsections = {len(sections)};")
        return "\n".join(out) + "\n"

    def _layout_h(self, layout: dict[str, int]) -> str:
        out = ["/* rc_layout.h - generated by tools/x86rc/codegen.py: the guest memory layout. Do not edit. */",
               "#ifndef RC_LAYOUT_H", "#define RC_LAYOUT_H"]
        out += [f"#define {k} {hx(v)}" for k, v in layout.items()]
        out += ["#endif", ""]
        return "\n".join(out)

    def _report(self, layout: dict[str, int]) -> str:
        prog = self.prog
        n_insns = sum(len(r.insns) for r in prog.regions)
        yielding = [r for r in prog.regions if r.yields]
        out = ["x86rc codegen report",
               f"regions: {len(prog.regions)}",
               f"entries: {len(self.owner)}",
               f"instructions: {n_insns}",
               f"translated forms: {len(self.forms)}",
               f"yielding regions: {len(yielding)}",
               f"modules: {len({r.module for r in prog.regions})}",
               f"extern bridges called: {len(set(prog.plt.values()))}",
               f"unsupported instructions emitted as rc_fault: {self.n_unsupported}",
               f"image 0x{layout['RC_IMAGE_LO']:x}..0x{layout['RC_BSS_END']:x}, guest stack 0x{layout['RC_STACK_LO']:x}.."
               f"0x{layout['RC_STACK_HI']:x}, guest memory ends at 0x{layout['RC_GUEST_END']:x}"]
        if self.unsupported:
            out.append("unsupported forms (first address):")
            out += [f"  {f}: 0x{a:x} {t}" for f, (a, t) in sorted(self.unsupported.items(), key=lambda kv: kv[1][0])]
        out.append("largest regions (instructions, entries):")
        largest = sorted(prog.regions, key=lambda r: (-len(r.insns), r.start))[:LARGEST_REGIONS]
        out += [f"  {len(r.insns):6d} {len(r.entries):4d}  r_{r.start:x} {r.name} ({r.module})" for r in largest]
        return "\n".join(out) + "\n"


def _write_if_changed(path: str, text: str | bytes) -> bool:
    data = text.encode("utf-8") if isinstance(text, str) else text
    try:
        if os.path.getsize(path) == len(data):
            with open(path, "rb") as f:
                if f.read() == data:
                    return False
    except FileNotFoundError:
        pass
    tmp = f"{path}.tmp{os.getpid()}"
    with open(tmp, "wb") as f:
        f.write(data)
    os.replace(tmp, path)
    return True


def generate(prog: Program, out_dir: str, allow_unsupported: bool = False) -> None:
    """Write the generated C of `prog` into out_dir (see the module docstring). Raises X86rcError, before anything but
    the bridges is written, when an instruction has no translation (unless allow_unsupported) or the program breaks
    an invariant codegen relies on."""
    os.makedirs(out_dir, exist_ok=True)
    bridges.generate(prog.externs, out_dir)
    files = _Generator(prog, allow_unsupported).build()
    stamp = files.pop("forms.txt")
    for name, text in files.items():
        _write_if_changed(os.path.join(out_dir, name), text)
    path = os.path.join(out_dir, "forms.txt")
    if not _write_if_changed(path, stamp):
        os.utime(path)          # unchanged forms still finish this run: the Makefile's stamp must be newer than its inputs
