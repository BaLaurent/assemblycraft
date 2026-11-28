NASMFLAGS := -f elf64 -g -F dwarf -Isrc/
SRCS := $(wildcard src/*.asm)
OBJS := $(patsubst src/%.asm,build/%.o,$(SRCS))
INCS := $(wildcard src/*.inc)
all: build/assemblycraft
build/assemblycraft: $(OBJS) ; gcc -no-pie -pthread -Wl,--emit-relocs -Wl,-Map=build/assemblycraft.map -o $@ $(OBJS) -lglfw -lGL -lpulse-simple
build/%.o: src/%.asm $(INCS) | build ; nasm $(NASMFLAGS) $< -o $@
build: ; mkdir -p build
test: build/assemblycraft ; ./build/assemblycraft --selftest
run: build/assemblycraft ; ./build/assemblycraft
clean: ; rm -rf build
relay: | build ; nasm $(NASMFLAGS) server/acrelay.asm -o build/acrelay.o && ld -static -o build/acrelay build/acrelay.o

# ---- Windows build (x86-64, cross-built: NASM -f win64 here, the C platform layer and the link in a mingw
# docker image; see win/README.md) --------------------------------------------------------------------
DOCKER_MINGW := docker run --rm -u $$(id -u):$$(id -g) -v $(CURDIR):/src -w /src ac-mingw
WINC := x86_64-w64-mingw32-gcc
WINOBJS := $(patsubst src/%.asm,build/win/%.o,$(SRCS))
WINCSRCS := $(wildcard win/*.c)
WINCOBJS := $(patsubst win/%.c,build/win/c_%.o,$(WINCSRCS))
windows: build/win/assemblycraft.exe
build/win/assemblycraft.exe: $(WINOBJS) build/win/syscall_stub.o $(WINCOBJS)
	$(DOCKER_MINGW) $(WINC) -o $@ $(WINOBJS) build/win/syscall_stub.o $(WINCOBJS) -Lwin/glfw/lib -lglfw3 \
	  -lopengl32 -lgdi32 -lwinmm -lws2_32 -lbcrypt -static -Wl,--image-base=0x400000 -Wl,--disable-dynamicbase \
	  -Wl,--disable-high-entropy-va -Xlinker --stack -Xlinker 8388608,8388608
build/win/%.o: src/%.asm $(INCS) | build/win ; nasm -f win64 -DWIN64 --gprefix w_ -Isrc/ $< -o $@
build/win/syscall_stub.o: win/syscall_stub.asm | build/win ; nasm -f win64 $< -o $@
build/win/c_%.o: win/%.c win/win.h | build/win ; $(DOCKER_MINGW) $(WINC) -O2 -std=gnu11 -Wall -Wextra -Iwin/glfw/include -c $< -o $@
build/win: ; mkdir -p build/win
windows-image: ; docker build -t ac-mingw win
windows-zip: build/win/assemblycraft.exe
	rm -rf build/win/pkg && mkdir -p build/win/pkg/AssemblyCraft && cp build/win/assemblycraft.exe build/win/pkg/AssemblyCraft/ && cp win/README-WINDOWS.txt win/THIRD-PARTY.txt build/win/pkg/AssemblyCraft/ && cd build/win/pkg && zip -qr ../AssemblyCraft-0.15.0-win64.zip AssemblyCraft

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
	cp web/dist.htaccess build/web/dist/.htaccess
web-serve: ; $(PYTHON) -m http.server 8615 --bind 127.0.0.1 --directory build/web/dist
web-gltest:
	mkdir -p build/web/gltest
	$(DOCKER_EMSDK) emcc -O2 -Iweb -sUSE_GLFW=3 -sMIN_WEBGL_VERSION=2 -sMAX_WEBGL_VERSION=2 -sENVIRONMENT=web web/tests/gltest.c web/web_gl.c -o build/web/gltest/index.html
gate: | build ; nasm $(NASMFLAGS) server/acgate.asm -o build/acgate.o && ld -static -o build/acgate build/acgate.o
.PHONY: all test run clean relay windows windows-image windows-zip rc rc-native rc-test web web-serve web-gltest gate
