"""externs.py - parse web/externs.def: the library functions the game calls, with their System V argument kinds.

Line grammar:  RET NAME(KIND, ...) [native=SYM] [web=SYM] [after=HOOK] [yield]     '#' starts a comment.
native/web: the C symbol each back-end's bridge calls (default NAME). after: a `void HOOK(void)` the bridge calls
after the function returns. yield: the web build may yield to the browser inside this call.
"""
from __future__ import annotations

import re
from dataclasses import dataclass

PARAM_KINDS = ("int", "unsigned", "u8", "u64", "i64", "size", "ssize", "ptr", "float", "double", "code",
               "cb:key", "cb:char", "cb:scroll", "cb:mouse")
RET_KINDS = ("void", "int", "unsigned", "u8", "u64", "i64", "size", "ssize", "ptr", "float", "double")
CTYPE = {"void": "void", "int": "int", "unsigned": "unsigned", "u8": "unsigned char", "u64": "uint64_t",
         "i64": "int64_t", "size": "size_t", "ssize": "intptr_t", "ptr": "void *", "float": "float",
         "double": "double", "code": "uint64_t", "cb:key": "void *", "cb:char": "void *",
         "cb:scroll": "void *", "cb:mouse": "void *"}
FLOAT_KINDS = ("float", "double")


@dataclass(frozen=True)
class Extern:
    name: str
    ret: str
    params: tuple[str, ...]
    native: str
    web: str
    after: str | None
    yields: bool


_LINE = re.compile(r"^(\w+)\s+(\w+)\(([^)]*)\)\s*(.*)$")


def load(path: str) -> dict[str, Extern]:
    out: dict[str, Extern] = {}
    with open(path, encoding="utf-8") as f:
        for n, raw in enumerate(f, 1):
            line = raw.split("#", 1)[0].strip()
            if not line:
                continue
            m = _LINE.match(line)
            if not m:
                raise ValueError(f"{path}:{n}: cannot parse: {raw.rstrip()}")
            ret, name, plist, attrs = m.groups()
            params = tuple(p.strip() for p in plist.split(",") if p.strip())
            if ret not in RET_KINDS:
                raise ValueError(f"{path}:{n}: unknown return kind {ret}")
            for p in params:
                if p not in PARAM_KINDS:
                    raise ValueError(f"{path}:{n}: unknown parameter kind {p}")
            native = web = name
            after = None
            yields = False
            for a in attrs.split():
                if a == "yield":
                    yields = True
                elif a.startswith("native="):
                    native = a[7:]
                elif a.startswith("web="):
                    web = a[4:]
                elif a.startswith("after="):
                    after = a[6:]
                else:
                    raise ValueError(f"{path}:{n}: unknown attribute {a}")
            if name in out:
                raise ValueError(f"{path}:{n}: {name} declared twice")
            out[name] = Extern(name, ret, params, native, web, after, yields)
    return out
