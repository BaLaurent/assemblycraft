"""elfinfo.py - what x86rc needs to know about a linked ELF: sections, symbols, relocations, the linker map's game
text ranges and objdump's disassembly of .text.

Everything comes from GNU binutils (readelf, objdump) and the linker map (-Wl,-Map), parsed as text. Nothing here
interprets instructions; disasm.py does that and analysis.py decides what is reachable.
"""
from __future__ import annotations

import bisect
import os
import re
import subprocess
from dataclasses import dataclass

from ir import X86rcError

ABS_RELOCS = ("R_X86_64_64", "R_X86_64_32", "R_X86_64_32S")   # relocations that store an absolute address
RELOC_SECTIONS = (".rela.text", ".rela.rodata", ".rela.data")  # debug and eh_frame relocations are not roots
MAP_STALE_SLACK = 2.0     # seconds; ld writes the map and the ELF within the same instant, coarse filesystems tie


@dataclass(frozen=True)
class Section:
    name: str
    type: str       # readelf's spelling: PROGBITS, NOBITS, ...
    addr: int
    off: int
    size: int
    flags: str      # readelf's flag letters: W A X M S I L O G T C ...

    @property
    def alloc(self) -> bool:
        return "A" in self.flags

    @property
    def end(self) -> int:
        return self.addr + self.size


@dataclass(frozen=True)
class Symbol:
    name: str
    value: int
    size: int
    type: str       # NOTYPE FUNC OBJECT SECTION FILE ...
    bind: str       # LOCAL GLOBAL WEAK
    shndx: str      # section index, or UND ABS COM


@dataclass(frozen=True)
class Reloc:
    section: str    # the .rela.* section the entry came from
    offset: int     # address of the field the linker patched
    type: str
    target: int     # symbol value + addend: the absolute address the field holds


@dataclass(frozen=True)
class TextRange:
    start: int      # [start, end): one .text input section of an object file the game was linked from
    end: int
    module: str     # object file basename without .o


class TextRanges:
    """The game's text: the .text input sections of the relative-path objects (crt and libc objects are absolute)."""

    def __init__(self, ranges: list[TextRange]):
        self.ranges = sorted(ranges, key=lambda r: r.start)
        self._starts = [r.start for r in self.ranges]

    def find(self, addr: int) -> TextRange | None:
        i = bisect.bisect_right(self._starts, addr) - 1
        if i >= 0 and addr < self.ranges[i].end:
            return self.ranges[i]
        return None

    def __contains__(self, addr: int) -> bool:
        return self.find(addr) is not None

    def __len__(self) -> int:
        return len(self.ranges)


@dataclass
class ElfInfo:
    path: str
    sections: list[Section]
    symbols: list[Symbol]               # .symtab
    relocs: list[Reloc]                 # absolute relocations of .rela.text, .rela.rodata, .rela.data
    text: TextRanges                    # the game's text
    plt: list[tuple[int, int]]          # [start, end) of every .plt* section
    listing: list[tuple[int, str]]      # objdump's .text instructions: (address, instruction text), ascending
    text_end: int                       # end address of the ELF's .text section

    def in_plt(self, addr: int) -> bool:
        return any(lo <= addr < hi for lo, hi in self.plt)


def tool(argv: list[str]) -> str:
    """Run a binutils program; its stdout, or an X86rcError naming the failure. LC_ALL=C keeps the text untranslated."""
    try:
        p = subprocess.run(argv, capture_output=True, encoding="utf-8", errors="replace", check=False,
                           env={**os.environ, "LC_ALL": "C"})
    except FileNotFoundError:
        raise X86rcError([f"{argv[0]}: not found (GNU binutils is needed to analyse the ELF)"]) from None
    if p.returncode != 0:
        raise X86rcError([f"{' '.join(argv)}: exit {p.returncode}: {p.stderr.strip()}"])
    return p.stdout


