# Prepared spells Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** The Mage's four bar slots (Q/G/V/X) hold prepared rune combinations: an empty slot key stores the stacked runes, a full slot key casts it and empties the slot.

**Architecture:** Storage lives in `rpg_ext` (`RPGEXT.prepared`, 4 x u16) behind two accessors in `rpg.asm`, like `.runes`. `spells.asm` splits `spells_cast` into a stack-taking core (`spells_cast_stack`) and adds `spells_slot`, the only place deciding prepare vs fire. `game.asm` routes a Mage's unbound slot press to `spells_slot`; `hud.asm` draws the stored runes in the slot.

**Tech Stack:** x86-64 NASM, SysV ABI (rsp 16-aligned at calls; rbx, rbp, r12-r15 callee-saved), self-test via `make test` (`./build/assemblycraft --selftest`).

## Global Constraints

Spec: `docs/superpowers/specs/2026-11-15-assemblycraft-prepared-spells-design.md`.
- Mage only; a slot that binds an ability keeps casting it.
- Prepare: costs no mana, fires nothing, stores `stack & rpg_runes()`; refused (dry-fire, slot stays empty) when `spells_resolve` returns 0; clears the armed set.
- Fire: the stored mask is re-resolved against the current `rpg_runes()`; mana is paid at the cast; success empties the slot; failure dry-fires and keeps it. Runes stacked at that moment are ignored.
- No discard gesture. Direct cast (stack + Cast key) unchanged.
- Save: `RPGEXT.prepared` = `resw 4` at +182, taken from `.pad2` (`resb 74` -> `resb 66`), 256-byte assert stays, no version bump, `ext_reset` zeroes it.
- Every function gets a header comment with its signature. Tests are `test_<name>() -> eax` (0 = pass) registered in `src/selftest.asm` (one `extern`, one `TEST`, one `TESTNAME`, appended). Every new assertion gets a negative control: break the code once, watch the test fail, restore.
- Before starting: `git status` and `git log -1` (other agents work in parallel); only `.ori/` may be untracked. Commit only your own hunks (the `commit` namespace in eval).

## File Structure

- `src/common.inc` - `RPGEXT.prepared` field.
- `src/rpg.asm` - `rpg_prepared`, `rpg_prepare_set`.
- `src/spells.asm` - `spells_cast_stack`, `spells_slot`, `spells_prepared`, `spells_can_pay`, `spells_empty_slot`.
- `src/game.asm` - routing in the ability loop.
- `src/hud.asm` - `hud_prepared`, hook in `hud_abilities`, hint in `hud_spells`.
- `src/test_rpg.asm`, `src/test_spells.asm`, `src/selftest.asm` - tests.

---

### Task 1: Storage and its accessors

**Files:**
- Modify: `src/common.inc:1327-1329` (RPGEXT), `src/rpg.asm` (after `rpg_learn_rune`, ~line 1117+; add to the `global` list at line 28), `src/test_rpg.asm` (after `test_rune_unlocks`), `src/selftest.asm` (lines 40, 247, 589 neighbourhoods)

**Interfaces:**
- Produces: `rpg_prepared(edi slot) -> eax` stack mask, 0 = empty or slot >= `NUM_ABILITY_SLOTS`; `rpg_prepare_set(edi slot, esi mask)` (ignores a bad slot). Both leaf. `RPGEXT.prepared` (resw 4).

- [ ] **Step 1: Write the failing test.** In `src/test_rpg.asm`, after `test_rune_unlocks` (ends at `TEST_END` ~line 2961) add, and add `test_prepared_save_load` to that file's `global` line 7 and extern `rpg_prepared, rpg_prepare_set` beside the other rpg externs:

