"""analysis.py - ELF -> ir.Program: which instructions are code, how they group into regions, which regions yield.

Steps (plan S1):
  1. decode: every objdump instruction inside the game's text ranges (the relative-path objects of the linker map);
  2. roots: `main`, every absolute relocation target and every RIP-relative `lea` target inside game text;
  3. reachability: a worklist over fall-through and direct branches, recording the PLT stubs (externs) it meets;
  4. regions: starts are `main`, direct call targets and reachable GLOBAL text symbols; an instruction belongs to the
     region with the greatest start at or below it, and a region never spans two objects;
  5. the entries and labels of each region, then the yield fixpoint.
Every problem found is collected, and one X86rcError reports them all.
"""
from __future__ import annotations

import bisect
import re
from dataclasses import dataclass

import disasm
import elfinfo
from externs import Extern
from ir import Insn, Mem, Program, Region, X86rcError

_PLT_NAME = re.compile(r"<([^<>]+?)@plt>")
MAX_INSN_SIZE = 15
_GLOBALS = ("GLOBAL", "WEAK")
_NOT_CODE_SYMBOLS = ("SECTION", "FILE")


@dataclass
class Stats:
    """What `x86rc.py analyse` prints."""
    ranges: int = 0
    text_lo: int = 0
    text_hi: int = 0
    text_bytes: int = 0
    decoded: int = 0            # instructions objdump decoded inside the game text ranges
    roots: int = 0              # distinct root addresses: main + relocation targets + lea targets
    roots_main: int = 0
    roots_reloc: int = 0
    roots_lea: int = 0
    reachable: int = 0          # translated instructions
    regions: int = 0
    entries: int = 0
    inner_entries: int = 0      # entries that are not the start of their region
    object_starts: int = 0      # starts added where an object's first reachable code has none at or below it
    yielding: int = 0
    indirect: int = 0           # regions holding an indirect call or jump
    externs_used: tuple[str, ...] = ()
    externs_declared: int = 0
    main: int = 0
    main_region: str = ""


def _flow(insn: Insn) -> tuple[bool, str]:
    """(can execution continue at insn.next, kind) where kind is call, jmp, jcc, ret, halt or other."""
    last = insn.mnem.rsplit(" ", 1)[-1]
    if last == "call":
        return True, "call"
    if last == "jmp":
        return False, "jmp"
    if last == "ret":
        return False, "ret"
    if last in ("hlt", "ud2"):
        return False, "halt"
    if insn.target is not None:
        return True, "jcc"
    return True, "other"


class _Analyser:
    """Decoding and the reachability walk; collects problems instead of stopping at the first."""

    def __init__(self, info: elfinfo.ElfInfo):
        self.info = info
        self.text = info.text
        self.problems: dict[str, int] = {}                # message -> sort key (address, or -1)
        self.raw: dict[int, tuple[int, str]] = {}         # address -> (size, objdump text), game text only
        self.insns: dict[int, Insn | None] = {}           # decoded on demand; None = failed (already reported)
        self._build_raw()

    def problem(self, addr: int, msg: str) -> None:
        self.problems[f"0x{addr:x}: {msg}"] = addr

    def problem_plain(self, msg: str) -> None:
        self.problems[msg] = -1

    def raise_problems(self) -> None:
        if self.problems:
            raise X86rcError([m for m, _ in sorted(self.problems.items(), key=lambda kv: (kv[1], kv[0]))])

    # ---------------------------------------------------------------------------------------- decode
    def _build_raw(self) -> None:
        """Instruction sizes come from the distance to the next listed instruction (objdump prints no bytes)."""
        listing = self.info.listing
        prev = -1
        for i, (addr, body) in enumerate(listing):
            if addr <= prev:
                raise X86rcError([f"0x{addr:x}: objdump listing is not ascending (after 0x{prev:x})"])
            prev = addr
            if addr in self.text:
                nxt = listing[i + 1][0] if i + 1 < len(listing) else self.info.text_end
                self.raw[addr] = (nxt - addr, body)

    def _decode(self, addr: int) -> Insn:
        size, body = self.raw[addr]
        if not 1 <= size <= MAX_INSN_SIZE:
            raise disasm.DecodeError(f"{size} bytes before the next listed instruction (a gap in the listing)")
        return disasm.decode(addr, size, body)

    def insn(self, addr: int) -> Insn | None:
        """The Insn at a game-text instruction address; None (and one problem) when it cannot be decoded."""
        if addr not in self.insns:
            try:
                self.insns[addr] = self._decode(addr)
            except disasm.DecodeError as e:
                self.problem(addr, f"cannot decode: {self.raw[addr][1]}  [{e}]")
                self.insns[addr] = None
        return self.insns[addr]

    # ---------------------------------------------------------------------------------------- roots
    def find_main(self) -> int:
        mains = [s.value for s in self.info.symbols
                 if s.name == "main" and s.bind in _GLOBALS and s.shndx not in ("UND", "ABS")]
        if not mains:
            self.problem_plain("`main` not found in the symbol table")
            return -1
        if mains[0] not in self.text:
            self.problem(mains[0], "`main` is not in game text")
            return -1
        return mains[0]

    def lea_targets(self) -> set[int]:
        """Targets of every `lea r,[rip+X]` (or absolute lea) inside game text: code addresses that get stored."""
        out: set[int] = set()
        for addr, (_, body) in self.raw.items():
            if not body.startswith("lea "):
                continue
            try:
                insn = self._decode(addr)
            except disasm.DecodeError:
                continue                      # reported only if it turns out to be reachable
            mem = insn.ops[1] if len(insn.ops) == 2 else None
            if isinstance(mem, Mem) and mem.base is None and mem.index is None and mem.disp in self.text:
                out.add(mem.disp)
        return out

    # ---------------------------------------------------------------------------------------- reachability
    def walk(self, seeds: list[int]) -> tuple[dict[int, Insn], dict[int, str], dict[int, int]]:
        """(reachable address -> Insn, PLT stub address -> extern name, PLT stub address -> first branching insn)."""
        reach: dict[int, Insn] = {}
        plt: dict[int, str] = {}
        plt_site: dict[int, int] = {}
        stack: list[int] = []

        def push(target: int, src: Insn | None, what: str) -> None:
            if target in reach:
                return
            if target not in self.raw:
                where = f" (from 0x{src.addr:x}: {src.text})" if src else ""
                self.problem(target, f"{what} is not an instruction boundary{where}")
                return
            insn = self.insn(target)
            if insn is not None:
                reach[target] = insn
                stack.append(target)

        for s in seeds:
            push(s, None, "root")
        while stack:
            insn = reach[stack.pop()]
            t = insn.target
            if t is not None:
                if t in self.text:
                    push(t, insn, "branch target")
                elif self.info.in_plt(t):
                    m = _PLT_NAME.search(insn.text)
                    if m is None:
                        self.problem(insn.addr, f"branch to PLT stub 0x{t:x} without an <NAME@plt> annotation: "
                                                f"{insn.text}")
                    else:
                        plt[t] = m.group(1)
                        plt_site.setdefault(t, insn.addr)
                else:
                    self.problem(insn.addr, f"branch target 0x{t:x} is outside game text: {insn.text}")
            if _flow(insn)[0]:
                if insn.next in self.raw:
                    push(insn.next, insn, "fall-through")
                else:
                    self.problem(insn.addr, f"execution falls through the end of game text (next address "
                                            f"0x{insn.next:x}): {insn.text}")
        return reach, plt, plt_site


