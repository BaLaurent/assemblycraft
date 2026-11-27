# AssemblyCraft web build: x86-64 static recompiler to C, Emscripten, UDP over WebSocket

## Context

The user wants AssemblyCraft to run in a browser. The game is about 195k lines of x86-64 NASM (`build/assemblycraft`: 1.06 MB text, 154 KB data, 513 MB BSS), linked with gcc against GLFW, OpenGL 1.x fixed function, pthread and pulse-simple, and it calls raw Linux syscalls for files, time and UDP sockets. A browser cannot run x86-64 machine code.

The Windows build (`win/`) set the pattern: the assembly stays the single source and a platform layer replaces what lies beneath it. The web build keeps that rule.

Choices settled with the user:
- **Scope:** single-player (rendering, input, audio, saves persisted in the browser) **and** multiplayer with native and browser peers mixed.
- **Approach:** a build-time **static recompiler** from the linked x86-64 ELF to C, compiled with Emscripten. Rejected: an x86-64 emulator in wasm (Blink; no JIT in wasm, estimated 30–100× slower, not playable) and a hand port to WAT (a second 195k-line codebase).
- **Hosting:** `https://baazcool.fr/assemblycraft/` (o2switch shared hosting, FTP only). The WebSocket gateway runs on the Hostinger VPS `93.127.163.226` next to acrelay, behind the host Caddy.

Measured facts the design relies on:
- The game's own code uses about 130 distinct mnemonics: integer ALU, scalar SSE (ss/sd, a few packed moves and logic ops, `pmovmskb`, `pcmpeqb`, `roundss/sd`), a little x87 (`fld`, `fstp`, `fsincos`, `fpatan`, `f2xm1`, `fscale`, `frndint`, …), `rdtsc`, `bt*`, `bsf/bsr`, `cmov*`, `set*`, `rep movs/stos`, `repz cmps/scas`, `xchg`, `syscall`. There are 111 indirect `jmp`/`call` sites.
- Library calls beyond GLFW/GL: `pthread_create/join/mutex_lock/unlock/cond_wait/signal/broadcast` (only `stream.asm`) and `pa_simple_new/write/free` (only `audio.asm`). `stream.asm` already generates inline when `pthread_create` fails.
- GL use is fixed-function: `glBegin/glEnd`, matrix stacks including the texture matrix of unit 1, linear fog, alpha test, `GL_COMBINE` texenv on unit 1 (the lightmap), client arrays with VBOs.
- `main(argc, argv, envp)` takes `--data-dir DIR`; saves and `settings.cfg` live under that directory.
- On the VPS: acrelay is active on UDP 27600, host Caddy serves 443 (`icesflow.com` → n8n, `qeyas.icesflow.com`), ufw is inactive. SSH: `ssh -i /home/octopusman/hostinger_agent_ssh/priv_host_ssh root@93.127.163.226`.

End state:
- `make web` produces `build/web/dist/` (index.html, assemblycraft.js, assemblycraft.wasm) from the unchanged NASM sources. It is deployed at `https://baazcool.fr/assemblycraft/` and plays in desktop Chrome and Firefox: world, movement, building, combat, menus, audio, saves that survive a reload.
- A browser player can host or join a room by code, with native players and other browser players, through `wss://icesflow.com/acgate`.
- `make test` stays green. The recompiled native build passes the same selftests.

## Architecture

```mermaid
flowchart LR
  ASM[src/*.asm] -->|nasm + gcc --emit-relocs| ELF[build/assemblycraft]
  ELF -->|objdump, symbols, relocs| RC[tools/x86rc]
  RC --> GEN[build/rc/gen/*.c<br/>image.c, dispatch.c, asyncify.txt]
  GEN --> NAT[make rc-native<br/>build/rc/assemblycraft-rc]
  GEN --> WEB[make web<br/>emcc in Docker]
  DEF[web/externs.def] -->|bridge generator| BR[bridges]
  BR --> NAT
  BR --> WEB
  WEB --> DIST[build/web/dist]
  DIST -->|FTP| SITE[baazcool.fr/assemblycraft]
  SITE -->|wss://icesflow.com/acgate| CADDY[Caddy on VPS]
  CADDY --> GATE[acgate 127.0.0.1:27601]
  GATE -->|UDP 27650-27699| RELAY[acrelay :27600 and native peers]
```