```nasm
; test_prepared_save_load: a prepared stack survives a save and a load; a slot that does not exist
; stores and reads nothing; a fresh character has none
test_prepared_save_load:
    TEST_BEGIN
    call    reset_all
    CALL1   rpg_prepared, 2, 0
    mov     edi, 2
    mov     esi, 0x0A01                     ; Ball + Burst + Seek
    call    rpg_prepare_set
    mov     edi, NUM_ABILITY_SLOTS
    mov     esi, 1
    call    rpg_prepare_set
    CALL1   rpg_prepared, NUM_ABILITY_SLOTS, 0
    CALL1   rpg_prepared, 2, 0x0A01
    lea     rdi, [world_header]
    call    rpg_save
    call    rpg_reset
    CALL1   rpg_prepared, 2, 0
    call    hdr_load
    CALL1   rpg_prepared, 2, 0x0A01
    CALL1   rpg_prepared, 0, 0
    TEST_END
```
In `src/selftest.asm` append `test_prepared_save_load` to the extern line 40, a `TEST prepared_save_load` row after `TEST rune_unlocks`'s neighbourhood end (any position in the table is fine; append after `TEST spell_dash_rider`, line 247) and `TESTNAME prepared_save_load` after `TESTNAME spell_dash_rider` (line 589).

- [ ] **Step 2: Run to verify it fails.** `make -j 2>&1 | tail -5` -> link/assembly error: undefined `rpg_prepared`.

- [ ] **Step 3: Implement.** `src/common.inc` replace
```nasm
    .runes:   resw 1 ...
    .pad2:    resb 74
```
by keeping the `.runes` line unchanged and:
```nasm
    .prepared: resw 4                   ; the Mage's prepared spells: the rune stack of each bar slot, 0 = empty
    .pad2:    resb 66
```
and next to the existing `%if RPGEXT.runes != 180` assert add:
```nasm
%if RPGEXT.prepared != 182
%error "RPGEXT.prepared is at +182"
%endif
```
`src/rpg.asm`: add `rpg_prepared, rpg_prepare_set` to the `global` line 28, and after `rpg_learn_rune`:
```nasm
; rpg_prepared(edi slot) -> eax the rune stack prepared in bar slot 0..3, 0 for an empty slot or no such
; slot (leaf)
rpg_prepared:
    xor     eax, eax
    cmp     edi, NUM_ABILITY_SLOTS
    jae     .ret
    lea     rdx, [rpg_ext + RPGEXT.prepared]
    movzx   eax, word [rdx + rdi*2]
.ret:
    ret

; rpg_prepare_set(edi slot, esi mask): bar slot 0..3 now holds that rune stack (0 empties it); another
; slot is ignored (leaf)
rpg_prepare_set:
    cmp     edi, NUM_ABILITY_SLOTS
    jae     .ret
    lea     rdx, [rpg_ext + RPGEXT.prepared]
    mov     [rdx + rdi*2], si
.ret:
    ret
```
`ext_reset` already zeroes the whole struct; no change.

- [ ] **Step 4: Run to verify it passes.** `make -j && make test 2>&1 | grep -E "prepared_save_load|passed|failed"` -> `prepared_save_load` PASS, 0 failed. Negative control: change `mov [rdx + rdi*2], si` to `mov [rdx], si`... simpler: comment out the `call hdr_load` line -> the test must FAIL at the `0x0A01` check; restore.

- [ ] **Step 5: Commit** (`commit` namespace): `runes: RPGEXT.prepared and its accessors`.

---

### Task 2: Casting core and `spells_slot`

**Files:**
- Modify: `src/spells.asm` (header `global` line 16, externs 19-28, `spells_cast` ~600-693, new functions after it), `src/test_spells.asm`, `src/selftest.asm`

**Interfaces:**
- Consumes: `rpg_prepared`, `rpg_prepare_set`, `rpg_runes`, `rpg_bar_ability` (all `rpg.asm`).
- Produces (all in `spells.asm`, globals):
  - `spells_cast_stack(edi stack, rsi eye, rdx dir) -> eax 1/0`: today's cast body, on an explicit stack; does not touch the armed set.
  - `spells_slot(edi slot, rsi eye, rdx dir) -> eax 1 when it prepared or cast, 0 on a dry-fire`.
  - `spells_prepared(edi slot, rsi SPELLPLAN* out) -> eax 1` when the slot holds a spell that resolves now (plan filled), else 0.
  - `spells_can_pay(edi cost) -> eax 1` when `combat_pay` would accept that mana cost (Creative: always; Blood Magic: health > ceil(cost/5); else mana >= cost). Leaf.
  - `spells_empty_slot() -> eax` lowest slot 0..3 with no bound ability and nothing prepared, else -1.

