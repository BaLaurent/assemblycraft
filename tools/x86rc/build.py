"""build.py - `x86rc cc`: compile the generated C and link the recompiled game (S5).

    x86rc.py cc --target native|web --gen DIR --out PATH [--trace] [--jobs N]

DIR is what `x86rc gen` wrote (sources.txt, bridges_<target>.c, rc_layout.h, regions.h, ...). The native target links the
executable PATH with gcc. The web target runs emcc and writes PATH/index.html, index.js and index.wasm; `make web` runs
this inside the emsdk container, which has python3 and emcc but no binutils, so this file uses the standard library only.

Objects live in DIR/obj-<target>[-trace]/. An object is rebuilt when it is missing, older than its source or than one of
the headers every unit includes (rc.h, rc_ops.h, DIR/rc_layout.h, DIR/regions.h and, for the web, web/*.h), or when the
command that built it changed (obj.o.cmd, written only after a successful compile). The warnings of a compile are kept
in obj.o.log and shown again on every run while the object is up to date. The link is skipped while its output is newer
than every object and its command is unchanged.
"""
from __future__ import annotations

import argparse
import glob
import os
import re
import shlex
import shutil
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor, as_completed
from dataclasses import dataclass

HERE = os.path.dirname(os.path.abspath(__file__))
RUNTIME = os.path.join(HERE, "runtime")
WEB = os.path.join(os.path.dirname(os.path.dirname(HERE)), "web")

BASE_FLAGS = ["-O2", "-fwrapv", "-fno-strict-aliasing"]
GEN_WARN = ("-Wall", "-Wno-unused-label", "-Wno-unused-variable", "-Wno-unused-but-set-variable",
            "-Wno-unused-function")
RT_WARN = ("-Wall", "-Wextra")
RUNTIME_SOURCES = ("rc_core.c", "rc_callbacks.c")
NATIVE_SOURCES = ("rc_native.c",)
WEB_SOURCES = ("web_main.c", "web_sys.c", "web_glfw.c", "web_audio.c", "web_threads.c", "web_gl.c", "web_net.c")
NATIVE_LIBS = ("-lglfw", "-lGL", "-lpulse-simple", "-lm")
WEB_HEAP_HEADROOM = 128 << 20      # Emscripten's own memory above the guest at start-up
WASM_PAGE = 64 << 10


class BuildError(Exception):
    def __init__(self, *lines: str):
        super().__init__("; ".join(lines))
        self.lines = lines


@dataclass(frozen=True)
class Unit:
    src: str
    obj: str
    warn: tuple[str, ...]


def rel(path: str) -> str:
    r = os.path.relpath(path)
    return path if r.startswith("..") else r


def say(msg: str) -> None:
    print(f"x86rc cc: {msg}", flush=True)


def read_layout(path: str) -> dict[str, int]:
    """The `#define RC_NAME 0x...ull` lines of rc_layout.h."""
    with open(path, encoding="utf-8") as f:
        text = f.read()
    pat = r"^[ \t]*#[ \t]*define[ \t]+(RC_\w+)[ \t]+(0[xX][0-9a-fA-F]+|[0-9]+)[uUlL]*[ \t]*$"
    return {m.group(1): int(m.group(2), 0) for m in re.finditer(pat, text, re.M)}


def web_link_flags(guest_end: int, pre_js: str, shell: str) -> list[str]:
    """The emcc link settings. GLOBAL_BASE and INITIAL_MEMORY are decimal: emcc rejects hexadecimal byte sizes."""
    initial = (guest_end + WEB_HEAP_HEADROOM + WASM_PAGE - 1) // WASM_PAGE * WASM_PAGE
    return [
        f"-sGLOBAL_BASE={guest_end}", f"-sINITIAL_MEMORY={initial}", "-sALLOW_MEMORY_GROWTH=1",
        "-sSTACK_SIZE=16MB", "-sASYNCIFY=1", "-sASYNCIFY_STACK_SIZE=1048576",
        "-sUSE_GLFW=3", "-sMIN_WEBGL_VERSION=2", "-sMAX_WEBGL_VERSION=2", "-sENVIRONMENT=web",
        "-sEXIT_RUNTIME=0", "-sFORCE_FILESYSTEM=1", "-sEXPORTED_RUNTIME_METHODS=FS,HEAPU8,HEAPF32",
        "-lidbfs.js", "--pre-js", pre_js, "--shell-file", shell,
    ]


def _read_sources(gen: str) -> list[str]:
    with open(os.path.join(gen, "sources.txt"), encoding="utf-8") as f:
        return [ln.strip() for ln in f if ln.strip()]


