# AssemblyCraft web build: implementation plan

> **Who runs this:** one **orchestrator** (the strongest model) and parallel **subagents**. The orchestrator writes the contracts (Wave 0), fans out the workstreams (Wave 1), reviews every deliverable, owns every project-wide gate, routes each fix to the file's owner, and makes every commit. Required skills for the orchestrator: `orchestrating-parallel-implementation-runs`, then `omabox` and `assemblycraft-gdb-live-driver` for Gate B, `ftp-deploy` and `baazcool-hub-add-project-link` for Gate E (this plan uses only their FTP rules, not the link card).

**Goal:** `make web` turns the unchanged NASM game into WebAssembly. The result is deployed at `https://baazcool.fr/assemblycraft/` and plays single-player with saves, and multiplayer with native and browser peers mixed.

**Architecture:**
- A Python static recompiler (`tools/x86rc/`) reads the linked x86-64 ELF and writes C. Guest memory keeps the same addresses as the native program, and the registers become C locals.
- The same C builds natively, so `--selftest` can prove the translation, and builds under Emscripten for the web, with a fixed-function GL layer over WebGL 2, Web Audio, IDBFS and a WebSocket socket layer.
- A NASM gateway (`server/acgate.asm`) on the VPS carries the browser's UDP over WebSocket.

**Tech stack:**
- NASM 3.02, GNU binutils 2.46 (objdump and readelf), gcc 16, GNU Make 4.4.
- Python 3 standard library, run with `/usr/bin/python3`.
- Emscripten 7.0.1 in the Docker image `emscripten/emsdk:7.0.1`.
- WebGL 2, Web Audio, IDBFS.
- Caddy 2.6.2 on the VPS. Chromium for the browser checks.

## Context

The user asked for a WebAssembly build of AssemblyCraft and approved the spec `docs/superpowers/specs/2026-11-27-assemblycraft-web-build-design.md` (commit `0fd41c9`).

What is required:
- Single-player in the browser: rendering, input, audio, and saves persisted in IndexedDB.
- Multiplayer between browser and native players through `wss://icesflow.com/acgate`.
- Hosting at `baazcool.fr/assemblycraft/`.

The NASM sources stay the only game source. `make test` must stay green.

## Global constraints

- **Where this plan and the spec differ, this plan wins.** The deliberate differences:
  1. **GL:** the web build uses its own fixed-function layer, `web/web_gl.c`, over WebGL 2, not `LEGACY_GL_EMULATION`.
     - Emscripten's `libglemu.js` has no `glMultiTexCoord2f`, and the lightmap needs it (`src/light.asm` `light_bind_index`).
     - Its `glfwGetKeyName` and `glfwSetWindowMonitor` abort, so they are replaced too.
  2. **Region transfers:** a jump into another region **returns the target address** to a dispatch loop; it is not a C call. The C stack depth therefore equals the guest call depth, and jump cycles between regions cannot grow it.
  3. **ASYNCIFY:** no `ASYNCIFY_ONLY` list. The recompiler marks the regions that can reach a yield and emits two dispatchers: `rc_dispatch`, and `rc_dispatch_ny`, which holds only non-yielding code. Binaryen's own call-graph analysis then instruments exactly the yielding paths.
  4. **Region starts:** only call targets, global `.text` symbols and `main` start a region. Other relocation-referenced code addresses become extra entries of the region that contains them.
  5. **Emscripten in Docker:** emcc runs in `emscripten/emsdk:7.0.1` directly. There is no `web/Dockerfile` and no `web-image` target. The outputs are `index.html`, `index.js` and `index.wasm`.
  6. **acgate allow-list:** acgate learns only `other_pub` from RV_PEER, and only when it is a public IP. `other_lan` is ignored, because acgate's VPS hosts Docker networks on 172.16/12.
  7. **GLFW callbacks:** they are queued and delivered inside the `glfwPollEvents` bridge on both back-ends, which matches native GLFW.
  8. **Page parameters:** the web argv is `assemblycraft --data-dir /persist` followed by every `arg` query parameter in order. The query parameter `gate=` overrides the WebSocket URL.