## 1. Recompiler (`tools/x86rc/`)

Python 3, standard library only. The Makefile calls it through `PYTHON ?= /usr/bin/python3`, because the `python3` on this workstation is a pyenv shim that can hang.

**Input.**
- `build/assemblycraft`, linked with `-Wl,--emit-relocs`, an addition to the existing link line that does not change the code. Its relocation records name every place where a code address is stored in data: function pointer tables, callbacks, jump tables.
- `objdump -d -M intel --no-show-raw-insn` output and `nm`/`readelf` symbols.
- Only the game's own text is translated: the address range of the symbols defined by `build/*.o`. The crt and libc start code are left out.
- **Decoding is bounded and checked, not a blind linear sweep.** objdump restarts decoding at every symbol, so data placed in `.text` under its own label cannot shift the alignment of the code after it. Only code reachable from the entries is translated: `main`, callback and thread entry points, and relocation-referenced code addresses, closed over direct calls, jumps and fall-through. Unreachable bytes, such as data tables in `.text` or padding, are skipped. The build fails when reachable code decodes to `(bad)`, an unsupported instruction or a data directive, or when a branch target is not an instruction boundary. The error lists each offending address.

**Output** (`build/rc/gen/`):
- One `.c` file per assembly module, so compiles run in parallel and an error points at one module.
- `image.c`: the `.data` and `.rodata` bytes with their addresses, plus the BSS range.
- `dispatch.c`: an address-to-(function, entry) table for indirect calls and jumps.
- `asyncify.txt`: the ASYNCIFY_ONLY list.

**Functions and entries.**
- A *region* starts at every address that is a `call` target, a symbol of global binding, a relocation-referenced code address, or the target of a jump from another region. It extends to the next region start.
- Each region becomes `static void r_<addr>(uint32_t entry)`. When a region has more than one entry, a `switch` on `entry` jumps to the right label.
- Direct jumps inside a region become `goto`. A direct jump into another region becomes a call to that region with the target as entry, followed by `return`.
- Indirect `call`/`jmp` go through `rc_dispatch(addr)`. An address missing from the table aborts with the address and the call site.

**Machine state.**
- Per thread, a context `struct rc_cpu`: 16 GPRs (u64), 16 xmm registers (128-bit), the arithmetic flags, the x87 register stack (8 doubles plus top), and the direction flag. Natively it is `_Thread_local`; on the web there is one thread.
- Inside a region, registers and flags live in C locals. They are loaded from the context at entry and stored back before every outgoing call, `syscall`, indirect transfer and `ret`. Locals do not escape, so LLVM keeps them in wasm locals and drops dead flag computations.
- Every flag-setting instruction computes all of its flags. Flags are part of the synced state, because asm code may return a status in flags.
- x87 values are held as `double`, not 80-bit. The game uses the x87 only for transcendental helpers. If a selftest proves the precision difference matters, that instruction gets an exact helper.

**Memory: identity mapping.**
- Guest addresses are host addresses. A guest pointer becomes a C pointer with a cast and nothing else.
- Native: at startup the runtime `mmap`s the image range (from the lowest section address to the BSS end) at its link addresses with `MAP_FIXED_NOREPLACE`, plus an 8 MiB guest stack directly above it. It copies `.data` and `.rodata` in. The native recompiled executable is PIE, so it never overlaps.
- Web: the recompiler computes `GUEST_END` = BSS end + the 8 MiB guest stack, rounded up to 16 MiB, and writes `build/rc/gen/web_flags.mk` with `-sGLOBAL_BASE=<GUEST_END>`. All of Emscripten's data, its stack and its heap therefore live above the guest, and the guest image and stack use the addresses below. `INITIAL_MEMORY` = `GUEST_END` + 128 MiB, rounded to a 64 KiB page, with `ALLOW_MEMORY_GROWTH=1`. The value is never hard-coded: the BSS grows with features, and `make web` reads it from that file.
- `-sSTACK_SIZE=16MB`. A jump into another region becomes a C call, so the C stack runs deeper than the native call depth. The generated functions also have large frames, which ASYNCIFY saves. This stack sits above `GLOBAL_BASE` with the rest of Emscripten's memory. At startup the runtime asserts that `&__stack_low`, `&__heap_base` and `&__global_base` are all ≥ `GUEST_END`, and aborts with the addresses if not.
- `GUEST_END` must stay at or below 3 GiB, leaving room for Emscripten under the 4 GiB wasm32 limit. The recompiler fails the build otherwise.
- Memory accesses are unaligned-safe `memcpy`-style loads and stores of the operand width. On wasm they compile to plain loads and stores.