def _plan(target: str, gen: str, obj_dir: str) -> list[Unit]:
    srcs: list[tuple[str, tuple[str, ...]]] = []
    srcs += [(os.path.join(gen, n), GEN_WARN) for n in _read_sources(gen)]
    srcs.append((os.path.join(gen, f"bridges_{target}.c"), RT_WARN))
    srcs += [(rel(os.path.join(RUNTIME, n)), RT_WARN) for n in RUNTIME_SOURCES]
    if target == "native":
        srcs += [(rel(os.path.join(RUNTIME, n)), RT_WARN) for n in NATIVE_SOURCES]
    else:
        srcs += [(rel(os.path.join(WEB, n)), RT_WARN) for n in WEB_SOURCES]
    missing = [rel(s) for s, _ in srcs if not os.path.isfile(s)]
    if missing:
        raise BuildError(*(f"x86rc: missing source {m}" for m in missing))
    units: list[Unit] = []
    seen: dict[str, str] = {}
    for src, warn in srcs:
        name = os.path.splitext(os.path.basename(src))[0] + ".o"
        if name in seen:
            raise BuildError(f"x86rc: {rel(src)} and {rel(seen[name])} both build {name}")
        seen[name] = src
        units.append(Unit(src, os.path.join(obj_dir, name), warn))
    return units


def _compile_cmd(target: str, trace: bool, gen: str, unit: Unit) -> list[str]:
    cmd = ["gcc" if target == "native" else "emcc"] + BASE_FLAGS
    cmd.append("-fPIE" if target == "native" else "-DRC_WEB")
    if trace:
        cmd.append("-DRC_TRACE")
    cmd += unit.warn
    cmd += ["-I", gen, "-I", rel(RUNTIME)]
    if target == "web":
        cmd += ["-I", rel(WEB)]
    return cmd + ["-c", unit.src, "-o", unit.obj]


def _text(cmd: list[str]) -> str:
    return " ".join(shlex.quote(a) for a in cmd)


def _mtime(path: str) -> int:
    return os.stat(path).st_mtime_ns


def _read(path: str) -> str | None:
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return f.read()
    except FileNotFoundError:
        return None


def _remove(path: str) -> None:
    try:
        os.remove(path)
    except FileNotFoundError:
        pass


def _fresh(unit: Unit, deps_mtime: int, cmd_text: str) -> bool:
    try:
        if _mtime(unit.obj) < max(deps_mtime, _mtime(unit.src)):
            return False
    except FileNotFoundError:
        return False
    return _read(unit.obj + ".cmd") == cmd_text


def _run(cmd: list[str]) -> tuple[int, str]:
    r = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace")
    return r.returncode, r.stdout