def _cut_regions(info: elfinfo.ElfInfo, reach: dict[int, Insn], main: int,
                 stats: Stats) -> tuple[list[Region], dict[int, int]]:
    """(regions ascending by start, reachable address -> index of its region)."""
    text = info.text
    order = sorted(reach)
    starts: set[int] = {main}
    starts.update(i.target for i in reach.values() if i.mnem == "call" and i.target is not None and i.target in text)
    starts.update(s.value for s in info.symbols
                  if s.bind in _GLOBALS and s.type not in _NOT_CODE_SYMBOLS and s.value in reach)
    n0 = len(starts)
    ordered = sorted(starts)
    for r in text.ranges:                         # a region never spans two objects (also covers "below every start")
        i = bisect.bisect_left(order, r.start)
        if i == len(order) or order[i] >= r.end:
            continue
        j = bisect.bisect_right(ordered, order[i]) - 1
        if j < 0 or ordered[j] < r.start:
            starts.add(order[i])
    stats.object_starts = len(starts) - n0
    ordered = sorted(starts)

    rank = {"GLOBAL": 0, "WEAK": 1, "LOCAL": 2}
    best: dict[int, tuple[int, int, str]] = {}    # start -> (bind rank, name length, name) of the symbol to use
    for s in info.symbols:
        if s.name and s.type not in _NOT_CODE_SYMBOLS and s.shndx not in ("UND", "ABS") and s.value in starts:
            cand = (rank.get(s.bind, 3), len(s.name), s.name)
            if s.value not in best or cand < best[s.value]:
                best[s.value] = cand

    regions: list[Region] = []
    region_of: dict[int, int] = {}
    nxt = 0
    for addr in order:
        if nxt < len(ordered) and ordered[nxt] <= addr:          # a start is itself reachable, so it is `addr`
            st = ordered[nxt]
            rng = text.find(st)
            regions.append(Region(st, best[st][2] if st in best else f"sub_{st:x}", rng.module if rng else "?",
                                  [], [], set(), False))
            nxt += 1
        regions[-1].insns.append(reach[addr])
        region_of[addr] = len(regions) - 1
    return regions, region_of