**Calls and returns.**
- `call` pushes the real return address on the guest stack, then calls the region's C function. Stack offsets that code reads (`[rsp+8]` arguments, alignment) therefore match the native program exactly.
- `ret` pops into a local and returns. In debug builds (`RC_CHECK=1`) the popped value is compared with the pushed address, and a mismatch aborts with both values.
- `ret imm16` is handled. A `push`/`ret`-style computed return goes through `rc_dispatch`.

**Instructions.** Each supported mnemonic maps to C in a table in `tools/x86rc/`. SSE and x87 operations are `static inline` helpers in `rc_runtime.h`. An unknown mnemonic or operand form stops the build with a list of `address: instruction` lines. There is no fallback, stub or silent skip.

**Special instructions.**
- `syscall`: `rc_syscall(nr, a1..a6)`, a platform function.
- `rdtsc`: a monotonic nanosecond clock.
- `hlt`, `ud2`: abort with the address.
- `cpuid`: absent from the game. It would fail the build if it appeared.

**Calls out.** Calls through the PLT to library functions go to generated bridges (section 2) that read SysV arguments from the context: integers in rdi, rsi, rdx, rcx, r8, r9 and then the guest stack; floats in xmm0–7. They write the result to rax or xmm0.

**Callbacks in.** A library that calls back into the game (the GLFW key, char, scroll and mouse-button callbacks, the `pthread_create` start routine) gets a host trampoline. The trampoline loads the arguments into the context, pushes a sentinel return address, runs `rc_dispatch`, and returns rax.

**Entry.**
- `rc_main` builds `argv` and `envp` strings on the guest stack, sets rsp (16-byte aligned, as at a C call), rdi, rsi and rdx, then calls the region of `main`. Its return value is the exit code.
- Natively, argv and envp are the real ones.
- On the web: `argv = {"assemblycraft", "--data-dir", "/persist"}`, `envp = {}`.

## 2. Platform layer (`web/`)

Mirrors `win/`: `web/` holds the bridge description, the native and web back-ends, the page shell, and the Dockerfile of the emcc image.

**Bridges.**
- `web/externs.def` lists every external function the game calls, with its argument and return kinds: `i32`, `i64`, `ptr`, `f32`, `f64`, `void`.
- The recompiler generates one bridge per line. An undeclared extern fails the build.
- Two back-ends link against the same bridges:
  - **native** (`web/native_*.c`): real `-lglfw -lGL -lpulse-simple -pthread`, and `rc_syscall` is the raw `syscall()`.
  - **web** (`web/web_*.c` and `web/shell/`): the Emscripten implementations below.

**GL.**
- Emscripten `-sLEGACY_GL_EMULATION=1` with `-sGL_FFP_ONLY=1` provides `glBegin/glEnd`, matrix stacks (including the texture matrix), linear fog, alpha test, `GL_COMBINE` texenv, and client arrays with VBOs.
- If a call it lacks or renders differently shows up, the fix goes in `web/web_gl.c` behind the same bridge. The assembly does not change.

**GLFW.** The Emscripten port `--use-port=contrib.glfw3`. Cursor-disabled mode becomes pointer lock. It also provides key names and fullscreen through `glfwSetWindowMonitor`. The canvas follows the window size.

