"""bridges.py - the library call bridges of the recompiled game (S5).

generate(externs, out_dir) writes out_dir/bridges_native.c and out_dir/bridges_web.c. Both define `void b_<NAME>(void)`
for every extern of web/externs.def; they differ only in the C symbol each bridge calls (Extern.native / Extern.web).

A bridge is what a `call` to a PLT stub becomes in the generated code (codegen.py: `SYNC_OUT b_NAME(); SYNC_IN`). It
reads the System V arguments of the call from RC_CPU, calls the host function and stores the result where the guest
expects it:
  - integer-class parameters (every kind but float and double) come from rdi rsi rdx rcx r8 r9, then from the guest
    stack; float-class parameters come from the low lane of xmm0..7, then from the guest stack;
  - one counter numbers the stack slots of both classes in call order. A slot is 8 bytes at [rsp + 8*k]: the generated
    `call` pushes no return address before it calls the bridge, so slot 0 is at [rsp];
  - the result goes to rax (zero-extended for int, unsigned and u8, sign-extended for ssize, whole otherwise) or to
    the low lane of xmm0 with the high lane cleared.
A `cb:K` parameter is a guest function the library will call back: the bridge registers it with rc_cb_set (together
with the window, which must be the first parameter) and hands the library rc_cb_host(K) instead, a host trampoline
that queues the event for rc_cb_drain. The library's own result is dropped and rax is the previous guest function.
An `after=HOOK` runs after the result is stored.

Limit: a PLT stub reached by a tail `jmp` finds the return address at [rsp], so a tail-jumped extern with stack-passed
arguments would read the wrong slots; codegen.py rejects such a tail jump. The game tail-jumps only glRotatef and
glfwSetWindowShouldClose, whose arguments are all in registers.
"""
from __future__ import annotations

import os

from externs import CTYPE, FLOAT_KINDS, Extern

INT_REGS = ("RC_RDI", "RC_RSI", "RC_RDX", "RC_RCX", "RC_R8", "RC_R9")
N_FLOAT_REGS = 8
CB_ENUM = {"cb:key": "RC_CB_KEY", "cb:char": "RC_CB_CHAR", "cb:scroll": "RC_CB_SCROLL", "cb:mouse": "RC_CB_MOUSE"}
WIDTH = 114             # a body line is indented by four more columns

# A parameter: C expression of its raw 64-bit slot -> value of the host function's parameter type.
_ARG = {
    "int": "(int32_t){}", "unsigned": "(uint32_t){}", "u8": "(uint8_t){}", "u64": "{}", "i64": "(int64_t){}",
    "size": "(size_t){}", "ssize": "(intptr_t){}", "ptr": "(void *)(uintptr_t){}", "code": "{}",
    "float": "rc_f32({})", "double": "rc_f64({})",
}

# A result: C expression of the host function's return value -> statements that store it in RC_CPU.
_RET = {
    "int": "c->r[RC_RAX] = (uint32_t){};",
    "unsigned": "c->r[RC_RAX] = (uint32_t){};",
    "u8": "c->r[RC_RAX] = (uint8_t){};",
    "u64": "c->r[RC_RAX] = (uint64_t){};",
    "i64": "c->r[RC_RAX] = (uint64_t){};",
    "size": "c->r[RC_RAX] = (uint64_t){};",
    "ssize": "c->r[RC_RAX] = (uint64_t)(int64_t){};",
    "ptr": "c->r[RC_RAX] = (uint64_t)(uintptr_t){};",
    "float": "c->x[0][0] = rc_bits32({}); c->x[0][1] = 0;",
    "double": "c->x[0][0] = rc_bits64({}); c->x[0][1] = 0;",
}


def _slots(params: tuple[str, ...]) -> list[str]:
    """The raw 64-bit slot (a C expression) of every parameter, by the System V classification."""
    ints = floats = stack = 0
    out: list[str] = []
    for kind in params:
        if kind in FLOAT_KINDS:
            if floats < N_FLOAT_REGS:
                out.append(f"c->x[{floats}][0]")
                floats += 1
                continue
        elif ints < len(INT_REGS):
            out.append(f"c->r[{INT_REGS[ints]}]")
            ints += 1
            continue
        out.append("rc_ld64(c->r[RC_RSP])" if stack == 0 else f"rc_ld64(c->r[RC_RSP] + {8 * stack})")
        stack += 1
    return out


