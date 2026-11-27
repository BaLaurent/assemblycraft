#!/usr/bin/python3
"""coverage.py - does the instruction test cover every instruction form the game uses?

  coverage.py GAME_FORMS INSN_FORMS

Each file lists one Insn.form() per line (forms.txt written by `x86rc.py gen`). Prints `missing <form>` for every
form of GAME_FORMS that INSN_FORMS lacks, and exits 1 if there is any. rdtsc and syscall cannot be compared
(their results differ per run or per host) and are exempt.
"""
from __future__ import annotations

import sys

EXEMPT = frozenset({"rdtsc", "syscall"})


def read_forms(path: str) -> list[str]:
    with open(path, encoding="utf-8") as f:
        return [line.strip() for line in f if line.strip()]


def main(argv: list[str]) -> int:
    if len(argv) != 2:
        print("usage: coverage.py GAME_FORMS INSN_FORMS", file=sys.stderr)
        return 2
    have = set(read_forms(argv[1]))
    missing = [f for f in read_forms(argv[0]) if f not in have and f not in EXEMPT]
    for f in missing:
        print(f"missing {f}")
    return 1 if missing else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
