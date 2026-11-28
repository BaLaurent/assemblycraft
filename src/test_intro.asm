; test_intro.asm - the first steps (intro.asm): the five objectives in order with their banners, the
; objectives already met being passed, when they do not run, and the migration of older characters.
%include "common.inc"
default rel

global test_intro_steps, test_intro_skips, test_intro_inactive, test_rpg_load_v4_intro

extern intro_active, intro_on_block_mined, intro_on_crafted, intro_on_leader_talk
extern rpg_state, rpg_ext, rpg_reset, rpg_spend, rpg_load
extern inv_clear, inv_add, faction_reset, banner_text, str_eq
extern game_mode, net_role, settings

%define INTRO   rpg_state + RPGSAVE.intro

section .rodata
s_bench:    db "First steps: Craft a workbench", 0
s_elder:    db "First steps: Find the village Elder", 0
s_complete: db "First steps complete", 0

section .bss
alignb 16
hdr:        resb WORLD_HDR_SIZE

section .text

; fail unless byte %1 is %2
%macro EXPECT_B 2
    cmp     byte [%1], %2
    jne     .fail
%endmacro
; fail unless the banner is the zstr %1
%macro BANNER_IS 1
    lea     rdi, [banner_text]
    lea     rsi, [%1]
    call    str_eq
    test    eax, eax
    jz      .fail
%endmacro
; intro_on_block_mined(%1) / intro_on_crafted(%1)
%macro MINED 1
    mov     edi, %1
    call    intro_on_block_mined
%endmacro
%macro CRAFTED 1
    mov     edi, %1
    call    intro_on_crafted
%endmacro
%macro TEST_BEGIN 0
    push    rbx
    call    fixture
%endmacro
%macro TEST_END 0
    xor     ebx, ebx
    jmp     .out
.fail:
    mov     ebx, 1
.out:
    call    fixture
    mov     dword [game_mode], MODE_CREATIVE
    mov     eax, ebx
    pop     rbx
    ret
%endmacro

; fixture(): a fresh level-1 survival character offline with the first steps on, an empty pack, the
; starting standings, no banner
fixture:
    sub     rsp, 8
    mov     dword [game_mode], MODE_SURVIVAL
    mov     byte [net_role], NET_ROLE_OFF
    mov     dword [settings + SETTINGS.first_steps], 1
    call    rpg_reset
    call    inv_clear
    call    faction_reset
    mov     byte [banner_text], 0
    add     rsp, 8
    ret

; four logs (any wood) -> the workbench, with 10 XP and the banner naming it; the workbench -> the
; pickaxe; a wooden pickaxe -> the path; a path -> the leader; a leader -> done, "First steps complete"
test_intro_steps:
    TEST_BEGIN
    MINED   LOG
    MINED   STONE                       ; not a log
    MINED   PINE_LOG
    MINED   LOG
    EXPECT_B INTRO, INTRO_WOOD
    EXPECT_B rpg_state + RPGSAVE.intro_n, 3
    MINED   BIRCH_LOG
    EXPECT_B INTRO, INTRO_BENCH
    EXPECT_B rpg_state + RPGSAVE.intro_n, 0
    cmp     dword [rpg_state + RPGSAVE.xp], 10
    jne     .fail
    BANNER_IS s_bench
    CRAFTED WOOD_PICKAXE                ; not yet: the workbench comes first
    EXPECT_B INTRO, INTRO_BENCH
    CRAFTED CRAFTING_TABLE
    EXPECT_B INTRO, INTRO_PICK
    CRAFTED WOOD_PICKAXE
    EXPECT_B INTRO, INTRO_PATH
    mov     edi, ARCH_MAGE - 1          ; the Mage's path node
    call    rpg_spend
    cmp     eax, 1
    jne     .fail
    EXPECT_B INTRO, INTRO_LEADER
    call    intro_on_leader_talk
    EXPECT_B INTRO, INTRO_DONE
    BANNER_IS s_complete
    MINED   LOG                         ; done: nothing moves any more
    EXPECT_B INTRO, INTRO_DONE
    EXPECT_B rpg_state + RPGSAVE.intro_n, 0
    TEST_END