def _call_lines(head: str, args: list[str], tail: str) -> list[str]:
    """`head(args)tail` wrapped at WIDTH columns on argument boundaries; continuation lines align under the first
    argument, or take an eight-column indent when the head is long."""
    if not args:
        return [f"{head}(){tail}"]
    pad = " " * (len(head) + 1 if len(head) < 40 else 8)
    lines: list[str] = []
    cur = head + "("
    for i, a in enumerate(args):
        piece = a + (", " if i + 1 < len(args) else ")" + tail)
        if len(cur) + len(piece.rstrip()) > WIDTH and cur.strip():
            lines.append(cur.rstrip())
            cur = pad
        cur += piece
    lines.append(cur)
    return lines


def _bridge(e: Extern, sym: str) -> str:
    slots = _slots(e.params)
    cbs = [i for i, k in enumerate(e.params) if k in CB_ENUM]
    body: list[str] = []
    if cbs:
        if len(cbs) != 1:
            raise ValueError(f"{e.name}: more than one callback parameter")
        i = cbs[0]
        if i == 0 or e.params[0] != "ptr":
            raise ValueError(f"{e.name}: a callback parameter must follow the window (a first parameter of kind ptr)")
        if e.ret not in ("void", "ptr"):
            raise ValueError(f"{e.name}: a callback setter returns void or ptr, not {e.ret}")
        enum = CB_ENUM[e.params[i]]
        args = [_ARG[k].format(slots[j]) if j != i else f"rc_cb_host({enum})" for j, k in enumerate(e.params)]
        args[0] = "window"
        body.append(f"void *window = {_ARG['ptr'].format(slots[0])};")
        body.append(f"uint64_t prev = rc_cb_set({enum}, window, {slots[i]});")
        body += _call_lines(f"(void){sym}", args, ";")
        if e.ret != "void":
            body.append("c->r[RC_RAX] = prev;")
    else:
        args = [_ARG[k].format(s) for k, s in zip(e.params, slots)]
        if e.ret == "void":
            body += _call_lines(sym, args, ";")
        else:
            store_head, _, store_tail = _RET[e.ret].partition("{}")
            body += _call_lines(store_head + sym, args, store_tail)
    if e.after:
        body.append(f"{e.after}();")
    text = "\n".join(body)
    sig = f"{e.ret} {e.name}({', '.join(e.params)})"
    out = [f"/* {sig} */", f"void b_{e.name}(void)", "{"]
    if "c->" in text:
        out.append("    rc_cpu *const c = RC_CPU;")
    out += ["    " + ln for ln in text.split("\n")]
    out.append("}")
    return "\n".join(out)


def _prototype(e: Extern, sym: str) -> str:
    return f"{CTYPE[e.ret]} {sym}({', '.join(CTYPE[p] for p in e.params) or 'void'});"


def _render(externs: dict[str, Extern], backend: str) -> str:
    protos: dict[str, str] = {}
    owner: dict[str, str] = {}
    hooks: list[str] = []
    for e in externs.values():
        sym = e.native if backend == "native" else e.web
        proto = _prototype(e, sym)
        if protos.setdefault(sym, proto) != proto:
            raise ValueError(f"{e.name}: {backend} symbol {sym} is declared as '{protos[sym]}' by {owner[sym]} "
                             f"and as '{proto}' here")
        owner.setdefault(sym, e.name)
        if e.after and e.after not in hooks:
            hooks.append(e.after)
    out = [
        f"/* bridges_{backend}.c - GENERATED by tools/x86rc/bridges.py from web/externs.def; do not edit.",
        f" * One void b_<NAME>(void) per library function the game calls: it reads the System V arguments from RC_CPU,",
        f" * calls the {backend} symbol and stores the result in rax or xmm0. No library header is included. */",
        '#include "rc.h"',
        "",
    ]
    out += list(protos.values())
    out += [f"void {h}(void);" for h in hooks]
    for e in externs.values():
        out += ["", _bridge(e, e.native if backend == "native" else e.web)]
    return "\n".join(out) + "\n"


def _write_if_changed(path: str, text: str) -> None:
    try:
        with open(path, encoding="utf-8") as f:
            if f.read() == text:
                return
    except FileNotFoundError:
        pass
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)


def generate(externs: dict[str, Extern], out_dir: str) -> None:
    """Write out_dir/bridges_native.c and out_dir/bridges_web.c (only when their content changed)."""
    os.makedirs(out_dir, exist_ok=True)
    for backend in ("native", "web"):
        _write_if_changed(os.path.join(out_dir, f"bridges_{backend}.c"), _render(externs, backend))