def _entries_and_labels(regions: list[Region], region_of: dict[int, int], roots: set[int], stats: Stats) -> None:
    entries: list[set[int]] = [{r.start} for r in regions]
    labels: list[set[int]] = [set() for _ in regions]
    for root in roots:
        entries[region_of[root]].add(root)
    for idx, r in enumerate(regions):
        for insn in r.insns:
            t = insn.target
            if t is None or insn.mnem == "call" or t not in region_of:     # calls enter at a start, PLT is no code
                continue
            if region_of[t] == idx:
                labels[idx].add(t)
            else:
                entries[region_of[t]].add(t)
        last = r.insns[-1]
        if _flow(last)[0] and last.next in region_of and region_of[last.next] != idx:
            entries[region_of[last.next]].add(last.next)
    for idx, r in enumerate(regions):
        r.entries = sorted(entries[idx])
        r.labels = labels[idx] | entries[idx]
        stats.entries += len(r.entries)
        stats.inner_entries += len(r.entries) - 1


def _yields(regions: list[Region], region_of: dict[int, int], plt: dict[int, str], externs: dict[str, Extern],
            stats: Stats) -> None:
    """Least fixpoint of: a region yields if it branches to a yielding extern, calls/jumps/falls into a yielding
    region, or holds an indirect call/jump while any region yields (an indirect branch may land anywhere)."""
    yields = [False] * len(regions)
    succ: list[set[int]] = [set() for _ in regions]
    indirect = [False] * len(regions)
    for idx, r in enumerate(regions):
        for insn in r.insns:
            t = insn.target
            if t is None:
                indirect[idx] |= _flow(insn)[1] in ("call", "jmp")
            elif t in plt:
                yields[idx] |= externs[plt[t]].yields
            elif region_of[t] != idx:
                succ[idx].add(region_of[t])
        last = r.insns[-1]
        if _flow(last)[0] and last.next in region_of and region_of[last.next] != idx:
            succ[idx].add(region_of[last.next])
    changed = True
    while changed:
        changed = False
        anyone = any(yields)
        for idx in range(len(regions)):
            if not yields[idx] and ((indirect[idx] and anyone) or any(yields[s] for s in succ[idx])):
                yields[idx] = True
                changed = True
    for idx, r in enumerate(regions):
        r.yields = yields[idx]
    stats.yielding = sum(yields)
    stats.indirect = sum(indirect)


def _image(info: elfinfo.ElfInfo) -> tuple[list[tuple[int, bytes]], int, int]:
    """(contents of every SHF_ALLOC section that has file bytes, image_lo, bss_end)."""
    alloc = [s for s in info.sections if s.alloc]
    if not alloc:
        raise X86rcError([f"{info.path}: no SHF_ALLOC section"])
    with open(info.path, "rb") as f:
        data = f.read()
    sections: list[tuple[int, bytes]] = []
    problems: list[str] = []
    for s in alloc:
        if s.type == "NOBITS" or s.size == 0:
            continue
        if s.off + s.size > len(data):
            problems.append(f"0x{s.addr:x}: section {s.name} extends past the end of {info.path}")
            continue
        sections.append((s.addr, data[s.off:s.off + s.size]))
    if problems:
        raise X86rcError(problems)
    image_lo = min(s.addr for s in alloc) & ~0xFFF
    bss_end = max(s.end for s in alloc if not ("T" in s.flags and s.type == "NOBITS"))
    return sections, image_lo, bss_end


def analyse_full(elf: str, map_path: str, externs: dict[str, Extern]) -> tuple[Program, Stats]:
    info = elfinfo.load(elf, map_path)
    text = info.text
    a = _Analyser(info)
    stats = Stats(ranges=len(text), text_lo=text.ranges[0].start, text_hi=text.ranges[-1].end,
                  text_bytes=sum(r.end - r.start for r in text.ranges), decoded=len(a.raw),
                  externs_declared=len(externs))

    # 2. roots: main, absolute relocation targets in game text, lea targets in game text
    main = a.find_main()
    reloc_roots = {r.target for r in info.relocs if r.target in text}
    lea_roots = a.lea_targets()
    roots = reloc_roots | lea_roots | ({main} if main >= 0 else set())
    stats.roots, stats.roots_main = len(roots), int(main >= 0)
    stats.roots_reloc, stats.roots_lea = len(reloc_roots), len(lea_roots)

    # 3. reachability, and the externs it meets
    reach, plt, plt_site = a.walk(sorted(roots))
    for stub, name in plt.items():
        if name not in externs:
            a.problem(plt_site[stub], f"extern {name} is not declared in web/externs.def")
    a.raise_problems()
    stats.reachable = len(reach)

    # 4. regions  5. entries and labels  7. yields
    regions, region_of = _cut_regions(info, reach, main, stats)
    stats.regions = len(regions)
    _entries_and_labels(regions, region_of, roots, stats)
    _yields(regions, region_of, plt, externs, stats)

    # 8. the rest of Program
    sections, image_lo, bss_end = _image(info)
    stats.main, stats.main_region = main, regions[region_of[main]].name
    stats.externs_used = tuple(sorted(set(plt.values())))
    prog = Program(regions=regions, plt=dict(sorted(plt.items())), sections=sections, image_lo=image_lo,
                   bss_end=bss_end, main=main, externs=externs)
    return prog, stats


def analyse(elf: str, map_path: str, externs: dict[str, Extern]) -> Program:
    return analyse_full(elf, map_path, externs)[0]
