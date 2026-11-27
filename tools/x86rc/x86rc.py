"""x86rc - static recompiler: a linked x86-64 ELF -> C that builds natively (to check the translation) and with
Emscripten (the web build). Spec: docs/superpowers/specs/2026-11-27-assemblycraft-web-build-design.md.

  x86rc.py analyse --elf E --map M --externs D [--regions]     what the analysis finds (no files written)
  x86rc.py gen     --elf E --map M --externs D --out DIR [--allow-unsupported]    write the C into DIR
  x86rc.py cc      --target native|web --gen DIR --out PATH [--trace]            compile and link DIR's C

Each subcommand imports its modules when it runs: `cc` needs no binutils, so it runs in the Emscripten container.
Run it with /usr/bin/python3 (the Makefile's PYTHON).
"""
from __future__ import annotations

import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))


def _fail(lines: list[str]) -> int:
    for line in lines:
        print(line, file=sys.stderr)
    print(f"x86rc: {len(lines)} problem(s)", file=sys.stderr)
    return 1


def _summary(stats, elf: str) -> str:
    def n(v: int) -> str:
        return f"{v:,}"

    return "\n".join([
        f"x86rc analyse: {elf}",
        f"game text:        {n(stats.ranges)} object ranges in 0x{stats.text_lo:x}..0x{stats.text_hi:x}, "
        f"{n(stats.text_bytes)} bytes, {n(stats.decoded)} instructions decoded",
        f"roots:            {n(stats.roots)} (main {stats.roots_main}, relocation targets {n(stats.roots_reloc)}, "
        f"lea targets {n(stats.roots_lea)}; overlaps counted once)",
        f"translated:       {n(stats.reachable)} reachable instructions",
        f"regions:          {n(stats.regions)} ({n(stats.entries)} entries, {n(stats.inner_entries)} not at a "
        f"region start; {stats.object_starts} starts added at object boundaries)",
        f"yielding regions: {n(stats.yielding)} of {n(stats.regions)} ({n(stats.indirect)} hold an indirect call "
        "or jump)",
        f"externs used:     {len(stats.externs_used)} of {stats.externs_declared} declared: "
        + " ".join(stats.externs_used),
        f"main:             0x{stats.main:x} (region {stats.main_region})",
    ])


def _regions(prog) -> str:
    out = []
    for r in prog.regions:
        inner = [f"{e:x}" for e in r.entries if e != r.start]
        out.append(f"{r.start:x} {r.name} ({r.module}) insns={len(r.insns)} entries={len(r.entries)} "
                   f"labels={len(r.labels)}{' yields' if r.yields else ''}"
                   + (f" inner={','.join(inner)}" if inner else ""))
    return "\n".join(out)


def main(argv: list[str]) -> int:
    if len(argv) >= 2 and argv[1] == "cc":
        import build                       # noqa: PLC0415 - lazy by design, see the module docstring
        return build.cc_main(argv[2:])

    import argparse                        # noqa: PLC0415
    ap = argparse.ArgumentParser(prog="x86rc.py", description=__doc__.split("\n\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True, metavar="{analyse,gen,cc}")
    for name, helptext in (("analyse", "analyse the ELF and print a summary"),
                           ("gen", "analyse the ELF and write the C code")):
        p = sub.add_parser(name, help=helptext)
        p.add_argument("--elf", required=True, help="the linked ELF (linked with -Wl,--emit-relocs)")
        p.add_argument("--map", required=True, help="the linker map of that link (-Wl,-Map=...)")
        p.add_argument("--externs", required=True, help="web/externs.def")
        if name == "analyse":
            p.add_argument("--regions", action="store_true", help="also list every region and its entries")
        else:
            p.add_argument("--out", required=True, help="output directory")
            p.add_argument("--allow-unsupported", action="store_true",
                           help="emit a runtime fault for an unsupported instruction instead of failing")
    sub.add_parser("cc", help="compile and link generated C (arguments: --target native|web --gen DIR --out PATH "
                              "[--trace])")
    args = ap.parse_args(argv[1:])

    import analysis                        # noqa: PLC0415
    import externs                         # noqa: PLC0415
    from ir import X86rcError              # noqa: PLC0415
    try:
        decls = externs.load(args.externs)
        if args.cmd == "analyse":
            prog, stats = analysis.analyse_full(args.elf, args.map, decls)
            print(_summary(stats, args.elf))
            if args.regions:
                print(_regions(prog))
        else:
            prog = analysis.analyse(args.elf, args.map, decls)
            import codegen                 # noqa: PLC0415
            codegen.generate(prog, args.out, args.allow_unsupported)
    except X86rcError as e:
        return _fail(e.lines)
    except (ValueError, OSError) as e:
        return _fail([f"{e}"])
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