- [ ] **Step 1: Write the failing test.** In `src/test_spells.asm` add `test_spell_prepared` to the `global` line, `extern spells_slot` to the spells externs and `extern rpg_prepared, rpg_prepare_set` (plus `ELEM`-related names already present). Add after `cast:` helper:

```nasm
; slotpress(edi slot, esi stack) -> eax: hold that stack and press the key of that bar slot
slotpress:
    sub     rsp, 24
    mov     [rsp], edi
    mov     edi, esi
    xor     esi, esi
    call    spells_input
    mov     edi, [rsp]
    lea     rsi, [view_buf]
    lea     rdx, [view_buf + 12]
    call    spells_slot
    add     rsp, 24
    ret
```
and at the end of the file (before any trailing data), the test:

```nasm
; Prepared spells: a stack pressed on an empty slot is stored (raw, unpaid, nothing fires); a stack that
; resolves to nothing is refused; a full slot fires (Ball + Fire: 18 mana, a fire Ball) and empties; a
; failed cast (mana 5) keeps the slot and takes nothing; a full slot ignores the runes stacked, and does
; not store them
test_spell_prepared:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    call    world_clear
    call    fixture
    movss   xmm0, [k_yaw0]
    call    aim
    xor     edi, edi                    ; ---- prepare Ball + Fire in slot 0
    mov     esi, R(BALL) | R(FIRE)
    call    slotpress
    cmp     eax, 1
    jne     .fail
    xor     edi, edi
    call    rpg_prepared
    cmp     eax, R(BALL) | R(FIRE)
    jne     .fail
    EXPECT_NEAR [combat_mana], 100.0
    cmp     dword [spells_armed], 0
    jne     .fail
    mov     edi, 1                      ; ---- nothing stacked on an empty slot: refused
    xor     esi, esi
    call    slotpress
    test    eax, eax
    jnz     .fail
    mov     edi, 1
    call    rpg_prepared
    test    eax, eax
    jnz     .fail
    xor     edi, edi                    ; ---- fire it
    xor     esi, esi
    call    slotpress
    cmp     eax, 1
    jne     .fail
    EXPECT_NEAR [combat_mana], 82.0
    cmp     dword [arrows + ARROWENT.flags], ELEM_FIRE << AF_ELEM_SHIFT
    jne     .fail
    xor     edi, edi
    call    rpg_prepared
    test    eax, eax
    jnz     .fail
    xor     edi, edi                    ; ---- a failed cast keeps the slot
    mov     esi, R(BALL)
    call    slotpress
    SETF    [combat_mana], 5.0
    xor     edi, edi
    xor     esi, esi
    call    slotpress
    test    eax, eax
    jnz     .fail
    xor     edi, edi
    call    rpg_prepared
    cmp     eax, R(BALL)
    jne     .fail
    EXPECT_NEAR [combat_mana], 5.0
    SETF    [combat_mana], 100.0        ; ---- a full slot fires; the stacked Heal is neither cast nor stored
    xor     edi, edi
    mov     esi, R(HEAL)
    call    slotpress
    cmp     eax, 1
    jne     .fail
    EXPECT_NEAR [combat_mana], 90.0     ; one Ball (10), no Heal (20)
    xor     edi, edi
    call    rpg_prepared
    test    eax, eax
    jnz     .fail
    mov     edi, 1
    call    rpg_prepared
    test    eax, eax
    jnz     .fail
    xor     eax, eax
    jmp     .ret
.fail:
    mov     eax, 1
.ret:
    mov     ebx, eax
    call    cleanup
    mov     eax, ebx
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret
```
Register `test_spell_prepared` in `selftest.asm` (extern line 43, `TEST` after `TEST spell_dash_rider`, `TESTNAME` after `TESTNAME spell_dash_rider`).

- [ ] **Step 2: Run to verify it fails.** `make -j 2>&1 | tail -5` -> undefined `spells_slot`.

