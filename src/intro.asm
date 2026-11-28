; intro.asm - the first steps: five objectives that walk a new survival character from the first
; logs to the leader of the faction its path belongs to (RPGSAVE.intro, INTRO_*; RPGSAVE.intro_n
; counts the logs). They show on the HUD's quest note (hud_quest) and are switched off in Settings
; (SETTINGS.first_steps); creative worlds and multiplayer guests have none. Every objective met
; gives 10 XP, the quest sound and a banner naming the next; objectives the character already meets
; are passed silently. Talking to a leader ends the first steps at any objective.
%include "common.inc"
default rel

global intro_active, intro_skip_done, intro_title, intro_goal, intro_home_faction
global intro_on_block_mined, intro_on_crafted, intro_on_path_chosen, intro_on_leader_talk

extern rpg_state, rpg_add_xp, rpg_archetype, inv_count, audio_play, hud_banner
extern str_append, key_name, settings, game_mode, net_role, path_faction, faction_names

%define INTRO_LOGS 4                    ; logs the first objective asks for
%define INTRO_XP   10                   ; XP for each objective met

section .rodata
align 4
f_vol_quest: dd 0.6
pickaxes:    db WOOD_PICKAXE, STONE_PICKAXE, IRON_PICKAXE, GOLD_PICKAXE, DIAMOND_PICKAXE, 0
s_prefix:    db "First steps: ", 0
s_complete:  db "First steps complete", 0
s_wood:      db "Gather wood", 0
s_bench:     db "Craft a workbench", 0
s_pick:      db "Craft a pickaxe", 0
s_path_a:    db "Choose a path in your grimoire (", 0
s_path_b:    db ")", 0
s_elder:     db "Find the village Elder", 0
s_any_elder: db "Find a village Elder", 0
s_find_a:    db "Find the ", 0
s_find_b:    db " leader", 0
align 8
fixed_titles: dq s_wood, s_bench, s_pick ; INTRO_WOOD .. INTRO_PICK

section .text

; intro_active() -> eax 1 while the first steps run: survival, not a guest, switched on, not done.
; Leaf: only eax changes.
intro_active:
    xor     eax, eax
    cmp     dword [game_mode], MODE_SURVIVAL
    jne     .ret
    cmp     byte [net_role], NET_ROLE_GUEST
    je      .ret
    cmp     dword [settings + SETTINGS.first_steps], 0
    je      .ret
    cmp     byte [rpg_state + RPGSAVE.intro], INTRO_DONE
    jae     .ret
    inc     eax
.ret:
    ret

; intro_home_faction() -> eax the faction whose leader the last objective points at: the one the
; character's archetype belongs to (the Villagers while it has none)
intro_home_faction:
    sub     rsp, 8
    call    rpg_archetype
    lea     rcx, [path_faction]
    movzx   eax, byte [rcx + rax]
    add     rsp, 8
    ret

; intro_title(rdi dst, esi fallback) -> rax end: the title of the current objective at dst,
; NUL-terminated (rax points at the NUL). The path objective names the grimoire's key. The last one
; reads "Find the village Elder" for the Villagers, "Find the <Faction> leader" for the others, and
; "Find a village Elder" when fallback is set (no camp of that faction is near: the home scan settled
; on a village).
; rbx = write cursor, r12d = fallback, then the faction
intro_title:
    push    rbx
    push    r12
    sub     rsp, 8
    mov     rbx, rdi
    mov     r12d, esi
    movzx   eax, byte [rpg_state + RPGSAVE.intro]
    cmp     eax, INTRO_PATH
    je      .path
    ja      .leader
    lea     rcx, [fixed_titles]
    mov     rsi, [rcx + rax*8]
    mov     rdi, rbx
    jmp     .last
.path:
    mov     rdi, rbx
    lea     rsi, [s_path_a]
    call    str_append
    mov     edi, [settings + SETTINGS.keys + 4*BIND_SKILLS]
    mov     rsi, rax
    call    key_name
    mov     rdi, rax
    lea     rsi, [s_path_b]
    jmp     .last
.leader:
    call    intro_home_faction
    mov     rdi, rbx
    lea     rsi, [s_elder]
    test    eax, eax
    jz      .last
    lea     rsi, [s_any_elder]
    test    r12d, r12d
    jnz     .last
    mov     r12d, eax
    lea     rsi, [s_find_a]
    call    str_append
    lea     rcx, [faction_names]
    mov     rsi, [rcx + r12*8]
    mov     rdi, rax
    call    str_append
    mov     rdi, rax
    lea     rsi, [s_find_b]
.last:
    call    str_append
    mov     byte [rax], 0
    add     rsp, 8
    pop     r12
    pop     rbx
    ret

; intro_goal() -> eax the goal of the current objective (0: none to count), edx the progress toward
; it. Leaf.
intro_goal:
    movzx   ecx, byte [rpg_state + RPGSAVE.intro]
    xor     eax, eax
    xor     edx, edx
    cmp     ecx, INTRO_WOOD
    jne     .one
    mov     eax, INTRO_LOGS
    movzx   edx, byte [rpg_state + RPGSAVE.intro_n]
    ret
.one:
    cmp     ecx, INTRO_LEADER
    jae     .ret
    inc     eax
.ret:
    ret