**Main loop.**
- `-sASYNCIFY=1` with `-sASYNCIFY_ONLY=@asyncify.txt`.
- The `glfwSwapBuffers` bridge presents and calls `emscripten_sleep(0)`, which yields until the next animation frame.
- The `glfwPollEvents` bridge also yields when no swap has happened since the previous poll. This covers the wait loops that poll without drawing (`netsync.asm` connection waits).
- `asyncify.txt` holds the two yielding bridges and every region that can transitively call them, directly or through `rc_dispatch`. A region with an indirect call counts as able to reach every relocation-referenced target. `rc_dispatch` itself is always listed.

**Threads.**
- On the web, the `pthread_create` bridge returns `EAGAIN`, and `stream.asm` takes its existing inline path. No SharedArrayBuffer is used, so no COOP/COEP headers are needed on o2switch.
- The mutex and cond bridges are no-ops that return 0. With one thread there is never contention. `pthread_cond_wait` is only reached with a worker, and there is none, so its bridge aborts if it is ever called.
- The native back-end uses real pthreads. The trampoline gives each thread its own context and its own 8 MiB guest stack, `mmap`ped anywhere. The `GUEST_END` layout applies only to the wasm build, which has no second thread.

**Audio.**
- `pa_simple_new` creates an `AudioContext` and returns a handle. Its sample format matches what `audio.asm` asks for: s16le stereo at its rate.
- `pa_simple_write` copies the frames into an `AudioBuffer` and schedules it to start where the previous one ends. When playback has fallen behind, it starts now. If more than 250 ms is already queued, the chunk is dropped, which mirrors the existing "at most 2048 frames" cap.
- `pa_simple_free` closes the context.
- The page resumes the `AudioContext` on the first click (autoplay policy).

**Files and syscalls.**
- `rc_syscall` on the web implements the numbers the game uses, by calling Emscripten's POSIX functions with the same arguments: read, write, open, close, stat, fstat, lseek, pread64, pwrite64, rename, mkdir, unlink, rmdir, time, getdents64, clock_gettime, plus the socket set (below).
- Any other number returns `-ENOSYS` and logs it once.
- Results follow the syscall contract: the value, or `-errno`.
- `/persist` is an IDBFS mount. It is loaded before `rc_main` runs. It is synced (debounced to 1 s) after `close` of a file opened for writing, `rename`, `unlink`, `mkdir` and `rmdir`, and on `pagehide`.

**Page shell** (`web/shell/index.html`).
- A full-window canvas, a loading bar for the wasm download, and a "Cliquer pour jouer" overlay. That click grants pointer lock and starts audio.
- A message is shown when WebAssembly or WebGL is unavailable.
- The page is in French, like baazcool.fr.

## 3. Multiplayer in the browser: `server/acgate.asm`

Browsers cannot send UDP. The browser's UDP socket becomes a WebSocket to a gateway that owns a real UDP socket on the VPS.

**Browser side** (`web/web_net.c`).
- `socket(AF_INET, SOCK_DGRAM)` opens one WebSocket to `wss://icesflow.com/acgate`.
- `bind` and `setsockopt` succeed locally.
- `sendto` sends one binary message: the destination NADDR (8 bytes, as in `sockaddr_in`: ip, port, pad) followed by the payload.
- Received messages are queued as `(source NADDR, payload)`. `recvfrom` pops one, or returns `-EAGAIN` when the queue is empty. Non-blocking is the only mode the game uses.
- While the WebSocket is still connecting, `sendto` queues up to 64 datagrams. A closed WebSocket makes `sendto` return `-ENETUNREACH`, and the next `socket` call reconnects.
- Any other socket call the game makes returns what a lone UDP socket would.

**Gateway** (`server/acgate.asm`, static NASM, `ld -static`, no libc, built by `make gate`):
- It listens on TCP `127.0.0.1:27601`. Caddy terminates TLS and proxies `/acgate` with WebSocket upgrade:
  ```
  icesflow.com {
      handle /acgate {
          reverse_proxy 127.0.0.1:27601
      }
      # the existing /mcp/* handle and default handle stay exactly as they are
  }
  ```