def _compile_all(units: list[Unit], cmds: dict[str, list[str]], jobs: int) -> int:
    """Compile `units` in parallel, the largest sources first. Returns the number of failures."""
    order = sorted(units, key=lambda u: -os.path.getsize(u.src))
    failed = done = 0
    step = max(1, len(order) // 10) if len(order) >= 20 else 0
    for u in order:
        _remove(u.obj + ".cmd")
    pool = ThreadPoolExecutor(max_workers=max(1, jobs))
    try:
        futures = {pool.submit(_run, cmds[u.obj]): u for u in order}
        for fut in as_completed(futures):
            u = futures[fut]
            code, out = fut.result()
            done += 1
            if step and done % step == 0 and done < len(order):
                say(f"compiled {done}/{len(order)}")
            if code:
                failed += 1
                print(f"x86rc: cannot compile {rel(u.src)}\n  {_text(cmds[u.obj])}\n{out}", file=sys.stderr, flush=True)
                continue
            if out.strip():
                print(f"x86rc: warnings compiling {rel(u.src)}\n{out}", file=sys.stderr, flush=True)
                with open(u.obj + ".log", "w", encoding="utf-8") as f:
                    f.write(out)
            else:
                _remove(u.obj + ".log")
            with open(u.obj + ".cmd", "w", encoding="utf-8") as f:
                f.write(_text(cmds[u.obj]))
    except BaseException:
        pool.shutdown(wait=False, cancel_futures=True)
        raise
    pool.shutdown()
    return failed


def _link_current(outputs: list[str], inputs: list[str], stamp: str, cmd_text: str) -> bool:
    try:
        newest = max(_mtime(p) for p in inputs)
        return min(_mtime(p) for p in outputs) >= newest and _read(stamp) == cmd_text
    except FileNotFoundError:
        return False


def _build(args: argparse.Namespace) -> int:
    target, gen = args.target, args.gen
    compiler = "gcc" if target == "native" else "emcc"
    needed = ["sources.txt", f"bridges_{target}.c", "rc_layout.h", "regions.h"]
    missing = [rel(os.path.join(gen, n)) for n in needed if not os.path.isfile(os.path.join(gen, n))]
    if missing:
        raise BuildError(*(f"x86rc: {m} is missing; run `x86rc gen` first" for m in missing))
    if shutil.which(compiler) is None:
        hint = "; `make web` runs it inside the emsdk container" if target == "web" else ""
        raise BuildError(f"x86rc: {compiler} not found in PATH{hint}")

    obj_dir = os.path.join(gen, f"obj-{target}" + ("-trace" if args.trace else ""))
    os.makedirs(obj_dir, exist_ok=True)
    units = _plan(target, gen, obj_dir)
    headers = [os.path.join(RUNTIME, "rc.h"), os.path.join(RUNTIME, "rc_ops.h"),
               os.path.join(gen, "rc_layout.h"), os.path.join(gen, "regions.h")]
    if target == "web":
        headers += sorted(glob.glob(os.path.join(WEB, "*.h")))
    deps_mtime = max(_mtime(h) for h in headers)
    cmds = {u.obj: _compile_cmd(target, args.trace, gen, u) for u in units}
    stale = [u for u in units if not _fresh(u, deps_mtime, _text(cmds[u.obj]))]
    stale_objs = {u.obj for u in stale}
    for u in units:
        log = _read(u.obj + ".log") if u.obj not in stale_objs else None
        if log:
            print(f"x86rc: warnings compiling {rel(u.src)} (earlier compile)\n{log}", file=sys.stderr, flush=True)

    say(f"{target}{' (trace)' if args.trace else ''}: {len(units)} sources, {len(stale)} to compile")
    t0 = time.monotonic()
    if stale:
        failed = _compile_all(stale, cmds, args.jobs)
        say(f"compile {len(stale)} file(s): {time.monotonic() - t0:.1f} s")
        if failed:
            raise BuildError(f"x86rc: {failed} file(s) failed to compile")

    objs = [u.obj for u in units]
    if target == "native":
        out = args.out
        link = ["gcc", "-pie", "-pthread", "-o", out] + objs + list(NATIVE_LIBS)
        outputs, extra = [out], []
        os.makedirs(os.path.dirname(os.path.abspath(out)), exist_ok=True)
    else:
        layout = read_layout(os.path.join(gen, "rc_layout.h"))
        if "RC_GUEST_END" not in layout:
            raise BuildError(f"x86rc: {rel(os.path.join(gen, 'rc_layout.h'))} does not define RC_GUEST_END")
        pre_js = os.path.join(WEB, "pre.js")
        shell = os.path.join(WEB, "shell", "index.html")
        absent = [rel(p) for p in (pre_js, shell) if not os.path.isfile(p)]
        if absent:
            raise BuildError(*(f"x86rc: missing {a}" for a in absent))
        link = ["emcc", "-O2"] + objs + ["-o", os.path.join(args.out, "index.html")]
        link += web_link_flags(layout["RC_GUEST_END"], rel(pre_js), rel(shell))
        outputs = [os.path.join(args.out, n) for n in ("index.html", "index.js", "index.wasm")]
        extra = [pre_js, shell]
        os.makedirs(args.out, exist_ok=True)

    stamp = os.path.join(obj_dir, "link.cmd")
    link_text = _text(link)
    if _link_current(outputs, objs + extra, stamp, link_text):
        say(f"link {rel(args.out)}: up to date")
        return 0
    _remove(stamp)
    say(f"link {rel(args.out)}" + (" (the Asyncify pass can take several minutes)" if target == "web" else ""))
    t0 = time.monotonic()
    code, out_text = _run(link)
    if out_text.strip():
        print(out_text, file=sys.stderr, flush=True)
    if code:
        raise BuildError(f"x86rc: link failed\n  {link_text}")
    with open(stamp, "w", encoding="utf-8") as f:
        f.write(link_text)
    say(f"link: {time.monotonic() - t0:.1f} s")
    return 0


def _default_jobs() -> int:
    """One compile per CPU, fewer when the available memory would not hold them (about 1.5 GiB each at -O2)."""
    jobs = os.cpu_count() or 1
    try:
        with open("/proc/meminfo", encoding="ascii") as f:
            for line in f:
                if line.startswith("MemAvailable:"):
                    return max(1, min(jobs, int(line.split()[1]) // (1536 << 10)))
    except (OSError, ValueError):
        pass
    return jobs


def cc_main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(prog="x86rc cc", description="Compile and link the generated C of the recompiled game.")
    ap.add_argument("--target", required=True, choices=("native", "web"))
    ap.add_argument("--gen", required=True, help="directory written by `x86rc gen`")
    ap.add_argument("--out", required=True, help="native: the executable; web: the output directory")
    ap.add_argument("--trace", action="store_true", help="build with -DRC_TRACE (rc_trace on every region entry)")
    ap.add_argument("--jobs", type=int, default=_default_jobs(), help="parallel compiles (default: one per CPU, "
                    "fewer when memory is short)")
    args = ap.parse_args(argv)
    try:
        return _build(args)
    except BuildError as err:
        for line in err.lines:
            print(line, file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(cc_main(sys.argv[1:]))