; intro_skip_done(): while the first steps run, the objectives the character already meets are
; passed silently (a world entered again, a pickaxe found before the workbench was made)
intro_skip_done:
    sub     rsp, 8
    call    intro_active
    test    eax, eax
    jz      .ret
    call    skip_met
.ret:
    add     rsp, 8
    ret

; skip_met(): passes the objectives already met: a workbench in the pack, a pickaxe in the pack, a
; path taken
skip_met:
    sub     rsp, 8
.loop:
    movzx   eax, byte [rpg_state + RPGSAVE.intro]
    cmp     eax, INTRO_BENCH
    je      .bench
    cmp     eax, INTRO_PICK
    je      .pick
    cmp     eax, INTRO_PATH
    jne     .ret
    call    rpg_archetype
    jmp     .met
.bench:
    mov     edi, CRAFTING_TABLE
    call    inv_count
    jmp     .met
.pick:
    call    has_pickaxe
.met:
    test    eax, eax
    jz      .ret
    inc     byte [rpg_state + RPGSAVE.intro]
    mov     byte [rpg_state + RPGSAVE.intro_n], 0
    jmp     .loop
.ret:
    add     rsp, 8
    ret

; has_pickaxe() -> eax 1 when the pack holds a pickaxe of any tier
has_pickaxe:
    push    rbx
    lea     rbx, [pickaxes]
.l:
    movzx   edi, byte [rbx]
    test    edi, edi
    jz      .no
    call    inv_count
    test    eax, eax
    jnz     .yes
    inc     rbx
    jmp     .l
.no:
    xor     eax, eax
    pop     rbx
    ret
.yes:
    mov     eax, 1
    pop     rbx
    ret

; intro_advance(): the current objective is met: the next one (passing those already met), 10 XP,
; the quest sound and "First steps: <title>", or "First steps complete" after the last
; frame: [rsp] the banner text (80)
intro_advance:
    sub     rsp, 88
    inc     byte [rpg_state + RPGSAVE.intro]
    mov     byte [rpg_state + RPGSAVE.intro_n], 0
    call    skip_met
    mov     edi, INTRO_XP
    call    rpg_add_xp
    mov     edi, SND_QUEST
    movss   xmm0, [f_vol_quest]
    call    audio_play
    lea     rdi, [s_complete]
    cmp     byte [rpg_state + RPGSAVE.intro], INTRO_DONE
    jae     .banner
    mov     rdi, rsp
    lea     rsi, [s_prefix]
    call    str_append
    mov     rdi, rax
    xor     esi, esi
    call    intro_title
    mov     rdi, rsp
.banner:
    mov     esi, RGBA(255, 215, 60, 255)
    call    hud_banner
    add     rsp, 88
    ret

; intro_on_block_mined(edi block): a block was harvested: a log of any wood counts toward the first
; objective
intro_on_block_mined:
    push    rbx
    mov     ebx, edi
    call    intro_active
    test    eax, eax
    jz      .ret
    cmp     byte [rpg_state + RPGSAVE.intro], INTRO_WOOD
    jne     .ret
    cmp     ebx, LOG
    je      .log
    cmp     ebx, PINE_LOG
    je      .log
    cmp     ebx, BIRCH_LOG
    jne     .ret
.log:
    inc     byte [rpg_state + RPGSAVE.intro_n]
    cmp     byte [rpg_state + RPGSAVE.intro_n], INTRO_LOGS
    jb      .ret
    call    intro_advance
.ret:
    pop     rbx
    ret

; intro_on_crafted(edi item): an item was taken from the crafting grid: the workbench and the pickaxe
; objectives
intro_on_crafted:
    push    rbx
    mov     ebx, edi
    call    intro_active
    test    eax, eax
    jz      .ret
    movzx   eax, byte [rpg_state + RPGSAVE.intro]
    cmp     eax, INTRO_BENCH
    jne     .pick
    cmp     ebx, CRAFTING_TABLE
    je      .advance
    jmp     .ret
.pick:
    cmp     eax, INTRO_PICK
    jne     .ret
    lea     rcx, [pickaxes]
.l:
    movzx   eax, byte [rcx]
    test    eax, eax
    jz      .ret
    cmp     eax, ebx
    je      .advance
    inc     rcx
    jmp     .l
.advance:
    call    intro_advance
.ret:
    pop     rbx
    ret

; intro_on_path_chosen(): the character took a path (rpg_spend): the grimoire objective
intro_on_path_chosen:
    sub     rsp, 8
    call    intro_active
    test    eax, eax
    jz      .ret
    cmp     byte [rpg_state + RPGSAVE.intro], INTRO_PATH
    jne     .ret
    call    intro_advance
.ret:
    add     rsp, 8
    ret

; intro_on_leader_talk(): a faction leader (or the village Elder) speaks with the character: the
; first steps end, with the last objective's reward and banner when that was the one running
intro_on_leader_talk:
    sub     rsp, 8
    call    intro_active
    test    eax, eax
    jz      .ret
    cmp     byte [rpg_state + RPGSAVE.intro], INTRO_LEADER
    je      .advance
    mov     byte [rpg_state + RPGSAVE.intro], INTRO_DONE
    jmp     .ret
.advance:
    call    intro_advance
.ret:
    add     rsp, 8
    ret