- For each WebSocket client it binds a UDP socket on `0.0.0.0` in the range 27650–27699, the first free port. That gives at most 50 browsers at once. A 51st connection gets close code 1013.
- A browser is therefore a plain public UDP endpoint `93.127.163.226:<port>` with no NAT. acrelay and native peers see an ordinary peer: room codes, hole punching and relay all work unchanged. **The game protocol and acrelay do not change.**
- Event loop: `poll` over the listening socket, client TCP sockets and their UDP sockets.
  - **WebSocket handshake:** HTTP/1.1 `Upgrade`, with `Sec-WebSocket-Accept` computed by its own SHA-1 and base64.
  - **Framing:** RFC 6455 binary frames. It accepts masked client frames and answers ping with pong. Text and fragmented frames close the connection with 1003.
- **Anti-abuse:**
  - A client may send only to acrelay (`93.127.163.226:27600`) and to the `other_pub` and `other_lan` endpoints of RV_PEER packets it received from acrelay. Anything else is dropped.
  - A cap of 256 KiB/s per client in each direction, with excess dropped.
  - A client idle for 60 s is closed.
- `acgate --selftest` runs in-process tests:
  - SHA-1/base64 against RFC 6455's example key.
  - Frame decode and encode, including masks, the 126 and 127 length forms, and oversize rejection.
  - The allow-list learned from an RV_PEER.
  - The rate cap.
- Deployment: `/usr/local/bin/acgate`, plus `server/acgate.service` modelled on `acrelay.service` (DynamicUser, Restart=always). ufw is inactive. If the Hostinger panel firewall blocks UDP 27650–27699, the user opens it there.

## 4. Build, hosting, verification

**Makefile targets** (existing targets unchanged apart from `--emit-relocs` on the link):
- `rc`: runs the recompiler into `build/rc/gen/`.
- `rc-native`: builds `build/rc/assemblycraft-rc` with the host gcc and the native back-end.
- `rc-test`: runs the differential instruction test, then `build/rc/assemblycraft-rc --selftest`.
- `web-image`: `docker build -t ac-emsdk web` (pinned emsdk version).
- `web`: emcc in `ac-emsdk` → `build/web/dist/{index.html,assemblycraft.js,assemblycraft.wasm}`.
- `web-serve`: serves `build/web/dist` on `localhost:8615`.
- `gate`: builds `build/acgate`.

**Hosting.**
- FTP upload of `build/web/dist/*` to `/assemblycraft/` on the baazcool.fr docroot, using the ftp-deploy skill with explicit `--local`/`--remote`. Never a whole-project upload: the docroot holds unrelated projects.
- `.wasm` is served as `application/wasm`. If o2switch serves another type, the shell falls back to `WebAssembly.instantiate` on an ArrayBuffer, so the page still works.

**Verification**, in order. Each step must pass before the next.
1. **Differential instruction test** (`tools/x86rc/tests/insn.asm`): every supported mnemonic and operand form, with edge values (carry, overflow, sign, zero, parity, NaN and infinity for SSE, shift counts 0/1/31/63). Each case dumps the GPRs, flags and xmm registers to a buffer. The buffer of the native assembly build and of its recompiled build must be byte-identical. x87 cases compare within 1 ulp of double.
2. `build/rc/assemblycraft-rc --selftest` passes every selftest that `make test` passes.
3. Native recompiled game in omabox: a new world and a loaded world render the same as the original binary in screenshots at the same seed and camera. Walking, breaking and placing a block, opening the inventory and the menus all work.
4. Web, headless Chromium on `make web-serve`:
   - The world renders (screenshot).
   - Keys move the player.
   - A placed block and a changed setting survive a page reload (IDBFS).
   - Audio is checked through an `AudioContext` that is running and has scheduled buffers.
5. `build/acgate --selftest` passes. Live: `make web-serve` against the deployed gateway; a native host in omabox opens a room, and the browser joins it by code. Each sees the other's avatar and a block edit. Then the same with the browser hosting.
6. Deployed: `https://baazcool.fr/assemblycraft/` loads and plays in Chromium, and joins a native host as in step 5.

## Out of scope for this version

- Mobile and touch controls.
- A threaded chunk-stream worker on the web (SharedArrayBuffer).
- Browser LAN or direct-IP join (the browser only joins by room code).
- A link card on the baazcool.fr hub.
- Translating code other than the game's own `.text`.