- [ ] **Step 3: Implement in `src/spells.asm`.**

(a) `global`: append `spells_cast_stack, spells_slot, spells_prepared, spells_can_pay, spells_empty_slot`. Externs: add `rpg_prepared, rpg_prepare_set, rpg_bar_ability, combat_mana`.

(b) Refactor: rename the current `spells_cast` label to `spells_cast_stack`, change its header comment's first line to `spells_cast_stack(edi stack, rsi eye float[3], rdx dir float[3] unit look direction) -> eax ...` (rest unchanged, and add "the armed runes are left alone"), and replace its prologue lines
```nasm
    mov     r12, rdi
    mov     r13, rsi
    mov     r14d, [spells_held]
    or      r14d, [spells_armed]
    mov     dword [spells_armed], 0
    mov     dword [sp_arm_t], 0
```
by
```nasm
    mov     r12, rsi
    mov     r13, rdx
    mov     r14d, edi
```
(`call rpg_runes` / `spells_resolve` lines that follow stay as they are). Immediately above it add the thin wrapper, keeping the old header text of `spells_cast` ("the stack is held | armed, failing or not the armed runes are forgotten"):
```nasm
; spells_cast(rdi eye float[3], rsi dir float[3]) -> eax 1 when a spell went off, 0 on a dry-fire: casts
; the stack of the runes held | armed through spells_cast_stack; failing or not, the armed runes are forgotten
spells_cast:
    mov     rdx, rsi
    mov     rsi, rdi
    mov     edi, [spells_held]
    or      edi, [spells_armed]
    mov     dword [spells_armed], 0
    mov     dword [sp_arm_t], 0
    jmp     spells_cast_stack
```

(c) After `spells_cast_stack` (before `sp_boons`) add:

```nasm
; spells_slot(edi slot 0..3, rsi eye float[3], rdx dir float[3]) -> eax 1 when it prepared or cast, 0 on a
; dry-fire. The key of a Mage's bar slot: an empty slot stores the runes held | armed (as far as the
; character knows them; nothing is paid, nothing fires; refused when they resolve to nothing); a full one
; casts its stack (the held runes do not count) and is emptied when the spell went off, kept when it
; dry-fired. The armed runes are forgotten when preparing.
; rbx = slot, r12 = eye, r13 = dir; frame: SPELLPLAN @0, the stack @48
spells_slot:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 56
    mov     ebx, edi
    mov     r12, rsi
    mov     r13, rdx
    call    rpg_prepared
    test    eax, eax
    jnz     .fire
    mov     eax, [spells_held]
    or      eax, [spells_armed]
    mov     [rsp + 48], eax
    mov     dword [spells_armed], 0
    mov     dword [sp_arm_t], 0
    call    rpg_runes
    mov     esi, eax
    and     eax, [rsp + 48]
    mov     [rsp + 48], eax
    mov     edi, eax
    lea     rdx, [rsp]
    call    spells_resolve
    test    eax, eax
    jz      .fail
    mov     edi, ebx
    mov     esi, [rsp + 48]
    call    rpg_prepare_set
    mov     edi, SND_SPELL
    movss   xmm0, [k_vol]
    call    audio_play
    mov     eax, 1
    jmp     .ret
.fire:
    mov     edi, eax
    mov     rsi, r12
    mov     rdx, r13
    call    spells_cast_stack
    test    eax, eax
    jz      .ret                        ; dry-fired already: the spell stays prepared
    mov     edi, ebx
    xor     esi, esi
    call    rpg_prepare_set
    mov     eax, 1
    jmp     .ret
.fail:
    mov     edi, SND_DRY_FIRE
    movss   xmm0, [k_vol_fail]
    call    audio_play
    xor     eax, eax
.ret:
    add     rsp, 56
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; spells_prepared(edi slot, rsi SPELLPLAN* out) -> eax 1 when the slot holds a spell that resolves with the
; runes the character has now (the plan is in *out), 0 for an empty slot or one that no longer resolves
; rbx = out; frame: the mask @0
spells_prepared:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rsi
    call    rpg_prepared
    test    eax, eax
    jz      .ret
    mov     [rsp], eax
    call    rpg_runes
    mov     esi, eax
    mov     edi, [rsp]
    and     edi, esi
    mov     rdx, rbx
    call    spells_resolve
.ret:
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

; spells_can_pay(edi mana cost) -> eax 1 when combat_pay would accept it: always in Creative; with Blood
; Magic when the health is above ceil(cost / 5); otherwise when the mana covers it (leaf)
spells_can_pay:
    mov     eax, 1
    cmp     dword [game_mode], MODE_CREATIVE
    je      .ret
    test    dword [rpg_keystones], 1 << KS_BLOOD_MAGIC
    jnz     .blood
    cvtsi2ss xmm0, edi
    comiss  xmm0, [combat_mana]
    jbe     .ret
    xor     eax, eax
.ret:
    ret
.blood:
    lea     eax, [rdi + 4]
    xor     edx, edx
    mov     ecx, 5
    div     ecx
    cmp     [surv + SURVIVAL.health], eax
    setg    al
    movzx   eax, al
    ret

; spells_empty_slot() -> eax the lowest bar slot with no bound ability and no prepared spell, -1 when none
spells_empty_slot:
    push    rbx
    xor     ebx, ebx
.l:
    mov     edi, ebx
    call    rpg_bar_ability
    test    eax, eax
    jns     .next                       ; an ability lives there
    mov     edi, ebx
    call    rpg_prepared
    test    eax, eax
    jz      .found
.next:
    inc     ebx
    cmp     ebx, NUM_ABILITY_SLOTS
    jb      .l
    mov     eax, -1
    pop     rbx
    ret
.found:
    mov     eax, ebx
    pop     rbx
    ret
```
If a name is already defined elsewhere (`k_vol`, `SND_SPELL`) it is a build error: both exist (`k_vol` line 118, `SND_SPELL` common.inc:1011).