- **Python:** always `/usr/bin/python3` (the Makefile's `PYTHON`). The `python3` on this workstation is a pyenv shim that hangs.
- **Copy:** French for page text. English for code, comments, logs and commit messages. Commit style: `area: what changed` (see `git log`).
- **No stubs:** no TODO, placeholder or "not implemented" path. An unsupported case fails loudly, and names the address, instruction or GL enum.
- **One writer per file** (table below). The Makefile, the contract files and every commit belong to the orchestrator.

## Execution model

```mermaid
flowchart TB
  W0[Wave 0 · orchestrator<br/>contracts + Makefile + skeletons, commit] --> W1
  subgraph W1[Wave 1 · 9 subagents in parallel]
    S1[S1 analysis] --- S2[S2 codegen] --- S3[S3 semantics] --- S4[S4 insn test] --- S5[S5 runtime+bridges+builder]
    S6[S6 web platform] --- S7[S7 web GL] --- S8[S8 web net] --- S9[S9 acgate]
  end
  W1 --> GA[Gate A · translation: rc-test green]
  GA --> GB[Gate B · native recompiled game in omabox]
  GB --> GC[Gate C · web single-player]
  GC --> GD[Gate D · acgate review+deploy, browser multiplayer]
  GD --> GE[Gate E · deploy baazcool.fr + live checks]
```

| Stream | Owns (sole writer) | Effort |
|---|---|---|
| W0 orchestrator | `Makefile`, `tools/x86rc/ir.py`, `tools/x86rc/externs.py`, `tools/x86rc/runtime/rc.h`, `web/externs.def`, `web/web_net.h`, `docs/superpowers/plans/2026-11-27-assemblycraft-web-build.md` | — |
| S1 analysis | `tools/x86rc/x86rc.py`, `elfinfo.py`, `disasm.py`, `analysis.py` | hi |
| S2 codegen | `tools/x86rc/codegen.py` | hi |
| S3 semantics | `tools/x86rc/semantics.py`, `tools/x86rc/runtime/rc_ops.h` (both replace W0 skeletons) | hi |
| S4 insn test | `tools/x86rc/tests/gen_insn.py`, `cmpdump.py`, `coverage.py` | med |
| S5 runtime | `tools/x86rc/bridges.py`, `build.py`, `runtime/rc_core.c`, `runtime/rc_callbacks.c`, `runtime/rc_native.c` | hi |
| S6 web platform | `web/web_main.c`, `web_sys.c`, `web_glfw.c`, `web_audio.c`, `web_threads.c`, `pre.js`, `shell/index.html` | med |
| S7 web GL | `web/web_gl.c`, `web/ffp.h`, `web/tests/gltest.c` | hi |
| S8 web net | `web/web_net.c` | med |
| S9 acgate | `server/acgate.asm`, `server/acgate.service` | hi |

**Rules every subagent gets** (paste into the shared `context` of the Wave 1 `task` call):
- Read `docs/superpowers/plans/2026-11-27-assemblycraft-web-build.md`, at least "Global constraints", "Wave 0", your own S-section and the appendices.
- Read the contract files on disk. The code on disk wins over prose.
- Write only the files you own. Never edit the Makefile, a contract file or another stream's file.
- A contract gap (a missing function, or a signature that does not fit) is **reported** in your final message, never worked around. If you are blocked, message the orchestrator (`agent://` of your parent).
- Run only your section's "Self-check" commands. Never run `make`, `make test`, `make rc*` or `make web*` as a whole, unless your Self-check names that target. No formatters. No commits. Throwaway harnesses go in `/tmp`; anything the emsdk container must see goes in `build/selfcheck/<stream>/` instead (the container mounts only the repo, and `build/` is gitignored). Never put throwaways elsewhere in the repo.
- Production code only.
- Final message: the files you wrote, the Self-check commands with their results, and any contract gaps.

**Orchestrator loop after Wave 1:**
1. For each completed stream, read its files against its "Done when". Send defects back to the same stream, as a new `task` with the stream name, the file and the exact failure.
2. Run the gates in order. Use the failure routing table ("Failure routing") to decide who fixes a gate failure.
3. Commit after each green gate with the eval `commit` helper (`d = await commit.draft(); await d.commit(subject, [])`). Never use `git add`.
4. Anything deferred becomes a GitHub issue on `BaLaurent/assemblycraft` with the labels `need-triage` and `ready-for-human` (`gh issue create`).

## Wave 0: contracts (orchestrator, serial)

### W0.1 Repo prep
- `git status --short` and `git log --oneline -3`. Only `.ori/` may be untracked; `HEAD` must contain `0fd41c9`. Other agents may be working, so adapt to any newer commits.
- `mkdir -p docs/superpowers/plans`. Copy this plan there as `docs/superpowers/plans/2026-11-27-assemblycraft-web-build.md`.
- `mkdir -p tools/x86rc/runtime tools/x86rc/tests web/shell web/tests`.

### W0.2 Makefile
Replace the `build/assemblycraft` rule with:
```make
build/assemblycraft: $(OBJS) ; gcc -no-pie -pthread -Wl,--emit-relocs -Wl,-Map=build/assemblycraft.map -o $@ $(OBJS) -lglfw -lGL -lpulse-simple
```
Insert this block before the `.PHONY` line, and add `rc rc-native rc-test web web-serve web-gltest gate` to `.PHONY`:
```make
# ---- recompiled builds: x86-64 -> C (tools/x86rc), the native check build, WebAssembly (web/) ----------------
# Spec: docs/superpowers/specs/2026-11-27-assemblycraft-web-build-design.md
PYTHON ?= /usr/bin/python3
RC := $(PYTHON) tools/x86rc/x86rc.py
RC_SRC := $(wildcard tools/x86rc/*.py) web/externs.def
EMSDK_IMAGE := emscripten/emsdk:7.0.1
DOCKER_EMSDK := docker run --rm -u $$(id -u):$$(id -g) -e HOME=/tmp -e EM_CACHE=/src/build/web/emcache -v $(CURDIR):/src -w /src $(EMSDK_IMAGE)
build/rc/gen/forms.txt: build/assemblycraft $(RC_SRC)
	$(RC) gen --elf build/assemblycraft --map build/assemblycraft.map --externs web/externs.def --out build/rc/gen
rc: build/rc/gen/forms.txt
rc-native: rc
	$(RC) cc --target native --gen build/rc/gen --out build/rc/assemblycraft-rc
build/rc/insn/insn.asm: tools/x86rc/tests/gen_insn.py
	mkdir -p build/rc/insn && $(PYTHON) tools/x86rc/tests/gen_insn.py --asm $@ --meta build/rc/insn/insn.meta
build/rc/insn/insn: build/rc/insn/insn.asm
	nasm -f elf64 -g -F dwarf $< -o build/rc/insn/insn.o && gcc -no-pie -Wl,--emit-relocs -Wl,-Map=build/rc/insn/insn.map -o $@ build/rc/insn/insn.o
build/rc/insn/gen/forms.txt: build/rc/insn/insn $(RC_SRC)
	$(RC) gen --elf build/rc/insn/insn --map build/rc/insn/insn.map --externs web/externs.def --out build/rc/insn/gen
rc-test: rc-native build/rc/insn/gen/forms.txt
	$(RC) cc --target native --gen build/rc/insn/gen --out build/rc/insn/insn-rc
	./build/rc/insn/insn > build/rc/insn/native.bin
	./build/rc/insn/insn-rc > build/rc/insn/rc.bin
	$(PYTHON) tools/x86rc/tests/cmpdump.py --meta build/rc/insn/insn.meta build/rc/insn/native.bin build/rc/insn/rc.bin
	$(PYTHON) tools/x86rc/tests/coverage.py build/rc/gen/forms.txt build/rc/insn/gen/forms.txt
	./build/rc/assemblycraft-rc --selftest
web: rc
	$(DOCKER_EMSDK) python3 tools/x86rc/x86rc.py cc --target web --gen build/rc/gen --out build/web/dist
web-serve: ; $(PYTHON) -m http.server 8615 --bind 127.0.0.1 --directory build/web/dist
web-gltest:
	mkdir -p build/web/gltest
	$(DOCKER_EMSDK) emcc -O2 -Iweb -sUSE_GLFW=3 -sMIN_WEBGL_VERSION=2 -sMAX_WEBGL_VERSION=2 -sENVIRONMENT=web web/tests/gltest.c web/web_gl.c -o build/web/gltest/index.html
gate: | build ; nasm $(NASMFLAGS) server/acgate.asm -o build/acgate.o && ld -static -o build/acgate build/acgate.o
```
Before relinking, record the baseline with `./build/assemblycraft --selftest | tail -1`. Then run `rm -f build/assemblycraft && make && make test`. The map `build/assemblycraft.map` must exist, and the selftest summary line must equal the recorded one. Gate A compares against that line.

### W0.3 `tools/x86rc/externs.py` (verbatim)
```python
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
```

### W0.4 `web/externs.def` (verbatim; 93 functions, exactly `nm -u build/*.o` minus what the game objects define)
```
# web/externs.def - every library function the game calls (see tools/x86rc/externs.py for the grammar).
# ---- OpenGL 1.x fixed function (web: web/web_gl.c over WebGL 2) ----
void glActiveTexture(unsigned) web=ffp_glActiveTexture
void glAlphaFunc(unsigned, float) web=ffp_glAlphaFunc
void glBegin(unsigned) web=ffp_glBegin
void glBindBuffer(unsigned, unsigned) web=ffp_glBindBuffer
void glBindTexture(unsigned, unsigned) web=ffp_glBindTexture
void glBlendFunc(unsigned, unsigned) web=ffp_glBlendFunc
void glBufferData(unsigned, ssize, ptr, unsigned) web=ffp_glBufferData
void glClear(unsigned) web=ffp_glClear
void glClearColor(float, float, float, float) web=ffp_glClearColor
void glClientActiveTexture(unsigned) web=ffp_glClientActiveTexture
void glColor3f(float, float, float) web=ffp_glColor3f
void glColor4f(float, float, float, float) web=ffp_glColor4f
void glColor4ub(u8, u8, u8, u8) web=ffp_glColor4ub
void glColorPointer(int, unsigned, int, ptr) web=ffp_glColorPointer
void glDepthMask(u8) web=ffp_glDepthMask
void glDisable(unsigned) web=ffp_glDisable
void glDisableClientState(unsigned) web=ffp_glDisableClientState
void glDrawArrays(unsigned, int, int) web=ffp_glDrawArrays
void glEnable(unsigned) web=ffp_glEnable
void glEnableClientState(unsigned) web=ffp_glEnableClientState
void glEnd() web=ffp_glEnd
void glFogf(unsigned, float) web=ffp_glFogf
void glFogfv(unsigned, ptr) web=ffp_glFogfv
void glFogi(unsigned, int) web=ffp_glFogi
void glFrustum(double, double, double, double, double, double) web=ffp_glFrustum
void glGenBuffers(int, ptr) web=ffp_glGenBuffers
void glGenTextures(int, ptr) web=ffp_glGenTextures
void glGetFloatv(unsigned, ptr) web=ffp_glGetFloatv
u8 glIsEnabled(unsigned) web=ffp_glIsEnabled
void glLineWidth(float) web=ffp_glLineWidth
void glLoadIdentity() web=ffp_glLoadIdentity
void glMatrixMode(unsigned) web=ffp_glMatrixMode
void glMultiTexCoord2f(unsigned, float, float) web=ffp_glMultiTexCoord2f
void glOrtho(double, double, double, double, double, double) web=ffp_glOrtho
void glPixelStorei(unsigned, int) web=ffp_glPixelStorei
void glPopMatrix() web=ffp_glPopMatrix
void glPushMatrix() web=ffp_glPushMatrix
void glRotatef(float, float, float, float) web=ffp_glRotatef
void glScalef(float, float, float) web=ffp_glScalef
void glScissor(int, int, int, int) web=ffp_glScissor
void glTexCoord2i(int, int) web=ffp_glTexCoord2i
void glTexCoordPointer(int, unsigned, int, ptr) web=ffp_glTexCoordPointer
void glTexEnvi(unsigned, unsigned, int) web=ffp_glTexEnvi
void glTexImage2D(unsigned, int, int, int, int, int, unsigned, unsigned, ptr) web=ffp_glTexImage2D
void glTexParameteri(unsigned, unsigned, int) web=ffp_glTexParameteri
void glTranslatef(float, float, float) web=ffp_glTranslatef
void glVertex2f(float, float) web=ffp_glVertex2f
void glVertex2i(int, int) web=ffp_glVertex2i
void glVertex3f(float, float, float) web=ffp_glVertex3f
void glVertexPointer(int, unsigned, int, ptr) web=ffp_glVertexPointer
void glViewport(int, int, int, int) web=ffp_glViewport
# ---- GLFW 3 (web: Emscripten -sUSE_GLFW=3, with the overrides in web/web_glfw.c) ----
int glfwInit()
void glfwTerminate()
void glfwWindowHint(int, int)
void glfwWindowHintString(int, ptr)
ptr glfwCreateWindow(int, int, ptr, ptr, ptr)
void glfwDestroyWindow(ptr)
void glfwMakeContextCurrent(ptr)
void glfwSwapInterval(int) web=web_glfwSwapInterval
int glfwWindowShouldClose(ptr)
void glfwSetWindowShouldClose(ptr, int)
void glfwPollEvents() after=rc_after_poll yield
void glfwSwapBuffers(ptr) after=rc_after_swap yield
double glfwGetTime()
void glfwGetFramebufferSize(ptr, ptr, ptr)
void glfwGetWindowSize(ptr, ptr, ptr)
void glfwGetWindowPos(ptr, ptr, ptr)
int glfwGetWindowAttrib(ptr, int)
void glfwSetWindowTitle(ptr, ptr)
int glfwGetKey(ptr, int)
ptr glfwGetKeyName(int, int) web=web_glfwGetKeyName
int glfwGetMouseButton(ptr, int)
void glfwGetCursorPos(ptr, ptr, ptr)
void glfwSetInputMode(ptr, int, int) web=web_glfwSetInputMode
int glfwRawMouseMotionSupported()
ptr glfwSetKeyCallback(ptr, cb:key)
ptr glfwSetCharCallback(ptr, cb:char)
ptr glfwSetScrollCallback(ptr, cb:scroll)
ptr glfwSetMouseButtonCallback(ptr, cb:mouse)
ptr glfwGetPrimaryMonitor()
ptr glfwGetVideoMode(ptr)
void glfwSetWindowMonitor(ptr, ptr, int, int, int, int, int) web=web_glfwSetWindowMonitor
# ---- PulseAudio simple API (web: Web Audio, web/web_audio.c) ----
ptr pa_simple_new(ptr, ptr, int, ptr, ptr, ptr, ptr, ptr, ptr) web=web_pa_simple_new
int pa_simple_write(ptr, ptr, size, ptr) web=web_pa_simple_write
void pa_simple_free(ptr) web=web_pa_simple_free
# ---- pthreads (stream.asm's generator worker; web: no threads, web/web_threads.c) ----
int pthread_create(ptr, ptr, code, ptr) native=rc_native_pthread_create web=web_pthread_create
int pthread_join(u64, ptr) web=web_pthread_join
int pthread_mutex_lock(ptr) web=web_pthread_mutex_lock
int pthread_mutex_unlock(ptr) web=web_pthread_mutex_unlock
int pthread_cond_wait(ptr, ptr) web=web_pthread_cond_wait
int pthread_cond_signal(ptr) web=web_pthread_cond_signal
int pthread_cond_broadcast(ptr) web=web_pthread_cond_broadcast
# ---- libc ----
int usleep(unsigned) web=web_usleep
```
Check: `nm -u build/*.o | awk '/ U /{print $2}' | sort -u > /tmp/u; nm --defined-only build/*.o | awk 'NF==3{print $3}' | sort -u > /tmp/d; comm -23 /tmp/u /tmp/d > /tmp/ext; /usr/bin/python3 -c "import sys; sys.path.insert(0,'tools/x86rc'); import externs; print('\n'.join(sorted(externs.load('web/externs.def'))))" | diff - /tmp/ext`. It must print nothing.

### W0.5 `tools/x86rc/ir.py` (verbatim)
```python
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
```

### W0.6 `tools/x86rc/runtime/rc.h` (verbatim)
```c
/* rc.h - the x86rc runtime contract. Generated code (build/rc/gen), the runtime (tools/x86rc/runtime) and both
 * back-ends (native: rc_native.c, web: web/) include it. Changed only by the orchestrator. */
#ifndef RC_H
#define RC_H
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#ifdef RC_WEB
#define RC_TLS
#else
#define RC_TLS _Thread_local
#endif

enum { RC_RAX, RC_RCX, RC_RDX, RC_RBX, RC_RSP, RC_RBP, RC_RSI, RC_RDI,
       RC_R8, RC_R9, RC_R10, RC_R11, RC_R12, RC_R13, RC_R14, RC_R15 };

typedef struct rc_cpu {
    uint64_t r[16];        /* GPRs in RC_RAX.. order */
    uint64_t x[16][2];     /* xmm n: [n][0] bits 0..63, [n][1] bits 64..127 */
    uint8_t cf, pf, zf, sf, of;
    double st[8];          /* x87 registers as doubles; ST(i) = st[(ftop + i) & 7] */
    uint32_t ftop;
    uint64_t ret;          /* the address popped by the last `ret` executed */
} rc_cpu;

extern RC_TLS rc_cpu rc_cpu_tls;
#define RC_CPU (&rc_cpu_tls)

#define RC_SENTINEL 0x5e5e5e5e5e5e5e50ull   /* return address pushed by host-to-guest calls */

static inline uint8_t  rc_ld8 (uint64_t a) { uint8_t  v; memcpy(&v, (const void *)(uintptr_t)a, 1); return v; }
static inline uint16_t rc_ld16(uint64_t a) { uint16_t v; memcpy(&v, (const void *)(uintptr_t)a, 2); return v; }
static inline uint32_t rc_ld32(uint64_t a) { uint32_t v; memcpy(&v, (const void *)(uintptr_t)a, 4); return v; }
static inline uint64_t rc_ld64(uint64_t a) { uint64_t v; memcpy(&v, (const void *)(uintptr_t)a, 8); return v; }
static inline void rc_st8 (uint64_t a, uint8_t  v) { memcpy((void *)(uintptr_t)a, &v, 1); }
static inline void rc_st16(uint64_t a, uint16_t v) { memcpy((void *)(uintptr_t)a, &v, 2); }
static inline void rc_st32(uint64_t a, uint32_t v) { memcpy((void *)(uintptr_t)a, &v, 4); }
static inline void rc_st64(uint64_t a, uint64_t v) { memcpy((void *)(uintptr_t)a, &v, 8); }
static inline float    rc_f32(uint64_t bits) { uint32_t b = (uint32_t)bits; float f; memcpy(&f, &b, 4); return f; }
static inline double   rc_f64(uint64_t bits) { double d; memcpy(&d, &bits, 8); return d; }
static inline uint32_t rc_bits32(float f)  { uint32_t b; memcpy(&b, &f, 4); return b; }
static inline uint64_t rc_bits64(double d) { uint64_t b; memcpy(&b, &d, 8); return b; }

/* dispatch.c (generated): run the region entry at addr; 0 = it executed `ret`, else the address to continue at */
uint64_t rc_dispatch(uint64_t addr);
uint64_t rc_dispatch_ny(uint64_t addr);       /* only entries of non-yielding regions */
static inline void rc_run(uint64_t n)    { while (n) n = rc_dispatch(n); }
static inline void rc_run_ny(uint64_t n) { while (n) n = rc_dispatch_ny(n); }

/* image.c (generated) */
typedef struct { uint64_t addr; uint64_t size; const unsigned char *data; } rc_section;
extern const rc_section rc_sections[];
extern const unsigned rc_nsections;

/* rc_core.c */
void rc_image_load(void);                       /* copy rc_sections to their addresses (memory must exist) */
int rc_start(int argc, char **argv, char **envp);   /* run guest main on the guest stack; its exit code */
void rc_call_guest(uint64_t target);            /* host->guest call: argument registers already set in RC_CPU */
_Noreturn void rc_bad_ret(uint64_t site, uint64_t want, uint64_t got);
_Noreturn void rc_bad_target(uint64_t addr);
_Noreturn void rc_bad_target_ny(uint64_t addr);
_Noreturn void rc_fault(uint64_t addr, const char *what);  /* guest fault, e.g. "divide error" */
void rc_trace(uint64_t entry);
#ifdef RC_TRACE
#define RC_TRACE_ENTRY(e) rc_trace(e)
#else
#define RC_TRACE_ENTRY(e) ((void)0)
#endif

/* rc_callbacks.c: GLFW callbacks are queued by host trampolines and delivered by rc_cb_drain() */
enum { RC_CB_KEY, RC_CB_CHAR, RC_CB_SCROLL, RC_CB_MOUSE, RC_CB_COUNT };
uint64_t rc_cb_set(int kind, void *window, uint64_t guest_fn);  /* returns the previous guest function */
void *rc_cb_host(int kind);                      /* trampoline to hand to GLFW; NULL while guest_fn is 0 */
void rc_cb_push_key(int key, int scancode, int action, int mods);  /* queue a key event (web: Esc injection) */
void rc_cb_drain(void);

/* back-end (rc_native.c or web/) */
_Noreturn void rc_fatal(const char *msg);
int64_t rc_syscall(int64_t nr, int64_t a1, int64_t a2, int64_t a3, int64_t a4, int64_t a5, int64_t a6);
uint64_t rc_rdtsc(void);                         /* monotonic nanoseconds */
void rc_after_poll(void);
void rc_after_swap(void);

#include "rc_ops.h"   /* instruction helpers (S3) */
#endif
```

### W0.7 `web/web_net.h` (verbatim)
```c
/* web_net.h - the socket system calls of the web build (web/web_net.c), called by web_sys.c's rc_syscall.
 * Arguments and results follow the Linux x86-64 syscall contract: pointers are guest addresses, the result is
 * >= 0 or -errno with Linux numbering. Socket fds are WEB_NET_FD_BASE .. WEB_NET_FD_BASE + WEB_NET_MAX - 1. */
#ifndef WEB_NET_H
#define WEB_NET_H
#include <stdint.h>
#define WEB_NET_FD_BASE 1000
#define WEB_NET_MAX 64
int web_net_is_fd(int64_t fd);
int64_t web_net_socket(int64_t domain, int64_t type, int64_t proto);
int64_t web_net_bind(int64_t fd, uint64_t addr, int64_t len);
int64_t web_net_connect(int64_t fd, uint64_t addr, int64_t len);
int64_t web_net_getsockname(int64_t fd, uint64_t addr, uint64_t lenp);
int64_t web_net_setsockopt(int64_t fd, int64_t level, int64_t name, uint64_t val, int64_t len);
int64_t web_net_sendto(int64_t fd, uint64_t buf, int64_t len, int64_t flags, uint64_t addr, int64_t alen);
int64_t web_net_recvfrom(int64_t fd, uint64_t buf, int64_t len, int64_t flags, uint64_t addr, uint64_t alenp);
int64_t web_net_close(int64_t fd);
#endif
```

### W0.8 Skeletons (replaced wholesale by S3)
- `tools/x86rc/semantics.py`: the docstring `"""semantics.py - C for one x86 instruction (S3)."""`, then:
  ```python
  from ir import Emitter, Insn, Unsupported
  def emit(insn: Insn, e: Emitter) -> None: raise Unsupported(insn)
  def cond(cc: str, e: Emitter) -> str: raise Unsupported(cc)
  ```
- `tools/x86rc/runtime/rc_ops.h`: an include guard `RC_OPS_H` and nothing else.

### W0.9 Check and commit
- `echo '#include "rc.h"' | gcc -fsyntax-only -Itools/x86rc/runtime -x c -` prints nothing.
- The externs diff in W0.4 prints nothing.
- Commit: `x86rc: contracts for the web build (IR, runtime header, externs, Makefile targets) and the plan`.

## Wave 1: parallel workstreams

All nine start together after W0. Inside one wave no stream depends on another's output. Each stream's own checks are listed under its "Self-check".

### S1 Analysis: ELF → `Program`
**Owns:** `tools/x86rc/x86rc.py`, `elfinfo.py`, `disasm.py`, `analysis.py`. **Reads:** `ir.py`, `externs.py`, Appendix A.

**`x86rc.py`** (CLI; first line `sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))`; each subcommand imports its modules lazily, so that `cc` runs in the emsdk container, which has no binutils):
- `analyse --elf E --map M --externs D`: runs the analysis and prints a summary to stdout: game text ranges, regions, entries, translated instructions, yielding regions, externs used, roots.
- `gen --elf E --map M --externs D --out DIR [--allow-unsupported]`: runs `analysis.analyse(...)` and then `codegen.generate(prog, DIR, allow_unsupported)`.
- `cc ...`: `sys.exit(build.cc_main(sys.argv[2:]))`.
- On `X86rcError`: print each line to stderr, then `x86rc: N problem(s)`, and exit 1.

**`elfinfo.py`**: runs `readelf -SW`, `readelf -sW`, `readelf -rW` and `objdump -D -j .text -M intel --no-show-raw-insn -w`, and parses the map. Rules:
- **Game text ranges:** the map's `.text` input sections whose object path is **relative** (does not start with `/`). The crt and libc objects are absolute. Each range carries its module name, the object basename without `.o`.
- **PLT:** the `.plt` section range. A branch target inside it must carry objdump's `<NAME@plt>` annotation, which gives the extern name.
- **Relocations:** read only the sections `.rela.text`, `.rela.rodata` and `.rela.data`. Debug and eh_frame relocations would make every line a root. Absolute types only: `R_X86_64_64`, `R_X86_64_32`, `R_X86_64_32S`; the target is symbol value + addend.
- **Symbols:** `main` (required), plus every `GLOBAL` symbol whose value lies in a game text range.
- **Freshness:** the map must exist and be no older than the ELF. Otherwise raise `X86rcError(["map missing or stale: rm <elf> && make"])`.

**`disasm.py`**: one objdump line → `Insn`. Operand grammar, from the shapes objdump 2.46 prints for this game:
- `DWORD PTR [rip+0x68afb83]        # 6cbafd4 <ui_mx>` → `Mem(32, None, None, 1, 0x6cbafd4, None)`: the RIP-relative operand is resolved from the `#` comment.
- `QWORD PTR [rcx+rax*8]`, `[rax*8+0x4a1234]`, `[rbx-0x10]`, `[rsp+0x8]`, `WORD PTR cs:[rax+rax*1+0x0]`, `BYTE PTR es:[rdi]`, `ds:[rsi]`.
- `lea r,[...]` → `Mem` with width 0.
- `st`, `st(1)` → `Reg("st(0)")`, `Reg("st(1)")`.
- `call/jmp/jXX 402340 <glfwSetWindowShouldClose@plt>` → `target=0x402340`, `ops=()`.
- `movabs rax,0x...`; `rep stos QWORD PTR es:[rdi],rax`; `repz cmps BYTE PTR ds:[rsi],BYTE PTR es:[rdi]`; `repz scas eax,DWORD PTR es:[rdi]`.
- The prefix word `cs` before `nop` is dropped.
- `(bad)`, `fs:`/`gs:`, or any token it cannot parse → an error line `0x<addr>: cannot decode: <text>`.

**`analysis.py`**: `analyse(elf: str, map_path: str, externs: dict[str, Extern]) -> Program`. It collects **all** problems and raises one `X86rcError`.
1. **Decode:** every instruction in the game text ranges goes into an address → `Insn` map. objdump `-D` decodes the two `OBJECT`-typed labels in `.text` (`debug_bonus_add.ret`, `within_48.bad`) as code, which is what they are.
2. **Roots:** `main`, plus every absolute-relocation target inside game text, plus every RIP-relative `lea` operand target inside game text.
3. **Reachability:** a worklist from the roots, following:
   - fall-through to the next instruction after every instruction except `jmp` and `ret` (a `call` falls through to its return address);
   - direct `jmp`/`jXX`/`call` targets inside game text.
   A branch to a PLT stub records the extern. Any other target outside game text is an error. A reachable address that is not the start of a decoded instruction is an error: `0x<addr>: branch target is not an instruction boundary`. A reachable unparsed line is an error.
4. **Region starts:** `main`, plus every direct `call` target, plus every reachable GLOBAL text symbol. A reachable instruction belongs to the region with the greatest start ≤ its address. A reachable address below every start becomes a start itself.
5. **Entries:** a region's start when it is reachable, plus roots inside it, plus targets of direct `jmp`/`jXX` from **another** region, plus the address a previous region falls through into.
6. **Labels:** entries plus targets of direct branches inside the region.
7. **Yields** (repeat until nothing changes): a region yields if any instruction
   - branches (call, jmp or jcc) to a PLT stub whose extern has `yield`; or
   - calls, or jumps or falls through into, a yielding region; or
   - is an indirect `call`/`jmp` while **any** region yields.
8. Fill in the rest of `Program`:
   - `sections`: every SHF_ALLOC section with a type other than NOBITS, with its file bytes.
   - `image_lo`, `bss_end`, `main` as defined in ir.py.
   - Every extern branched to must be in `externs`; otherwise `0x<addr>: extern NAME is not declared in web/externs.def`.

**Self-check:**
- `/usr/bin/python3 tools/x86rc/x86rc.py analyse --elf build/assemblycraft --map build/assemblycraft.map --externs web/externs.def`
- A throwaway NASM file in `/tmp` with a jump table (`dq` labels), a function pointer table, a tail call to an extern and a fall-through into a global function, linked like the Makefile's insn rule (gcc `-no-pie -Wl,--emit-relocs -Wl,-Map=...`), run through `analyse`.

**Done when:**
- `analyse` on `build/assemblycraft` exits 0 in under 60 s.
- It reports about 147k translated instructions, `main` found, 93 or fewer externs used and at least 1 yielding region.
- The `/tmp` sample shows every jump-table case as an entry of its function's region, not as its own region.

### S2 Codegen: `Program` → C
**Owns:** `tools/x86rc/codegen.py`. **Reads:** `ir.py`, `rc.h`, `externs.py`, the "Generated code shapes" section below.

`generate(prog: Program, out_dir: str, allow_unsupported: bool) -> None`:
- Write every file only when its content changed (write-if-changed). Write `forms.txt` **last**.
- First call `bridges.generate(prog.externs, out_dir)` (S5).

It writes:

| File | Content |
|---|---|
| `m_<module>.c` | `#include "rc.h"`, `#include "regions.h"`, then each region of that module (module of its start) |
| `regions.h` | `uint64_t r_<hex>(uint64_t entry);` for every region, `void b_<NAME>(void);` for every extern in `prog.plt` values |
| `dispatch.c` | `rc_dispatch`: a `switch` over **every** entry of every region, `case 0x<entry>ull: return r_<start>(0x<entry>ull);`, `default: rc_bad_target(a);`. `rc_dispatch_ny`: the same for entries of non-yielding regions only, `default: rc_bad_target_ny(a);` |
| `image.c` | one `static const unsigned char s_<i>[]` per section (hex bytes, 32 per line), `const rc_section rc_sections[] = {...}; const unsigned rc_nsections = N;` |
| `rc_layout.h` | `#define RC_IMAGE_LO`, `RC_BSS_END`, `RC_STACK_LO` = round_up(bss_end, 64 KiB), `RC_STACK_HI` = `RC_STACK_LO` + 8 MiB, `RC_GUEST_END` = round_up(`RC_STACK_HI`, 16 MiB), `RC_MAIN`; all as `0x…ull`. `RC_GUEST_END` > 3 GiB → `X86rcError` |
| `sources.txt` | the generated `.c` files, one name per line, relative to `out_dir` (modules, `dispatch.c`, `image.c`; not the bridges) |
| `yields.txt` | `<hex start> <name>` per yielding region |
| `report.txt` | region, entry and instruction counts, yielding regions, the 20 largest regions |
| `forms.txt` | sorted unique `Insn.form()` of every translated instruction |

**Unsupported instructions:** `semantics.emit` raises `Unsupported` for a non-control instruction.
- Normally, collect all of them into one `X86rcError`, one line per distinct form with its first address: `0x<addr>: unsupported <form>: <text>`.
- With `allow_unsupported`, emit `rc_fault(0x<addr>ull, "unsupported instruction");` instead.

**Emitter:** the `RegionEmitter` class implements `ir.Emitter`.
- Locals: GPRs use their R64 names, xmm registers `x<n>_lo`/`x<n>_hi`, flags `cf pf zf sf of`, temporaries `t<n>`.
- It records the used and written sets that drive the syncs.
- `get`/`put` follow the ir.py docstrings exactly. Memory access goes through `rc_ldN`/`rc_stN` on `addr()`.

**Control flow:** an instruction is control flow when its mnemonic is `call`, `jmp`, `ret` or starts with `j`. Everything else goes to `semantics.emit`. A `jXX` condition is `semantics.cond(mnem[1:], e)`.

**Generated code shapes** (`RUN` is `rc_run` in a yielding region and `rc_run_ny` otherwise; `SYNC_OUT` stores the written registers, xmm halves and flags into `RC_CPU`; `SYNC_IN` loads the used ones; N = next address, A = this instruction):
```c
/* abilities_step (abilities) */
uint64_t r_402711(uint64_t entry)
{
    uint64_t rax, rbx, rsp;  uint64_t x0_lo, x0_hi;  uint8_t cf, zf;   /* used set only */
    RC_TRACE_ENTRY(entry);
    SYNC_IN
    switch (entry) {                       /* omitted when the region has a single entry */
    case 0x402711ull: goto L_402711;
    case 0x402790ull: goto L_402790;
    default: rc_bad_target(entry);
    }
L_402711:;  /* 402711: push rbp */
    ...
}
```

| Instruction | C |
|---|---|
| direct `call` to region S | `rsp -= 8; rc_st64(rsp, N); SYNC_OUT RUN(r_S(T)); if (RC_CPU->ret != N) rc_bad_ret(A, N, RC_CPU->ret); SYNC_IN` |
| `call` PLT stub | `SYNC_OUT b_NAME(); SYNC_IN` (no push: the bridges read stack arguments at `RC_CPU->r[RC_RSP] + 8*k`) |
| indirect `call r64/m64` | `{ uint64_t t = <target>; rsp -= 8; rc_st64(rsp, N); SYNC_OUT RUN(t); <ret check>; SYNC_IN }`, the target read **before** the push |
| `jmp`/`jXX` inside the region | `goto L_T;` / `if (cond) goto L_T;` |
| `jmp`/`jXX` to another region | `SYNC_OUT return T;` (inside `if (cond) { … }` for jXX) |
| `jmp`/`jXX` to a PLT stub (tail call; `0x419d75: jne <glRotatef@plt>` exists) | `SYNC_OUT b_NAME(); RC_CPU->ret = rc_ld64(RC_CPU->r[RC_RSP]); RC_CPU->r[RC_RSP] += 8; return 0;` |
| indirect `jmp r64/m64` | `{ uint64_t t = <target>; SYNC_OUT return t; }` |
| `ret` | `{ uint64_t t = rc_ld64(rsp); rsp += 8; SYNC_OUT RC_CPU->ret = t; return 0; }` |
| last instruction falls through | `SYNC_OUT return N;` |

- Every instruction gets the comment `/* <hex>: <text> */`. Labels are emitted only for `Region.labels`.
- The generated C must compile with `gcc -O2 -fwrapv -fno-strict-aliasing -Wall -Wno-unused-label -Wno-unused-variable -Wno-unused-but-set-variable -Wno-unused-function` without warnings.

**Self-check:**
- A throwaway script in `/tmp` builds a `Program` by hand. It needs a two-entry region, an intra-region loop, a cross-region jmp, a direct call, an indirect call, a PLT call, a PLT tail jmp, a jcc to PLT, a ret, and a fall-through into the next region, using only `mov`/`add`/`cmp` (which the throwaway can emit with its own stand-in `semantics`).
- It runs `generate` into `/tmp/cg`, then `gcc -fsyntax-only` with the flags above plus `-Itools/x86rc/runtime -I/tmp/cg` on every generated `.c`.
- `bridges.py` may not exist yet; patch it with a no-op in the throwaway, never in the repo.

**Done when:** that output compiles warning-free, and a reviewer can match each control-flow row of the table above in it.

### S3 Semantics: one instruction → C
**Owns:** `tools/x86rc/semantics.py`, `tools/x86rc/runtime/rc_ops.h` (replace the skeletons). **Reads:** `ir.py`, `rc.h`, Appendix A, Appendix B.
- `emit(insn, e)`: C for **every** non-control form of Appendix A. Any other form raises `Unsupported(insn)`. Implement `setXX`, `cmovXX` and `jXX` conditions for all 16 `CONDS`, because the insn test uses `seto`/`setp`/`sets`.
- `cond(cc, e)` → a C int expression over the flag locals.
- `rc_ops.h`: `static inline` helpers that generated code calls: parity, SSE min/max/compare/convert/round, `pcmpeqb`/`pmovmskb` on lo/hi halves, `rep` string loops, `bt*` on bit strings, 128-bit div (`unsigned __int128`), the x87 stack (`RC_CPU->st`, `ftop`), and atomic `xchg` (`__atomic_exchange_n` natively, a plain swap under `RC_WEB`).
  - The helpers may call `rc_fault`, `rc_syscall` and `rc_rdtsc` from rc.h, and `<math.h>`.
  - Prefix every helper with `rc_`.
- Exact behaviour: Appendix B.

**Self-check:**
- A `/tmp` minimal Emitter emits every form with representative operands, and `gcc -fsyntax-only` compiles the result.
- A `/tmp` C test compares the `rc_ops.h` helpers against GCC inline-asm executions of the real instructions on this CPU: minss/maxss with NaN and ±0, cvt* overflow, roundss modes, pmovmskb, bt with a negative register offset, x87 helpers within 1 float ulp after `fstp m32`.

**Done when:** every non-control form in Appendix A has an emitter, and the inline-asm comparison passes.

### S4 Instruction differential test
**Owns:** `tools/x86rc/tests/gen_insn.py`, `cmpdump.py`, `coverage.py`. **Reads:** Appendix A, Appendix B, the Makefile `rc-test` rule.

**`gen_insn.py --asm OUT.asm --meta OUT.meta`** writes a self-contained NASM program (`default rel`, `global main`).
- Each case is a function called from `main` (this exercises `call`/`ret`). A case:
  1. sets a flag precondition with `cmp`: P0 = `cmp` of equal values (ZF=PF=1, the rest 0); P1 = `cmp r32` of `0x7fffffff` with `0xffffffff` (CF=OF=SF=PF=1, ZF=0).
  2. saves `rsp`.
  3. loads 15 GPRs (not rsp) and the xmm registers it needs from per-case input data with RIP-relative `mov`/`movups`.
  4. points `rbx` at a 64-byte per-case memory buffer when the form has a memory operand (`[rel buf]`, `[rbx+8]`, `[rbx+rcx*4+8]`).
  5. runs the instruction under test.
  6. dumps the state.
- **Dump record:**
  - 16 GPR qwords, with rsp stored as rsp − saved rsp;
  - 8 flag bytes from `seto setb setz sets setp` (OF CF ZF SF PF), then 3 zero bytes;
  - 16 × 16 bytes of xmm;
  - 8 bytes x87 slot (`fstp dword`, then 4 zero bytes);
  - the 64-byte buffer.
- After the last case, `main` writes all records to fd 1 with `syscall` write and returns 0.
- `OUT.meta`: one JSON object per line: `{"case": i, "form": "...", "text": "...", "flags": <mask of defined flags, bit0 CF bit1 PF bit2 ZF bit3 SF bit4 OF>, "x87": bool}`. Undefined flags follow Appendix B.

**Coverage and inputs:**
- Every Appendix A form except `rdtsc` and `syscall`. Control-flow forms included: `call r64`/`call m64`/`jmp r64`/`jmp m64` through a small dq table, `jXX` taken and not taken under P0/P1, `push`/`pop`/`leave`/`ret`.
- Edge inputs: 0, 1, −1, min/max signed of each width, carry and overflow boundaries, shift counts 0/1/31/63 (r8/r16 only ≤ width), NaN/±Inf/±0/denormal/large values for SSE, x87 inputs within each function's domain.
- `rep movs`/`stos`/`cmps`/`scas` with rcx 0/1/7, overlapping and disjoint buffers.
- Exclusions: `bsf`/`bsr` with source 0, `div`/`idiv` by 0 or overflowing.

**`cmpdump.py --meta META A B`:** compares the records case by case.
- Exact, except flags outside `flags` and the x87 slot. With `x87` true, the slot is compared as float32 within 1 ulp.
- Prints `FAIL case N <form> (<text>): <field> native=… rc=…` per mismatch, then `insn: N cases, M mismatches`. Exits 1 when M > 0.

**`coverage.py GAME INSN`:** prints `missing <form>` for each line of GAME absent from INSN, ignoring `rdtsc` and `syscall`. Exits 1 if any form is missing.

**Self-check:**
- `make build/rc/insn/insn && ./build/rc/insn/insn > /tmp/a.bin`.
- `cmpdump.py` of `a.bin` against itself → 0 mismatches.
- A copy with one byte flipped in a defined flag of case 5 → exactly 1 FAIL naming case 5.
- `coverage.py` with a GAME list that contains `fake x,x` → `missing fake x,x`, exit 1.

**Done when:** those four results hold and the meta covers every Appendix A form except the two exemptions.

### S5 Runtime, bridges and builder
**Owns:** `tools/x86rc/bridges.py`, `tools/x86rc/build.py`, `tools/x86rc/runtime/rc_core.c`, `rc_callbacks.c`, `rc_native.c`. **Reads:** `rc.h`, `externs.py`, `web/externs.def`, `web/web_net.h`, the "Generated code shapes" table in S2.

**`bridges.generate(externs, out_dir)`** writes `bridges_native.c` and `bridges_web.c`. Each one:
- includes `rc.h` and no library header;
- declares a prototype for each called symbol (`native=`/`web=` resolved) with `externs.CTYPE`;
- defines `void b_<NAME>(void)` for **every** extern.

Bridge body:
- Integer-class parameters (all kinds except float/double) are taken from `r[RC_RDI, RC_RSI, RC_RDX, RC_RCX, RC_R8, RC_R9]`, then from stack slots `rc_ld64(RC_CPU->r[RC_RSP] + 8*k)`. Float-class parameters are taken from `x[0..7][0]`, then from the next stack slot. Use one shared stack counter.
- Casts per kind: `(int32_t)`, `(uint32_t)`, `(uint8_t)`, `(uint64_t)`, `(int64_t)`, `(size_t)`, `(intptr_t)`, `(void *)(uintptr_t)`, `rc_f32`, `rc_f64`, raw `uint64_t` for `code`.
- A `cb:K` parameter becomes `rc_cb_set(RC_CB_K, <first argument as void *>, guest)`. The bridge passes `rc_cb_host(RC_CB_K)` to the function and sets rax to the value `rc_cb_set` returned.
- Return values:
  - int, unsigned: `rax = (uint32_t)`;
  - u8: `(uint8_t)`;
  - u64, i64, size, ssize, ptr: the full 64 bits;
  - float: `x[0][0] = rc_bits32`, `x[0][1] = 0`;
  - double: `x[0][0] = rc_bits64`, `x[0][1] = 0`.
- Then call the `after` hook, if any.

**`build.py`**: `cc_main(argv)` for `--target native|web --gen DIR --out PATH [--trace]`.
- **Sources:** `DIR/sources.txt` and `DIR/bridges_<target>.c`, plus `tools/x86rc/runtime/rc_core.c` and `rc_callbacks.c`. Native adds `rc_native.c`. Web adds `web/web_main.c web/web_sys.c web/web_glfw.c web/web_audio.c web/web_threads.c web/web_gl.c web/web_net.c`.
- **Objects:** under `DIR/obj-<target>[-trace]/`. An object is rebuilt when it is missing or older than its source, `rc.h`, `rc_ops.h`, `DIR/rc_layout.h`, `DIR/regions.h` or (web) `web/*.h`. Compiles run in parallel (`ThreadPoolExecutor(os.cpu_count())`). A failed compile prints its command and stderr; the build continues and exits 1 at the end.
- **Native:**
  - generated code: `gcc -O2 -fwrapv -fno-strict-aliasing -Wall -Wno-unused-label -Wno-unused-variable -Wno-unused-but-set-variable -Wno-unused-function -I DIR -I tools/x86rc/runtime -c`;
  - runtime: the same with `-Wall -Wextra` only;
  - `--trace` adds `-DRC_TRACE`;
  - link: `gcc -pie -pthread -o PATH <objs> -lglfw -lGL -lpulse-simple -lm`.
- **Web:**
  - compile: `emcc -O2 -fwrapv -fno-strict-aliasing -DRC_WEB -I DIR -I tools/x86rc/runtime -I web -c`, plus the same warning flags;
  - link: `emcc -O2 <objs> -o PATH/index.html` with:
    `-sGLOBAL_BASE=<RC_GUEST_END> -sINITIAL_MEMORY=<round_up(RC_GUEST_END + 128 MiB, 64 KiB)> -sALLOW_MEMORY_GROWTH=1 -sSTACK_SIZE=16MB -sASYNCIFY=1 -sASYNCIFY_STACK_SIZE=1048576 -sUSE_GLFW=3 -sMIN_WEBGL_VERSION=2 -sMAX_WEBGL_VERSION=2 -sENVIRONMENT=web -sEXIT_RUNTIME=0 -sFORCE_FILESYSTEM=1 -sEXPORTED_RUNTIME_METHODS=FS,HEAPU8,HEAPF32 -lidbfs.js --pre-js web/pre.js --shell-file web/shell/index.html`;
  - `RC_GUEST_END` is parsed from `DIR/rc_layout.h`;
  - the output directory is created first.
- Print each phase's elapsed time.

**`rc_core.c`:**
- Defines `RC_TLS rc_cpu rc_cpu_tls;`.
- `rc_image_load`: memcpy of every section.
- `rc_call_guest(t)`: `sp = ((RC_CPU->r[RC_RSP] - 128) & ~15) - 8`, store `RC_SENTINEL` at `sp`, `RC_CPU->r[RC_RSP] = sp`, `rc_run(t)`, then `rc_bad_ret(t, RC_SENTINEL, RC_CPU->ret)` unless the ret matches.
- `rc_start`:
  1. zero `RC_CPU`;
  2. `r[RC_RSP] = RC_STACK_HI`;
  3. build `uint64_t` argv and envp arrays with `malloc` (this is needed on wasm32, where pointers are 32-bit);
  4. rdi = argc, rsi = argv, rdx = envp;
  5. `rc_call_guest(RC_MAIN)`;
  6. return `(int)(uint32_t)rax`.
- `rc_bad_*`, `rc_fault` and `rc_trace` format with `snprintf`, then call `rc_fatal`:
  - `x86rc: bad return at %#llx: expected %#llx, got %#llx`
  - `x86rc: no code at %#llx`
  - `x86rc: no non-yielding code at %#llx (yield analysis missed a path)`
  - `x86rc: %s at %#llx`
  - `rc_trace` writes `rc: %#llx` to stderr.

**`rc_callbacks.c`:**
- A 256-event ring of `{kind, window, int a, b, c, d, double x, y}`, and static host trampolines with GLFW's C signatures, using `void *` for the window: `key(w, key, scancode, action, mods)`, `char(w, unsigned)`, `scroll(w, double, double)`, `mouse(w, button, action, mods)`.
- Each trampoline appends to the ring. On overflow it drops the event and warns once on stderr.
- `rc_cb_drain` pops each event whose guest function is non-zero. For each one it saves `*RC_CPU`, sets the arguments, calls `rc_call_guest(fn)` and restores `*RC_CPU`. It stops after 1024 events per call. Argument registers:
  - key: rdi = window, esi = key, edx = scancode, ecx = action, r8d = mods;
  - char: rdi, esi;
  - scroll: rdi, xmm0, xmm1 (doubles);
  - mouse: rdi, esi = button, edx = action, ecx = mods.
  - 32-bit values are zero-extended.
- `rc_cb_push_key` uses the window stored with the key callback.

**`rc_native.c`:**
- `main(argc, argv, envp)`:
  1. `mmap(RC_IMAGE_LO, RC_GUEST_END - RC_IMAGE_LO, RW, MAP_PRIVATE|MAP_ANONYMOUS|MAP_FIXED_NOREPLACE|MAP_NORESERVE)`. On failure, `rc_fatal` with the range and `strerror`.
  2. `rc_image_load()`.
  3. Run `rc_start` on a 512 MiB `mmap`ped stack through `makecontext`/`swapcontext`. It stays on the main thread, which GLFW needs, while having room for large C frames.
  4. If `RC_STATS` is set in the environment, print `rc: guest stack used N bytes`: scan up from `RC_STACK_LO` for the lowest non-zero byte.
  5. Return the exit code.
- `rc_fatal`: stderr, then `abort()`.
- `rc_syscall`: an inline-asm `syscall` (rax = nr; rdi, rsi, rdx, r10, r8, r9; rcx and r11 clobbered). The raw result is returned.
- `rc_rdtsc`: `CLOCK_MONOTONIC` in ns.
- `rc_after_poll` calls `rc_cb_drain()`; `rc_after_swap` does nothing.
- `int rc_native_pthread_create(void *thr, void *attr, uint64_t start, void *arg)`:
  - creates a host pthread with a 256 MiB stack (`attr` is ignored; the game passes NULL);
  - the host thread zeroes its TLS `rc_cpu`, `mmap`s an 8 MiB guest stack, sets rsp to its top and rdi = arg, runs `rc_call_guest(start)`, and returns `(void *)rax`;
  - the host `pthread_t` is written to `thr` with `rc_st64`;
  - returns pthread_create's result.

**Self-check:**
- Generate the bridges into `build/selfcheck/s5/` (`/usr/bin/python3 -c "import sys; sys.path.insert(0,'tools/x86rc'); import externs, bridges; bridges.generate(externs.load('web/externs.def'), 'build/selfcheck/s5')"`). Write a `build/selfcheck/s5/rc_layout.h` with the values from this plan's "Measured facts".
- `gcc -c -Wall -Wextra -Itools/x86rc/runtime -Ibuild/selfcheck/s5` on `bridges_native.c`, `rc_core.c`, `rc_callbacks.c` and `rc_native.c`.
- Run `emcc -c -O2 -DRC_WEB -Itools/x86rc/runtime -Ibuild/selfcheck/s5` in `emscripten/emsdk:7.0.1` (the Makefile's DOCKER_EMSDK line) on `bridges_web.c`, `rc_core.c` and `rc_callbacks.c`.

**Done when:** all of these compile without warnings, and `bridges_native.c` contains 93 `b_` functions.

### S6 Web platform
**Owns:** `web/web_main.c`, `web/web_sys.c`, `web/web_glfw.c`, `web/web_audio.c`, `web/web_threads.c`, `web/pre.js`, `web/shell/index.html`. **Reads:** `rc.h`, `web/web_net.h`, `web/externs.def`, `win/win_sys.c` lines 1–78 (the syscall list and Linux struct offsets), `src/audio.asm` `audio_init`/`pa_ss`.

**`web_main.c`:**
- `int main(void)`:
  1. **Layout check:** `emscripten_stack_get_end()`, `(uintptr_t)&__heap_base` (`extern unsigned char __heap_base;`) and the address of a static `int` in this file must all be ≥ `RC_GUEST_END` (from `rc_layout.h`). Otherwise `rc_fatal("web: Emscripten memory overlaps the guest: …")` with the three addresses.
  2. `rc_image_load()`.
  3. argv = `assemblycraft --data-dir /persist` + every `arg` query parameter in order, read through an `EM_JS`. envp = `{NULL}`.
  4. `code = rc_start(...)`.
  5. `Module.acFsSyncNow()`, then `acGameExited(code)`.
- `rc_fatal(msg)`: `acFatal(msg)` in the page, then `abort()`.
- `rc_rdtsc()`: `emscripten_get_now() * 1e6`.
- `EM_ASYNC_JS(void, web_wait_frame, (), { await new Promise(r => requestAnimationFrame(() => r())); })`.
- `rc_after_swap()`:
  - if `innerWidth`/`innerHeight` differ from the last canvas size, `emscripten_set_canvas_size(innerWidth, innerHeight)`;
  - set `swapped = 1`;
  - `web_wait_frame()`.
- `rc_after_poll()`: `rc_cb_drain()`; if `!swapped`, `web_wait_frame()`; then `swapped = 0`.
- `EMSCRIPTEN_KEEPALIVE void web_inject_escape(void)`: `rc_cb_push_key(256, 0, 1, 0)` then `rc_cb_push_key(256, 0, 0, 0)` (GLFW_KEY_ESCAPE press and release).

**`web_sys.c`:** `rc_syscall` for the numbers in `win/win_sys.c`'s header table.
- **Files** go through Emscripten POSIX calls: read, write, open, close, stat, fstat, lseek, pread64, pwrite64, rename, mkdir, rmdir, unlink, getdents64.
- **Time and randomness:** time, clock_gettime (0 REALTIME = `emscripten_date_now`, 1 MONOTONIC = `emscripten_get_now`, others `-EINVAL`), getrandom (`getentropy` in chunks of 256 or fewer bytes).
- **Sockets** (41 socket, 42 connect, 44 sendto, 45 recvfrom, 49 bind, 51 getsockname, 54 setsockopt) go to `web_net_*`. `close` and fd-taking calls on a `web_net_is_fd` fd go to web_net too.
- mmap, munmap, sched_yield and any other number → `-38` (ENOSYS). Each unknown number is logged once.
- **Linux open flags in:** O_ACCMODE 3, O_CREAT 0x40, O_EXCL 0x80, O_TRUNC 0x200, O_APPEND 0x400, O_DIRECTORY 0x10000; O_NONBLOCK and O_CLOEXEC ignored.
- **Linux `struct stat` out** (144 bytes): mode u32 @24, size i64 @48, mtime sec @88 and nsec @96, atime @72/80, ctime @104/112, nlink @16; zero elsewhere.
- **Directories:** opened with O_DIRECTORY → `opendir`, held in fds 2000..2063.
- **`getdents64`:** writes `linux_dirent64` records (ino u64 @0, off i64 @8, reclen u16 @16, type u8 @18, NUL-terminated name @19, reclen rounded up to 8). An entry that does not fit is kept for the next call. If the first entry does not fit, the result is `-EINVAL`.
- **Errno:** Emscripten errno is mapped to Linux numbers: EPERM 1, ENOENT 2, EINTR 4, EIO 5, EBADF 9, EAGAIN 11, ENOMEM 12, EACCES 13, EFAULT 14, EBUSY 16, EEXIST 17, EXDEV 18, ENOTDIR 20, EISDIR 21, EINVAL 22, ENFILE 23, EMFILE 24, EFBIG 27, ENOSPC 28, ESPIPE 29, EROFS 30, ENAMETOOLONG 36, ENOSYS 38, ENOTEMPTY 39, ELOOP 40; anything else → EIO 5.
- **Persistence:** after write to fd ≥ 3, pwrite64, rename, unlink, mkdir, rmdir, and open with O_CREAT or O_TRUNC, call `EM_ASM(Module.acFsDirty())`.

**`web_glfw.c`:**
- `const char *web_glfwGetKeyName(int key, int scancode)`:
  - letters 65..90 → `"a".."z"`;
  - digits 48..57 → `"0".."9"`;
  - 39 `'`, 44 `,`, 45 `-`, 46 `.`, 47 `/`, 59 `;`, 61 `=`, 91 `[`, 92 `\`, 93 `]`, 96 `` ` ``;
  - keypad 320..329 → `"0".."9"`, 330 `.`, 331 `/`, 332 `*`, 333 `-`, 334 `+`, 336 `=`;
  - anything else NULL.
- `void web_glfwSetWindowMonitor(void *w, void *mon, int x, int y, int wd, int ht, int rate)`: when `mon` is non-NULL, `Module.canvas.requestFullscreen()`; otherwise `document.exitFullscreen()` if `document.fullscreenElement` is set.
- `void web_glfwSwapInterval(int i)`: does nothing (frames are paced by `requestAnimationFrame`).
- `void web_glfwSetInputMode(void *w, int mode, int value)`: calls `glfwSetInputMode`; when `mode == 0x33001`, sets `Module.acCursorDisabled = (value == 0x34003)`.

**`web_audio.c`:**
- `void *web_pa_simple_new(...)` (9 parameters as in externs.def):
  - reads the guest `pa_sample_spec`: format u32 @0 must be 3 (S16LE), rate u32 @4, channels u8 @8;
  - creates `Module.acAudio = {ctx: new AudioContext({sampleRate: rate}), next: 0, scheduled: 0, channels}`;
  - returns `(void *)1`.
  - On a wrong format or a missing AudioContext, it writes 1 to `*error` (if non-NULL) and returns NULL.
- `int web_pa_simple_write(void *h, const void *data, size_t bytes, int *error)`:
  - converts the interleaved s16 frames to an `AudioBuffer` (one float channel each);
  - `t = max(ctx.currentTime + 0.02, next)`;
  - if `t - ctx.currentTime > 0.25`, the chunk is dropped;
  - else it starts a buffer source at `t`, sets `next = t + frames/rate` and increments `scheduled`;
  - returns 0.
- `void web_pa_simple_free(void *h)`: closes the context.

**`web_threads.c`:**

| Function | Behaviour |
|---|---|
| `web_pthread_create(void*, void*, uint64_t, void*)` | returns 11 (Linux EAGAIN); `stream.asm` then generates inline |
| `web_pthread_join` | returns 3 |
| mutex lock/unlock, cond signal/broadcast | return 0 |
| `web_pthread_cond_wait` | `rc_fatal("web: pthread_cond_wait without threads")` |
| `web_usleep` | returns 0 at once; every wait loop that calls it also swaps or polls, which yields a frame |

**`pre.js`:**
- In `Module.preRun`: `FS.mkdir('/persist'); FS.mount(IDBFS, {}, '/persist'); addRunDependency('ac-idbfs'); FS.syncfs(true, …removeRunDependency)`.
- `Module.acFsDirty` throttles: at most one sync, scheduled 1 s after the first dirtying since the last sync.
- `Module.acFsSyncNow` serialises: while a sync is in flight, it remembers to run one more afterwards.
- Sync now on `pagehide`, and on `visibilitychange` to hidden.

**`shell/index.html`:**
- Uses `{{{ SCRIPT }}}`. Page in French, title `AssemblyCraft`.
- `canvas#canvas` fills the window, with `oncontextmenu` prevented.
- `#status` reads `Chargement…` and hides at `Module.onRuntimeInitialized`.
- The `#start` overlay reads `Cliquer pour jouer`. Its click hides it and resumes `Module.acAudio?.ctx`.
- A `#msg` box shows the following messages:

| Case | Message |
|---|---|
| `!window.WebAssembly` | `WebAssembly n'est pas disponible dans ce navigateur.` |
| `!canvas.getContext('webgl2')` | `Ce navigateur ne prend pas en charge WebGL 2.` |
| `window.acFatal(msg)` | `Erreur : ` + msg |
| `window.acGameExited(code)` | `AssemblyCraft s'est arrêté (code N). Rechargez la page pour rejouer.` |

- `Module` sets `canvas`, `print` → console.log, `printErr` → console.error, `onAbort` → `acFatal`.
- On `pointerlockchange`, when the pointer is unlocked and `Module.acCursorDisabled` is true, call `Module._web_inject_escape()`, so the game opens its pause menu, as Esc does natively.

**Self-check:**
- For each `.c`: `emcc -c -O2 -DRC_WEB -Itools/x86rc/runtime -Iweb -Ibuild/selfcheck/s6` (the Makefile's DOCKER_EMSDK line), with a `build/selfcheck/s6/rc_layout.h` holding this plan's measured values; no warnings.
- `node --check web/pre.js`, if `node` exists.

**Done when:** all compile warning-free and every message string above appears verbatim.

### S7 Web GL: fixed function over WebGL 2
**Owns:** `web/web_gl.c`, `web/ffp.h`, `web/tests/gltest.c`. **Reads:** `web/externs.def` (the 51 `ffp_` signatures: types per `externs.CTYPE`), `src/render.asm` lines 100–226 and 870–935, `src/light.asm` 125–145, Appendix C.
- `ffp.h` declares the 51 `ffp_gl*` functions with exactly the C types from `externs.CTYPE`.
- `web_gl.c` implements them over `<GLES3/gl3.h>`, with the state model and limits of Appendix C. Every enum or mode outside Appendix C calls `ffp_fail(fn, value)`, which prints `ffp: unsupported <fn> 0x<value>` to stderr and calls `abort()`.
- `gltest.c`:
  1. creates a 64×64 GLFW window;
  2. runs each Appendix C test case through the `ffp_` API;
  3. reads the result with `glReadPixels`;
  4. prints `gltest: ok NAME` or `gltest: FAIL NAME (got r,g,b,a want r,g,b,a)` per case, then `gltest: N passed, M failed`.
  The tolerance is ±2 per channel.

**Self-check:**
1. `make web-gltest`.
2. `/usr/bin/python3 -m http.server 8616 --bind 127.0.0.1 --directory build/web/gltest` (background).
3. Open `http://127.0.0.1:8616/` in headless Chromium (eval `browser`) and read the console.

**Done when:** the console shows `gltest: N passed, 0 failed`, with N ≥ 13 (Appendix C).

### S8 Web net: UDP sockets over a WebSocket
**Owns:** `web/web_net.c`. **Reads:** `web/web_net.h`, S9's wire format (below), `src/net.asm` `net_ep_open` and `net_local_ip` (lines 417–560).

- **`socket`:** requires domain 2 (else −97) and `type & 0xf` == 2 (else −93). It takes a free slot (else −24) and opens `new WebSocket(url)` with `binaryType='arraybuffer'`. url = query param `gate`, or else `wss://icesflow.com/acgate`.
- **`bind`:** records the port from the guest `sockaddr_in` (port u16 big-endian @2) and returns 0.
- **`connect`, `setsockopt`:** return 0.
- **`getsockname`:** writes `{family 2, port = the bound port, addr 0}`, writes `*lenp = 16` and returns 0. `net_local_ip` then falls back to loopback.
- **`sendto`:** builds the message = destination NADDR (addr 4 bytes @4 of the sockaddr, port 2 bytes @2, 2 zero bytes) + payload.
  - When the socket is connecting: queue up to 64 messages, return len.
  - When it is open: send, return len.
  - When it is closed: start a new WebSocket to the same url and return −101 (ENETUNREACH).
- **`recvfrom`:** pops one received message from the JS queue. An empty queue returns −11 (EAGAIN). A message shorter than 8 bytes is skipped.
  - The payload is copied, truncated to `len`, and the result is the copied length.
  - If `addr` is non-NULL, it is filled with `{2, port, ip, 0×8}` and `*alenp = 16`.
- **`close`:** closes the WebSocket with code 1000 and frees the slot.
- Sockets are always non-blocking, whatever the flags.

**Self-check:** `emcc -c -O2 -DRC_WEB -Iweb` compiles warning-free.

**Done when:** it compiles. Its live proof is Gate D.

### S9 acgate: UDP-over-WebSocket gateway (NASM, internet-facing)
**Owns:** `server/acgate.asm`, `server/acgate.service`. **Reads:** `server/acrelay.asm` (copy its structure: raw syscalls, no libc, selftest with injected clock and captured output, log style), `server/acrelay.service`, `src/common.inc` lines 1786–1831 (RV_* constants).

**Command line:**
- `acgate [--listen IP:PORT] [--relay IP:PORT] [--ports LO-HI]`. The defaults are `127.0.0.1:27601`, `93.127.163.226:27600` and `27650-27699`.
- `acgate --selftest` prints `ok NAME` or `FAIL NAME (check N)`, and exits 1 if any test failed.

**Event loop:** `poll` over the listener and each client's TCP and UDP fds, with a 1000 ms timeout and the CLOCK_MONOTONIC second as the clock.

**Clients** (at most `HI - LO + 1`, capped at 64), each with:
- a TCP fd and a UDP fd;
- an 8 KiB receive buffer and a 64 KiB transmit buffer;
- an allow-list of 16 endpoints (FIFO replacement);
- per-direction byte counters for the current second;
- the second of its last client frame.

**Handshake:**
- The HTTP/1.1 request must arrive within 10 s and fit in 4096 bytes. It must be `GET /acgate`, with `Upgrade: websocket` (case-insensitive), a `Sec-WebSocket-Key` and `Sec-WebSocket-Version: 13`. Otherwise: `HTTP/1.1 400 Bad Request` and close.
- Reply: `HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: <base64(sha1(key + 258EAFA5-E914-47DA-95CA-C5AB0DC85B11))>\r\n\r\n`.
- Then bind UDP `0.0.0.0:p` for the first free p in the range. If none is free, send close frame 1013 and close.

**Frames:**
- Client frames must be masked (else close 1002).
- Opcodes: 0x2 with FIN = a message; 0x8 → echo close and close; 0x9 → pong 0xA with the same payload; 0xA → ignore. Text, continuation or non-FIN frames → close 1003.
- A payload over 8 + 2048 → close 1009.
- Server frames are unmasked, `0x82` with the 7-bit, 126 or 127 length forms.

**Browser → UDP:**
- The message must be at least 8 bytes: destination NADDR (ip 4 bytes network order, port 2 network order, pad 2), then the datagram of at most 2048 bytes.
- Sent only when the destination is the relay or in the client's allow-list, and the outbound budget of 262144 B/s is not exceeded. Otherwise dropped.

**UDP → browser:**
- Any datagram, within the inbound budget of 262144 B/s, is framed as source NADDR + datagram. It is appended to the transmit buffer, or dropped if it does not fit.
- When the source is the relay and the datagram is an RV_PEER (length ≥ 36, u16 LE @0 = 0xAC52, u8 @2 = 1, u8 @3 = 4), learn `other_pub` (NADDR @12) **if its IP is public**.
- Not public: 0/8, 10/8, 100.64/10, 127/8, 169.254/16, 172.16/12, 192.168/16, ≥ 224/4.
- `other_lan` is never learned.

**Closing:** TCP EOF or error, a close frame, 60 s without a client frame, or a handshake timeout closes both fds. Use `MSG_NOSIGNAL` on sends.

**Log lines** (stdout):
- `acgate: listening A, relay R, ports LO-HI`
- `client N open port P`
- `client N close REASON`
- `client N refused: no free port`

**Selftests** (names exact):

| Test | Input → expected |
|---|---|
| `sha1_abc` | SHA-1 of `abc` = `a9993e364706816aba3e25717850c26c9cd0d89d` |
| `ws_accept_rfc6455` | key `dGhlIHNhbXBsZSBub25jZQ==` → `s3pPLMBiTxaQ9kYGzzhZRbK+xOo=` |
| `frame_decode_masked` | a masked short frame decodes |
| `frame_decode_len126` | the 126 length form decodes |
| `frame_reject_unmasked` | an unmasked frame is rejected |
| `frame_reject_oversize` | an oversize payload is rejected |
| `frame_encode_lengths` | 125, 126 and 65536 encode correctly |
| `http_upgrade_ok` | a valid upgrade is accepted |
| `http_missing_key_400` | a missing key gives 400 |
| `allow_relay_only` | only the relay is allowed by default |
| `allow_learns_public_peer` | a public RV_PEER endpoint is learned |
| `allow_ignores_private_peer` | a private RV_PEER endpoint is not learned |
| `rate_cap_drops_excess` | traffic over the cap is dropped |
| `idle_timeout_closes` | 60 s without a client frame closes |

**`acgate.service`:** the same as `acrelay.service`, with `ExecStart=/usr/local/bin/acgate`.

**Self-check:**
1. `make gate && ./build/acgate --selftest`.
2. Local round trip:
   - a `/tmp` Python UDP echo server on 127.0.0.1:39999;
   - `./build/acgate --relay 127.0.0.1:39999`;
   - a `/tmp` Python stdlib raw-socket WebSocket client: it performs the handshake and sends a masked binary frame `NADDR(127.0.0.1:39999) + b"ping"`;
   - it must receive `NADDR(127.0.0.1:39999) + b"ping"`.
   - A frame aimed at 127.0.0.1:40000 is not echoed.

**Done when:** every selftest is `ok` and the round trip passes.

## Gates (orchestrator)

### Gate A: translation correctness
1. `make && make test`: the summary line equals the one recorded in W0.2.
2. `make rc`: zero analysis problems, zero unsupported forms.
3. `make rc-native`: compiles. Generated code produces no warnings beyond the suppressed ones; runtime code produces none.
4. `make rc-test`:
   - `insn: N cases, 0 mismatches`;
   - `coverage.py` prints nothing;
   - `./build/rc/assemblycraft-rc --selftest` ends with a line identical to `./build/assemblycraft --selftest | tail -1`.
5. Record from `build/rc/gen/report.txt`: regions, entries, yielding regions. Record the result of `RC_STATS=1 ./build/rc/assemblycraft-rc --selftest | tail -1`.
6. Commit: `x86rc: static x86-64 to C recompiler; the recompiled native build passes the selftests`.

### Gate B: native recompiled game (omabox)
Follow the skills `omabox` and `assemblycraft-gdb-live-driver`. Start the box from `/home/octopusman`.
1. Use two fresh data directories, one per binary. Run `./build/assemblycraft --data-dir /tmp/acB1 --play gb --seed 42` and `./build/rc/assemblycraft-rc --data-dir /tmp/acB2 --play gb --seed 42`.
2. Wait for the world, then screenshot both. Terrain, HUD and colours must match by eye at the same spawn. The sky time may differ.
3. In the rc build:
   - walk with W for 2 s;
   - break a block (LMB) and place one (RMB);
   - open the inventory (E) and the pause menu (Esc);
   - Save and quit.
   Then start the rc build again with the same arguments: the edit must still be there.
4. Write down the FPS of both builds from their window titles.
5. Commit only if something had to be fixed: `x86rc: fixes from the native live check`.

### Gate C: web single-player
1. `make web-gltest`: the console shows `gltest: N passed, 0 failed` (S7 has already proved it; re-run it once on the integrated tree).
2. `make web`: record the wall time and the size of `index.wasm`.
3. Run `make web-serve` in the background. In headless Chromium (eval `browser`), open `http://127.0.0.1:8615/?arg=--selftest` and wait for `selftest:` in the console, allowing up to 10 min. Every `FAIL` name must be a test defined in `src/test_net.asm` or `src/test_netsync.asm` (`grep -o "^test_[a-z0-9_]*:" src/test_net.asm src/test_netsync.asm`).
4. Open `http://127.0.0.1:8615/?arg=--play&arg=webc&arg=--seed&arg=42` and click `#start`.
   - **Render:** the screenshot shows terrain and the HUD.
   - **Movement:** read the player position from `Module.HEAPF32[(0x4373490 >> 2) + 0..2]`. Re-read the address with `nm build/assemblycraft | grep ' player$'`, because it moves with every BSS change. Hold W for 1.5 s; x or z must change.
   - **Audio:** `Module.acAudio.ctx.state === 'running'` and `Module.acAudio.scheduled > 0`.
   - **Persistence:** break a block, Esc, Save and quit. Reload with the same URL, so the world reloads from IDBFS: the gap must still be there in a screenshot. `FS.readdir('/persist/worlds')` must contain `webc`.
5. FPS: start `chromium --new-window http://127.0.0.1:8615/?arg=--play&arg=webc` inside omabox, which has the GPU, and read the FPS from `document.title`. The gate requires at least 30 FPS at spawn.
6. Commit: `web: WebAssembly build (make web) with WebGL 2 fixed-function layer, Web Audio, IDBFS saves`.

### Gate D: browser multiplayer through acgate
1. Spawn a `reviewer` agent, read-only, on `server/acgate.asm`. It checks buffer bounds, length parsing, the allow-list and the rate limits. S9 fixes its findings, and `./build/acgate --selftest` is re-run.
2. **Deploy acgate.** SSH: `ssh -i /home/octopusman/hostinger_agent_ssh/priv_host_ssh -o BatchMode=yes root@93.127.163.226`.
   1. `scp` `build/acgate` → `/usr/local/bin/acgate.new` and `server/acgate.service` → `/etc/systemd/system/`.
   2. `install -m 755 /usr/local/bin/acgate.new /usr/local/bin/acgate && rm /usr/local/bin/acgate.new && systemctl daemon-reload && systemctl enable --now acgate && systemctl is-active acgate`.
   3. Record the current status codes: `curl -s -o /dev/null -w '%{http_code}' https://icesflow.com/` and the same for `https://qeyas.icesflow.com/`.
   4. `cp /etc/caddy/Caddyfile /etc/caddy/Caddyfile.bak.acgate`. In the `icesflow.com {` block, insert as its first lines:
      ```
          handle /acgate {
              reverse_proxy 127.0.0.1:27601
          }
      ```
      Then `caddy validate --config /etc/caddy/Caddyfile && systemctl reload caddy`.
   5. Both status codes must be unchanged.
   6. `curl -si --http1.1 -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' https://icesflow.com/acgate --max-time 5 | head -5` must show `101` and `Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=`.
   - Rollback on any failure: `cp /etc/caddy/Caddyfile.bak.acgate /etc/caddy/Caddyfile && systemctl reload caddy`.
3. **Native host, browser guest:**
   - In omabox: `./build/assemblycraft --data-dir /tmp/acD1 --play gd --seed 7 --host --name nat`. Its log prints `room <CODE>`.
   - Browser: `http://127.0.0.1:8615/?arg=--join&arg=<CODE>&arg=--name&arg=web`.
   - Each side sees the other's avatar (screenshots). A block broken by the guest disappears on the host.
   - On the VPS, `journalctl -u acgate -n 20` shows `client N open`.
4. **Browser host, native guest:** `?arg=--play&arg=gd2&arg=--seed&arg=7&arg=--host&arg=--name&arg=web`. The page console prints `room <CODE>`; the native guest joins with `--join <CODE>`. Same checks.
5. **Browser and browser:** two tabs, a host and a guest. Same checks.
6. Commit: `acgate: UDP over WebSocket gateway for browser players; web sockets over it`.

### Gate E: deploy to baazcool.fr
1. `/usr/bin/python3 ~/.agents/skills/ftp-deploy/scripts/ftp_ops.py list --project /run/media/octopusman/Games/Experiences/baazcool.fr --remote /`: confirm the docroot.
2. `/usr/bin/python3 ~/.agents/skills/ftp-deploy/scripts/ftp_ops.py upload --project /run/media/octopusman/Games/Experiences/baazcool.fr --local "$PWD/build/web/dist" --remote /assemblycraft`. Upload only that directory, never a whole-project upload.
3. Checks:
   - `curl -sI https://baazcool.fr/assemblycraft/index.wasm` → 200; note the Content-Type.
   - `curl -s https://baazcool.fr/assemblycraft/index.html | md5sum` equals `md5sum build/web/dist/index.html`.
4. Chromium: open `https://baazcool.fr/assemblycraft/?arg=--play&arg=live&arg=--seed&arg=42`. It renders and moves (the Gate C step 4 checks). Then repeat Gate D step 3 against this page.

## Failure routing

| Symptom | Fix owner |
|---|---|
| `make rc` decode, relocation, region or extern errors | S1 |
| `unsupported <form>` lines | S3 |
| C compile error in `m_*.c`, `dispatch.c` or `image.c` | S2 (syntax, syncs, labels) or S3 (helper or emitted expression): the `/* addr: insn */` comment above the line tells which |
| `insn` mismatch on a data instruction | S3 |
| `insn` mismatch on call/jmp/ret/jXX/push sequences | S2 |
| `coverage.py` missing forms | S4 |
| bridges, linking, guest mapping, callbacks, `rc_start` | S5 |
| rc selftest FAIL | orchestrator triage (below), then the owner of the culprit |
| web file I/O, saves, audio, the page shell, argv, the frame loop | S6 |
| wrong rendering on the web, `ffp: unsupported` | S7 |
| browser socket behaviour | S8 |
| gateway behaviour, the reviewer's findings | S9 |

**Selftest triage technique:**
1. Rebuild with `/usr/bin/python3 tools/x86rc/x86rc.py cc --target native --gen build/rc/gen --out build/rc/assemblycraft-rc-trace --trace` and run the failing selftest binary with stderr captured; the last region entries before the failure locate it.
2. Run `gdb build/rc/assemblycraft-rc` and then `add-symbol-file build/assemblycraft -o 0`. Guest data then reads by name (`x/4f &player`), because the guest addresses equal the original's.
3. Compare with the same memory in `gdb build/assemblycraft` at the same test.

## Critical files and anchors

- `src/stream.asm` `stream_thread_start` (about line 258): the inline fallback when `pthread_create` fails. The web build relies on it.
- `src/render.asm` lines 100–226 (texenv/COMBINE setup, unit-1 texture matrix) and 870–935 (chunk draw: GL_SHORT arrays from VBOs, `glDrawArrays(GL_QUADS, first, count)`): the GL subset that Appendix C must cover.
- `win/win_sys.c` lines 1–78: the authoritative list of syscall numbers, their call sites, and the Linux struct offsets the game reads.
- `server/acrelay.asm` lines 1–36: the RV wire format that acgate parses (RV_PEER layout), and the selftest and log conventions S9 copies.
- `src/netsync.asm` lines 3318–3330: the `room <CODE>` log line that Gate D reads.

## Verification (end to end)

| Proof | Command | Expected |
|---|---|---|
| Original unaffected | `make && make test` | same summary line as before W0 |
| Translation per instruction | `make rc-test` (part 1) | `insn: N cases, 0 mismatches`, no missing forms |
| Translation of the whole game | `make rc-test` (part 2) | rc `--selftest` summary identical to the original's |
| Native recompiled game | Gate B | same world from the same seed, edits persist |
| GL layer | `make web-gltest` + Chromium | `gltest: N passed, 0 failed` |
| Wasm semantics | `?arg=--selftest` | FAIL only in the net test files |
| Web play | Gate C step 4 | renders, moves, audio running, the edit survives a reload |
| Gateway | `./build/acgate --selftest`, curl upgrade | all ok, `101` and the RFC accept key |
| Multiplayer | Gate D steps 3–5 | avatars and block edits visible both ways |
| Live site | Gate E | page plays from baazcool.fr, joins a native host |

## Assumptions and contingencies

- **Measured facts** (2026-11-27, re-measure if the BSS changed):
  - `.bss` ends at `0x1ee9f428`, so `RC_STACK_LO` `0x1eea0000`, `RC_STACK_HI` `0x1f6a0000`, `RC_GUEST_END` `0x20000000` (512 MiB), `INITIAL_MEMORY` 640 MiB.
  - Game text runs from `0x402700` to `0x49e064` (crt below it).
  - `player` is at `0x4373490`, and `player` is a `BODY` (`.x .y .z` at +0/+4/+8).
- **Emscripten flag spelling:** if 7.0.1 rejects `-sSTACK_SIZE=16MB`, use `16777216`. If the `-O2` link with ASYNCIFY runs out of memory or takes more than 30 min, link with `-O1` and keep `-O2` compiles.
- **Browser stack:** if the browser throws `RangeError: Maximum call stack size exceeded`, take the guest stack depth from `RC_STATS` and the trace build. Report the recursion to the user and open a GitHub issue (`need-triage`, `ready-for-human`); a fix needs an assembly change, which is outside this plan.
- **FPS:** if Gate C step 5 measures under 30 FPS, rebuild once with `-O3` compiles. If it is still under 30, record the numbers, open a GitHub issue, and continue to Gate D.
- **UDP firewall:** if Gate D's joins time out while `client N open` is logged and `ss -ulpn` shows the 2765x port, the Hostinger panel firewall is blocking UDP. Ask the user to add an inbound UDP 27650–27699 rule in hPanel, then retry.
- **`.wasm` MIME type:** if o2switch serves `.wasm` with a non-`application/wasm` type, Emscripten's loader falls back to ArrayBuffer instantiation by itself. Only a failed page load is a blocker, and its fix is a `.htaccess` in `/assemblycraft/` with `AddType application/wasm .wasm`.
- **Floating point:** x87 values are doubles, not 80-bit. NaN sign and payload on wasm may differ from x86. Both are accepted: the selftests and Gate B judge them.
- **Hosting:** the user chose `baazcool.fr/assemblycraft/` and `wss://icesflow.com/acgate`. Adding a link card to the baazcool.fr hub page is not part of this plan.

## Appendix A: instruction forms of the game (`objdump` of `build/assemblycraft`, game text, 2026-11-27)
`-` means no operands; `rel` a direct branch target; `x` an xmm register; `st` an x87 register; `m` without a width = lea. The control-flow rows (`call`, `jmp`, `jXX`, `ret`) are codegen's; S3 covers all the others.
```
adc: r32,i
add: m32,i m32,r32 m64,i m64,r64 m8,r8 r32,i r32,m32 r32,r32 r64,i r64,m64 r64,r64 r8,i
addsd: x,m64 x,x            addss: x,m32 x,x
and: m16,i m32,i m32,r32 m8,i r32,i r32,m32 r32,r32 r8,i r8,m8 r8,r8
andnps: x,x   andpd: x,m128   andps: x,m128 x,x
bsf: r32,r32  bsr: r32,r32
bt: m32,i m32,r32 m64,r64 r32,i r32,r32 r64,r64
btr: m32,i m32,r32 r32,r32
bts: m16,r16 m32,i m32,r32 m64,r64 r32,i r32,r32 r64,r64
call: m64 r64 rel
cdq: -
cmova cmovae cmovb cmove cmovne: r32,r32 r64,r64
cmovg: r32,m32 r32,r32      cmovl: r32,m32 r32,r32 r64,r64      cmovle cmovns cmovs: r32,r32
cmp: m16,i m16,r16 m32,i m32,r32 m64,i m64,r64 m8,i m8,r8 r16,m16 r32,i r32,m32 r32,r32 r64,i r64,m64 r64,r64 r8,i r8,m8 r8,r8 r8h,i
cmpltss: x,x   cmpunordss: x,x
comisd: x,m64 x,x   comiss: x,m32 x,x   ucomiss: x,m32 x,x
cvtsd2si: r32,x   cvtsd2ss: x,x
cvtsi2sd: x,m32 x,r32 x,r64   cvtsi2ss: x,m32 x,r32 x,r64
cvtss2sd: x,m32 x,x   cvtss2si: r32,x r64,x
cvttsd2si: r32,x r64,x   cvttss2si: r32,m32 r32,x
dec: m16 m32 m8 r32 r64     inc: m16 m32 m8 r32 r64 r8 r8h
div: m32 r32 r64            idiv: m32 r32
divsd: x,x   divss: x,m32 x,x
f2xm1: -  faddp: st,st  fld: m32 st  fld1: -  fmul: m64  fpatan: -  frndint: -  fscale: -  fsincos: -
fstp: m32 st  fsub: st,st  fxch: st
imul: r32,m32 r32,m32,i r32,r32 r32,r32,i r64,r64 r64,r64,i
ja jae jb jbe je jg jge jl jle jne jns jp js: rel
jmp: m64 r64 rel
lea: r32,m r64,m
leave: -
maxsd: x,x   maxss: x,m32 x,x   minsd: x,m64   minss: x,m32 x,x
mov: m16,i m16,r16 m32,i m32,r32 m64,i m64,r64 m8,i m8,r8 r16,m16 r32,i r32,m32 r32,r32 r64,i r64,m64 r64,r64 r8,i r8,m8
movabs: r64,i
movapd: x,x   movaps: x,x   movd: r32,x x,r32   movdqa: x,m128   movdqu: m128,x x,m128
movsd: m64,x x,m64 x,x   movss: m32,x x,m32 x,x   movups: m128,x x,m128
movsx: r32,m16 r32,m8 r32,r16   movsxd: r64,r32
movzx: r32,m16 r32,m8 r32,r16 r32,r8 r32,r8h
mulsd: x,m64 x,x   mulss: x,m32 x,x
neg: r32 r64   not: r32
nop: - m16 m32
or: m32,i m32,r32 m8,i m8,r8 r32,i r32,m32 r32,r32 r64,m64 r64,r64 r8,i r8,m8 r8,r8
pcmpeqb: x,m128 x,x   pmovmskb: r32,x   pxor: x,x
pop: r64   push: m64 r64
rdtsc: -
rep movs: m32,m32 m64,m64 m8,m8   rep stos: m32,r32 m64,r64 m8,r8
repz cmps: m32,m32 m64,m64 m8,m8   repz scas: r32,m32 r64,m64
ret: -
rol: r16,i
roundsd: x,x,i   roundss: x,m32,i x,x,i
sar: r32,i r32,r8
seta setae setb setbe sete setg setge setl setle setne setnp: r8
shl: m32,i r32,i r32,r8 r64,i r64,r8   shr: r32,i r32,r8 r64,i
sqrtss: x,x
sub: m32,i m32,r32 m8,r8 r32,i r32,m32 r32,r32 r64,i r64,m64 r64,r64 r8,i r8,m8
subsd: x,m64 x,x   subss: x,m32 x,x
syscall: -
test: m16,i m32,i m32,r32 m8,i r32,i r32,r32 r64,r64 r8,i r8,r8
xchg: m32,r32 r16,r16 r32,r32 r64,r64
xor: m32,i m32,r32 r32,i r32,m32 r32,r32   xorpd: x,x   xorps: x,x
```

## Appendix B: x86 semantics that S3 implements and S4 tests

**Flags** (`D` defined, `U` undefined: S3 leaves the flag unchanged, S4 masks it; `-` unaffected):

| Instructions | CF | PF | ZF | SF | OF |
|---|---|---|---|---|---|
| add adc sub cmp neg, `cmps`/`scas` | D | D | D | D | D |
| inc dec | - | D | D | D | D |
| and or xor test | 0 | D | D | D | 0 |
| shl shr sar, masked count ≥ 1 | D (last bit out) | D | D | D | D for count 1 (shl: MSB(res)^CF, shr: MSB(orig), sar: 0), U otherwise |
| shl shr sar, masked count 0 | - | - | - | - | - |
| rol r16 (count & 31, then mod 16 for the rotation) | LSB(res) if count ≠ 0 | - | - | - | D for count 1 (MSB(res)^CF), U otherwise |
| imul (all forms) | overflow | U | U | U | = CF |
| div idiv | U | U | U | U | U |
| bt bts btr | bit tested | U | - | U | U |
| bsf bsr | U | U | src == 0 | U | U |
| comiss ucomiss comisd | lt or unordered | unordered | eq or unordered | 0 | 0 |
| everything else (mov, lea, setXX, cmovXX, SSE, x87, push/pop, xchg, not, rep movs/stos, cdq, rdtsc, syscall) | - | - | - | - | - |

**Integer:**
- A 32-bit destination write zero-extends into the 64-bit register. **`cmovXX r32` zero-extends even when the condition is false.** 8- and 16-bit writes merge.
- Shift counts are masked with `& 31`, or `& 63` for 64-bit operands.
- `lea r32` truncates the address to 32 bits.
- 3-operand `imul` truncates.
- `div`/`idiv` use edx:eax (or rdx:rax for `div r64`, through `unsigned __int128`). A zero divisor or a quotient overflow → `rc_fault(addr, "divide error")`.
- `bt*` with a register offset and a memory operand treat the operand as a bit string. The effective unit is `addr + (width/8) * (signed offset >> log2(width))`, and the bit is `offset & (width-1)`. With an immediate or a register operand, the offset is masked to the width.
- `bsf`/`bsr`: source 0 → destination unchanged.
- `xchg` with memory is atomic natively. `xchg ax,ax` is a nop.
- `cdq`: edx = all ones when eax's sign bit is set, else zero.
- `leave`: rsp = rbp, then pop rbp. `push m64` reads its operand before rsp is decremented; `pop r64` loads, then adds 8.
- `rdtsc`: `t = rc_rdtsc()`, eax = low half, edx = high half, both zero-extended.
- `syscall`: `rax = rc_syscall(rax, rdi, rsi, rdx, r10, r8, r9)`. rcx and r11 are unchanged.

**String operations** (DF is always 0; `std` does not occur):
- `rep movs`/`stos` run rcx iterations forward and advance rsi/rdi. `movs` copies byte by byte forward when the destination overlaps the source ahead of it; otherwise it may use memcpy.
- `repz cmps`/`scas` stop when rcx reaches 0 or ZF = 0, and keep the flags of the last compare. With rcx = 0 at the start, the flags are unchanged.

**SSE** (only the low lane computes; destination bits above it are preserved unless stated):
- `movss`/`movsd` from memory zero the rest of the register. `movd x,r32` zeroes bits 32..127.
- `minss a,b` = `a < b ? a : b`; `maxss a,b` = `a > b ? a : b`. A NaN or equal zeros yield `b`. The sd forms work the same way.
- `cmpltss` → all ones if a < b, else 0 (0 on NaN). `cmpunordss` → all ones if either value is NaN.
- `cvttss2si`/`cvttsd2si` truncate; `cvtss2si`/`cvtsd2si` round to nearest even. NaN or out of range → `0x80000000` (r32) or `0x8000000000000000` (r64).
- `cvtsi2ss`/`cvtsi2sd`: signed integer to float or double, rounded to nearest.
- `roundss`/`roundsd` immediate: if bit 2 = 1, nearest even; otherwise bits 1:0 choose 0 nearest even, 1 floor, 2 ceil, 3 trunc. Bit 3 is ignored.
- `pcmpeqb`: 0xff or 0x00 per byte. `pmovmskb r32`: the 16 byte sign bits, zero-extended.
- The logic forms act on all 128 bits.

**x87:**
- The stack is held as doubles: `fld m32` pushes; `fld st(i)` pushes a copy; `fld1`; `fstp m32` stores as float and pops; `fstp st(i)` copies ST0 to ST(i) and pops; `fxch st(i)`.
- `faddp st(i),st`: ST(i) += ST0, then pop. `fsub st,st(i)`: ST0 −= ST(i). `fmul m64`: ST0 *= the double.
- `fsincos`: ST0 = sin, then push cos. `fpatan`: ST1 = atan2(ST1, ST0), then pop.
- `f2xm1` = `exp2(x) - 1`; `fscale` = `ldexp(ST0, (int)trunc(ST1))`; `frndint` = `nearbyint`.

## Appendix C: fixed-function GL subset of `web_gl.c`

**State:**
- Stacks: modelview (depth 32), projection (4), and a texture stack per unit (4) for units 0 and 1.
- `glMatrixMode` takes `GL_MODELVIEW`, `GL_PROJECTION` or `GL_TEXTURE`. `GL_TEXTURE` targets the active unit's texture stack.
- Current color, initially (1,1,1,1). Current texcoord for unit 0 (`glTexCoord2i`) and unit 1 (`glMultiTexCoord2f(GL_TEXTURE1,…)`), both initially (0,0).
- Server active unit (`glActiveTexture`) and client active unit (`glClientActiveTexture`), both 0 or 1.
- **Enables:**
  - `GL_TEXTURE_2D` per unit, `GL_ALPHA_TEST` and `GL_FOG` are shader uniforms;
  - `GL_CULL_FACE`, `GL_BLEND`, `GL_DEPTH_TEST` and `GL_SCISSOR_TEST` pass to WebGL;
  - client states: `GL_VERTEX_ARRAY`, `GL_COLOR_ARRAY`, and `GL_TEXTURE_COORD_ARRAY` per client unit.
- **Arrays:** the `glVertexPointer`/`glTexCoordPointer`/`glColorPointer` calls record size, type (`GL_SHORT`, `GL_FLOAT`, `GL_UNSIGNED_BYTE`), stride, pointer or offset, and the `GL_ARRAY_BUFFER` bound at call time.
  - Shorts and floats are unnormalized; ubyte colours are normalized.
  - When the buffer bound at call time was 0, the draw uploads the used range from guest memory to a streaming VBO.
- **Texenv** (`glTexEnvi(GL_TEXTURE_ENV, …)`) per unit:
  - `GL_TEXTURE_ENV_MODE` is `GL_MODULATE` (default) or `GL_REPLACE`, or `GL_COMBINE` with exactly: COMBINE_RGB = MODULATE, SOURCE0_RGB = PREVIOUS, SOURCE1_RGB = TEXTURE, OPERAND0_RGB = OPERAND1_RGB = SRC_COLOR, COMBINE_ALPHA = REPLACE, SOURCE0_ALPHA = PREVIOUS, OPERAND0_ALPHA = SRC_ALPHA.
  - That is: rgb = previous × texture, alpha = previous.
  - Any other combination fails at draw time.
- `glAlphaFunc(GL_GREATER, ref)` only.
- **Fog:** `glFogi(GL_FOG_MODE, GL_LINEAR)` only; `glFogf(GL_FOG_START/GL_FOG_END)`; `glFogfv(GL_FOG_COLOR)`. The factor is `clamp((end − d)/(end − start), 0, 1)` with d = |eye-space z|; rgb = mix(fogColor, rgb, f).
- `glGetFloatv(GL_CURRENT_COLOR)` only. `glIsEnabled` for the enables above (`GL_TEXTURE_2D` of the active unit).
- **Pass-through to WebGL 2:** textures (`glGenTextures`, `glBindTexture` on the active unit, `glTexImage2D` RGBA/UNSIGNED_BYTE, `glTexParameteri` filters and wraps, `glPixelStorei(GL_UNPACK_ALIGNMENT)`), buffers (`glGenBuffers`, `glBindBuffer(GL_ARRAY_BUFFER)`, `glBufferData`, size 0 allowed), and `glViewport`, `glScissor`, `glClear`, `glClearColor`, `glBlendFunc`, `glDepthMask`, `glLineWidth`.
- **Primitives:**
  - `glBegin`/`glEnd` with `GL_QUADS` or `GL_LINES`; `glDrawArrays` with `GL_QUADS`, `GL_LINES` or `GL_TRIANGLES`.
  - Quads become triangles through a shared `GL_UNSIGNED_INT` index buffer `[4q, 4q+1, 4q+2, 4q, 4q+2, 4q+3]`, grown on demand.
  - For `glDrawArrays(mode, first, count)`, offset each attribute pointer by `first × stride`.
  - Immediate mode buffers vertices C-side {xyz, current colour, tc0, tc1}, and draws once at `glEnd`.
- **Shader:** one GLSL ES 3.00 program with uniforms. In order:
  1. colour = vertex colour (array or current);
  2. if unit 0 is enabled, apply its env to `texture(t0, (texmat0 · (tc0,0,1)).xy)`;
  3. if unit 1 is enabled, apply its env to `texture(t1, (texmat1 · (tc1,0,1)).xy)`; a size-1 texcoord array gets t = 0;
  4. alpha test (discard unless a > ref);
  5. fog.

**gltest cases** (64×64, expected pixel values ±2):
1. `clear`
2. `immediate_quad_color4ub`
3. `texture_modulate_unit0`
4. `lightmap_combine_unit1`: the exact TEXENV sequence and texture matrix of `src/render.asm` lines 187–226, with `glMultiTexCoord2f`
5. `vbo_short_arrays_quads_first`: VBO with GL_SHORT xyz, GL_SHORT tc0, a size-1 GL_SHORT tc1 and ubyte colours; `glDrawArrays(GL_QUADS, 4, 4)`
6. `fog_linear_mid`
7. `alpha_test_greater`
8. `blend_src_alpha`
9. `blend_one_minus_dst_color`
10. `matrix_push_pop_rotate`
11. `get_current_color_and_is_enabled`
12. `lines`
13. `scissor`
14. `depth_test_and_mask`