# ---------------------------------------------------------------------------------------------------- sections
_SECTION = re.compile(r"^\s*\[\s*(\d+)\]\s+(\S+)\s+(\S+)\s+([0-9a-f]+)\s+([0-9a-f]+)\s+([0-9a-f]+)\s+[0-9a-f]+\s*"
                      r"([A-Za-z]*)\s+\d+\s+\d+\s+\d+\s*$")


def read_sections(elf: str) -> list[Section]:
    out: list[Section] = []
    for line in tool(["readelf", "-SW", elf]).splitlines():
        m = _SECTION.match(line)
        if m and int(m.group(1)) != 0:
            idx, name, typ, addr, off, size, flags = m.groups()
            out.append(Section(name, typ, int(addr, 16), int(off, 16), int(size, 16), flags))
    if not out:
        raise X86rcError([f"{elf}: readelf -SW listed no sections"])
    return out


# ---------------------------------------------------------------------------------------------------- symbols
_SYM_TABLE = re.compile(r"^Symbol table '([^']+)'")
_SYMBOL = re.compile(r"^\s*\d+:\s+([0-9a-f]+)\s+(\d+|0x[0-9a-f]+)\s+(\w+)\s+(\w+)\s+\w+\s+(\S+)(?:\s+(\S.*?))?\s*$")


def read_symbols(elf: str) -> list[Symbol]:
    out: list[Symbol] = []
    in_symtab = False
    for line in tool(["readelf", "-sW", elf]).splitlines():
        t = _SYM_TABLE.match(line)
        if t:
            in_symtab = t.group(1) == ".symtab"
            continue
        if not in_symtab:
            continue
        m = _SYMBOL.match(line)
        if m:
            value, size, typ, bind, shndx, name = m.groups()
            out.append(Symbol(name or "", int(value, 16), int(size, 0), typ, bind, shndx))
    if not out:
        raise X86rcError([f"{elf}: no .symtab (the ELF was stripped?)"])
    return out


# ---------------------------------------------------------------------------------------------------- relocations
_REL_SECTION = re.compile(r"^Relocation section '([^']+)'")
_RELOC = re.compile(r"^([0-9a-f]{16})\s+[0-9a-f]{16}\s+(R_X86_64_\w+)\s+([0-9a-f]{16})(?:\s+(\S.*?))?\s*$")
_ADDEND = re.compile(r"([+-])\s+([0-9a-f]+)$")


def read_relocs(elf: str) -> list[Reloc]:
    out: list[Reloc] = []
    section = ""
    for line in tool(["readelf", "-rW", elf]).splitlines():
        s = _REL_SECTION.match(line)
        if s:
            section = s.group(1)
            continue
        if section not in RELOC_SECTIONS:
            continue
        m = _RELOC.match(line)
        if not m or m.group(2) not in ABS_RELOCS:
            continue
        offset, typ, value, rest = m.groups()
        a = _ADDEND.search(rest or "")
        if not a:
            raise X86rcError([f"0x{offset.lstrip('0') or '0'}: {section}: cannot read the addend of: {line.strip()}"])
        addend = int(a.group(2), 16) * (-1 if a.group(1) == "-" else 1)
        out.append(Reloc(section, int(offset, 16), typ, (int(value, 16) + addend) & 0xFFFFFFFFFFFFFFFF))
    return out


# ---------------------------------------------------------------------------------------------------- linker map
_MAP_OUT = re.compile(r"^(\.text)\s+0x([0-9a-f]+)\s+0x([0-9a-f]+)\s*$")
_MAP_IN = re.compile(r"^ (\.\S+)\s+0x([0-9a-f]+)\s+0x([0-9a-f]+)\s+(\S.*?)\s*$")
_MAP_IN_NAME = re.compile(r"^ (\.\S+)\s*$")
_MAP_IN_CONT = re.compile(r"^\s+0x([0-9a-f]+)\s+0x([0-9a-f]+)\s+(\S.*?)\s*$")