- [ ] **Step 4: Run to verify it passes.** `make -j && make test 2>&1 | grep -E "spell|passed|failed"` -> `spell_prepared` PASS, every other `spell_*` still PASS (the refactor must not change them), 0 failed.
  Negative controls (restore after each): (1) in `.fire` delete the `rpg_prepare_set` clearing -> the "fire it" section fails; (2) in `.fail`-free prepare path swap `jz .fail` to `jnz .fail` -> test fails; (3) delete `mov dword [spells_armed], 0` in the prepare path -> the `spells_armed` check fails.

- [ ] **Step 5: Commit**: `runes: prepared spells: spells_slot, spells_cast_stack`.

---

### Task 3: Route the Mage's slot keys

**Files:**
- Modify: `src/game.asm` (externs near line 44-45; the ability loop at ~1892-1907), `src/rpg.asm` (`global` line 28 if `rpg_archetype` is absent)

**Interfaces:**
- Consumes: `spells_slot`, `rpg_bar_ability`, `rpg_archetype() -> eax` (1..5, `ARCH_MAGE` = 2).

- [ ] **Step 1:** `grep -n "rpg_archetype\b" src/rpg.asm | head -3` and `grep -n "^global" src/rpg.asm | head` - if `rpg_archetype` is not exported, add it to the `global` list. In `game.asm` add `spells_slot` to the `extern spells_input...` line 45 and `extern rpg_bar_ability, rpg_archetype` (skip any already declared; a duplicate `extern` is harmless to NASM).

- [ ] **Step 2: Implement.** Replace
```nasm
.use_ability:
    mov     edi, ebx
    lea     rsi, [rsp + F_EYE]
    lea     rdx, [rsp + F_DIR]
    call    abilities_use
.next_ability:
```
with
```nasm
.use_ability:
    mov     edi, ebx
    call    rpg_bar_ability
    test    eax, eax
    jns     .plain_ability              ; a bound ability keeps casting as an ability
    call    rpg_archetype
    cmp     eax, ARCH_MAGE
    jne     .plain_ability
    mov     edi, ebx                    ; a Mage's free slot holds a prepared spell
    lea     rsi, [rsp + F_EYE]
    lea     rdx, [rsp + F_DIR]
    call    spells_slot
    jmp     .next_ability
.plain_ability:
    mov     edi, ebx
    lea     rsi, [rsp + F_EYE]
    lea     rdx, [rsp + F_DIR]
    call    abilities_use
.next_ability:
```
`ebx` is callee-saved so the loop counter survives the calls. Seated in a plane or boat the existing code already skips ability 2 for the plane; a prepared spell on the other keys while seated is the same as abilities today (no extra rule).