; with a workbench and a pickaxe in the pack and a path taken, the fourth log leads straight to the
; leader objective, whose banner names the Warrior's Elder
test_intro_skips:
    TEST_BEGIN
    mov     edi, CRAFTING_TABLE
    mov     esi, 1
    call    inv_add
    mov     edi, STONE_PICKAXE
    mov     esi, 1
    call    inv_add
    mov     edi, ARCH_WARRIOR - 1
    call    rpg_spend
    cmp     eax, 1
    jne     .fail
    EXPECT_B INTRO, INTRO_WOOD          ; the path objective was not the current one
    MINED   LOG
    MINED   LOG
    MINED   LOG
    MINED   LOG
    EXPECT_B INTRO, INTRO_LEADER
    BANNER_IS s_elder
    TEST_END

; in creative, for a guest, or switched off the first steps do not run and the hooks change nothing
test_intro_inactive:
    TEST_BEGIN
    call    intro_active
    cmp     eax, 1
    jne     .fail
    mov     dword [game_mode], MODE_CREATIVE
    call    check_idle
    test    eax, eax
    jnz     .fail
    call    fixture
    mov     byte [net_role], NET_ROLE_GUEST
    call    check_idle
    test    eax, eax
    jnz     .fail
    call    fixture
    mov     dword [settings + SETTINGS.first_steps], 0
    call    check_idle
    test    eax, eax
    jnz     .fail
    TEST_END

; check_idle() -> eax 0 when intro_active is 0 and four logs, a workbench and a leader leave the first
; steps where they were
check_idle:
    sub     rsp, 8
    call    intro_active
    test    eax, eax
    jnz     .bad
    MINED   LOG
    MINED   LOG
    MINED   LOG
    MINED   LOG
    CRAFTED CRAFTING_TABLE
    call    intro_on_leader_talk
    cmp     word [rpg_state + RPGSAVE.intro], 0 ; intro and intro_n
    jne     .bad
    xor     eax, eax
    jmp     .ret
.bad:
    mov     eax, 1
.ret:
    add     rsp, 8
    ret

; a version-4 character (no first steps then) skips them once it has levelled or touched the quest
; chain; a fresh one at level 1 starts them
test_rpg_load_v4_intro:
    TEST_BEGIN
    mov     edi, 7
    xor     esi, esi
    call    load_v4
    EXPECT_B INTRO, INTRO_DONE
    mov     edi, 1
    xor     esi, esi
    call    load_v4
    EXPECT_B INTRO, INTRO_WOOD
    mov     edi, 1
    mov     esi, 1                      ; the first quest accepted
    call    load_v4
    EXPECT_B INTRO, INTRO_DONE
    EXPECT_B rpg_ext + RPGEXT.version, RPGX_VERSION
    TEST_END

; load_v4(edi level, esi quest_state): rpg_load of a version-4 header at that level with nothing
; spent and the first quest in that state
load_v4:
    push    rbx
    push    r12
    sub     rsp, 8
    mov     ebx, edi
    mov     r12d, esi
    lea     rdi, [hdr]
    mov     ecx, WORLD_HDR_SIZE / 8
    xor     eax, eax
    rep     stosq
    mov     [hdr + WORLDHDR.rpg + RPGSAVE.level], bl
    mov     [hdr + WORLDHDR.rpg + RPGSAVE.quest_state], r12b
    mov     byte [hdr + WORLDHDR.rpgx + RPGEXT.version], 4
    mov     byte [hdr + WORLDHDR.rpgx + RPGEXT.kits], KIT_COMMON_BIT
    lea     rdi, [hdr]
    call    rpg_load
    add     rsp, 8
    pop     r12
    pop     rbx
    ret