def read_map(map_path: str, elf: str) -> tuple[TextRanges, int, int]:
    """(game text ranges, address of the map's .text output section, its size). Game = relative object path."""
    if not os.path.exists(map_path):
        raise X86rcError([f"map missing or stale: rm {elf} && make"])
    ranges: list[TextRange] = []
    out_addr = out_size = -1
    in_text = False
    pending: str | None = None            # an input section name that ld printed alone on its line
    with open(map_path, encoding="utf-8", errors="replace") as f:
        for line in f:
            line = line.rstrip("\n")
            if not in_text:
                m = _MAP_OUT.match(line)
                if m:
                    in_text = True
                    out_addr, out_size = int(m.group(2), 16), int(m.group(3), 16)
                continue
            if line and not line[0].isspace():
                break                      # the next output section ends .text
            m = _MAP_IN.match(line)
            if m:
                addr, size, path = int(m.group(2), 16), int(m.group(3), 16), m.group(4)
                pending = None
            elif pending is not None and (m := _MAP_IN_CONT.match(line)):
                addr, size, path = int(m.group(1), 16), int(m.group(2), 16), m.group(3)
                pending = None
            else:
                n = _MAP_IN_NAME.match(line)
                pending = n.group(1) if n else None
                continue
            if size and not path.startswith("/"):
                base = os.path.basename(path)
                ranges.append(TextRange(addr, addr + size, base[:-2] if base.endswith(".o") else base))
    if out_addr < 0:
        raise X86rcError([f"{map_path}: no .text output section (map missing or stale: rm {elf} && make)"])
    return TextRanges(ranges), out_addr, out_size


# ---------------------------------------------------------------------------------------------------- disassembly
_INSN_LINE = re.compile(r"^\s*([0-9a-f]+):\t(.*)$")


def read_listing(elf: str) -> list[tuple[int, str]]:
    """objdump's instructions of .text as (address, text). -D decodes data labels in .text as code, -z keeps
    objdump from skipping zero runs, so the addresses are contiguous."""
    argv = ["objdump", "-D", "-z", "-j", ".text", "-M", "intel", "--no-show-raw-insn", "-w", elf]
    out: list[tuple[int, str]] = []
    for line in tool(argv).splitlines():
        m = _INSN_LINE.match(line)
        if m:
            body = m.group(2)
            out.append((int(m.group(1), 16), body.rsplit("\t", 1)[-1].strip()))
    if not out:
        raise X86rcError([f"{elf}: objdump listed no instructions in .text"])
    return out


# ---------------------------------------------------------------------------------------------------- everything
def load(elf: str, map_path: str) -> ElfInfo:
    if not os.path.exists(elf):
        raise X86rcError([f"{elf}: no such file"])
    stale = f"map missing or stale: rm {elf} && make"
    if not os.path.exists(map_path):
        raise X86rcError([stale])
    if os.path.getmtime(map_path) + MAP_STALE_SLACK < os.path.getmtime(elf):
        raise X86rcError([f"{stale} ({map_path} is older than {elf})"])
    sections = read_sections(elf)
    text_sec = next((s for s in sections if s.name == ".text"), None)
    if text_sec is None:
        raise X86rcError([f"{elf}: no .text section"])
    text, map_addr, map_size = read_map(map_path, elf)
    if (map_addr, map_size) != (text_sec.addr, text_sec.size):
        raise X86rcError([f"{stale} (the map's .text is {map_addr:#x}+{map_size:#x}, the ELF's is "
                          f"{text_sec.addr:#x}+{text_sec.size:#x})"])
    if not len(text):
        raise X86rcError([f"{map_path}: no object with a relative path contributes to .text (is the ELF linked "
                          "from relative object paths?)"])
    plt = [(s.addr, s.end) for s in sections if s.name == ".plt" or s.name.startswith(".plt.")]
    return ElfInfo(elf, sections, read_symbols(elf), read_relocs(elf), text, plt, read_listing(elf), text_sec.end)