Wait: `spells_slot` is also reachable seated in a vehicle, unlike the Cast key. Add before `call spells_slot`:
```nasm
    cmp     dword [plane_riding], 0
    jne     .next_ability
    cmp     dword [boat_riding], 0
    jne     .next_ability
```
(the Cast key's own rule: "seated in a plane or a boat: no spells").

- [ ] **Step 3: Build and verify.** `make -j 2>&1 | tail -3` clean (warning-free), `make test 2>&1 | tail -3` -> 0 failed. Behaviour is verified live in Task 5 (no headless input path exists for `frame_input.ability`; no test pins this routing, deliberately: it is wiring).

- [ ] **Step 4: Commit**: `runes: a Mage's free bar slot key prepares or casts`.

---

### Task 4: HUD

**Files:**
- Modify: `src/hud.asm` (externs line 37; `hud_abilities` ~1437-1441; new `hud_prepared` after `hud_abilities`; `hud_spells` ~1757-1760; string in rodata)

**Interfaces:**
- Consumes: `spells_prepared`, `spells_can_pay`, `spells_empty_slot`, `rpg_prepared`, `rpg_archetype`, `ui_item_icon_tint(edi id, esi x, edx y, ecx size, r8d rgba)`, `str_len`, `str_append`.

- [ ] **Step 1: Externs and string.** `extern spells_prepared, spells_can_pay, spells_empty_slot, rpg_prepared, rpg_archetype, str_len, str_append` (skip any already declared). In a string section of hud.asm: `s_prep_hint: db "  (an empty slot key prepares it)", 0`.

- [ ] **Step 2: `hud_abilities` hook.** Replace
```nasm
    test    eax, eax
    js      .label                      ; nothing bound: the backing and the key only
```
with
```nasm
    test    eax, eax
    jns     .bound
    mov     edi, r13d                   ; nothing bound: a prepared spell, else the backing and the key only
    lea     esi, [r15 + 2]
    lea     edx, [r12 + 3]
    call    hud_prepared
    jmp     .label
.bound:
```
(The code that followed, `cmp dword [game_mode], MODE_SURVIVAL` ..., is now under `.bound`.)

- [ ] **Step 3: `hud_prepared`**, after `hud_abilities`:
```nasm
; hud_prepared(edi slot, esi x, edx y): the runes prepared in a bar slot, drawn in the 16 x 16 icon box at
; (x, y) as up to four 8 px rune icons (2 x 2, rune order); red while the mana for the spell is short.
; Nothing for an empty slot or one that no longer resolves. Only the stored runes are drawn (not an
; implicit Ball)
; ebx = runes left to draw, r12d = x, r13d = y, r14d = icons so far, r15d = tint; frame: SPELLPLAN @0, slot @48
hud_prepared:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 56
    mov     [rsp + 48], edi
    mov     r12d, esi
    mov     r13d, edx
    lea     rsi, [rsp]
    call    spells_prepared
    test    eax, eax
    jz      .ret
    mov     r15d, WHITE
    mov     edi, [rsp + SPELLPLAN.cost]
    call    spells_can_pay
    test    eax, eax
    jnz     .paid
    mov     r15d, RGBA(255, 90, 90, 255)
.paid:
    mov     edi, [rsp + 48]
    call    rpg_prepared
    and     eax, [rsp + SPELLPLAN.runes]
    mov     ebx, eax
    xor     r14d, r14d
.icon:
    test    ebx, ebx
    jz      .ret
    cmp     r14d, 4
    jae     .ret
    bsf     eax, ebx
    btr     ebx, eax
    lea     edi, [rax + RUNE_FIRST]
    mov     esi, r14d
    and     esi, 1
    shl     esi, 3
    add     esi, r12d
    mov     edx, r14d
    shr     edx, 1
    shl     edx, 3
    add     edx, r13d
    mov     ecx, 8
    mov     r8d, r15d
    call    ui_item_icon_tint
    inc     r14d
    jmp     .icon
.ret:
    add     rsp, 56
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret
```

- [ ] **Step 4: The hint in `hud_spells`.** After `mov ebx, ecx` at `.write` and before `lea rdi, [rsp]` / `call ui_text_width`, insert (r12d = "casts something" is still live; ebx = colour):
```nasm
    test    r12d, r12d
    jz      .sized
    call    rpg_archetype
    cmp     eax, ARCH_MAGE
    jne     .sized
    call    spells_empty_slot
    test    eax, eax
    js      .sized                      ; no free slot: nothing to say
    lea     rdi, [rsp]
    call    str_len
    lea     rdi, [rsp + rax]
    lea     rsi, [s_prep_hint]
    call    str_append
    mov     byte [rax], 0
.sized:
```
Check `grep -n "^str_len" -B3 src/*.asm` first: if `str_len` does not return the length in `rax`, use `str_append` on the buffer end the way `spells_preview` does (`spells_preview` returns no end pointer, so fall back to scanning for the NUL).

- [ ] **Step 5: Build.** `make -j 2>&1 | tail -3` warning-free; `make test` 0 failed.

- [ ] **Step 6: Commit**: `runes: HUD draws prepared spells in the Mage's slots, with a hint`.

---

### Task 5: Live verification and docs

**Files:**
- Modify: `README.md` (the Runes/Mage section: grep `-n "rune" -i README.md`), `docs/superpowers/specs/2026-11-11-assemblycraft-runes-design.md` (one line pointing to the prepared-spells spec)

- [ ] **Step 1: Live check.** Read skills `assemblycraft-live-hud-verify-omabox` and `assemblycraft-gdb-live-driver` first. Launch the game as a Mage with Ball + Fire (path of the Mage), both layouts (hotbar-side slots and the narrow-GUI row). Verify, with screenshots:
  1. Hold Ball + Fire keys: preview shows the hint; press Q: no mana change, slot 0 shows two 8 px icons (Ball, Fire).
  2. Press Q again: a fire Ball flies, mana drops by 18, the slot empties.
  3. Prepare two slots, drain mana below the cost: the icons turn red; pressing the key dry-fires and the slot keeps its spell.
  4. Save, reload: the slots are still prepared.
  5. A Warrior's Q still fires its ability.
  Fix what the screenshots show before committing.

- [ ] **Step 2: Docs.** README: one short paragraph under the runes description: "A Mage's four bar keys hold prepared spells: stack runes and press an empty slot key to store the combination, press it again to cast it (mana is paid then) and empty the slot." Add to the runes spec's closing notes: "Prepared spells: see 2026-11-15-assemblycraft-prepared-spells-design.md."

- [ ] **Step 3: Final run and commit.** `make -j && make test 2>&1 | tail -3` -> 0 failed. Commit: `docs: prepared spells`.

---

## Self-review

- **Spec coverage:** prepare rules, refused empty stack, armed cleared, fire + re-resolve + pay at cast + empties, failed keeps slot, stacked runes ignored (Task 2 test); no discard, direct cast untouched (`spells_cast` wrapper, Task 2); save layout, old saves, `ext_reset` (Task 1); Mage-only and bound-ability guard (Task 3, and the spec amendment); HUD icons, red tint, hint (Task 4); tests (Tasks 1-2) and live check (Task 5). Non-Mage press reaching `abilities_use` is covered by the live check only (routing is wiring).
- **Placeholders:** none; the one conditional (`str_len` return) names its fallback.
- **Names:** `rpg_prepared`, `rpg_prepare_set`, `spells_cast_stack`, `spells_slot`, `spells_prepared`, `spells_can_pay`, `spells_empty_slot`, `hud_prepared`, `RPGEXT.prepared` are used identically across tasks.
