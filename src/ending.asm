; ending.asm - the ending (ST_ENDING): the first time the Fallen King falls in a world (WF_ENDING_SEEN
; not set yet, structures_boss_reward) ending_arm starts a 4-second countdown; once it runs out while
; the player plays on and lives, app.asm opens the ending: a page over the dimmed world that closes the
; story, shows the run's counters (RPGSAVE.stat_*) and the credits. Continue or Escape go back to play.
%include "common.inc"
%include "theme.inc"
default rel

global ending_arm, ending_step, ending_timer, screen_ending

extern ui_w, ui_h, ui_input, ui_rect, ui_panel, ui_text_ink_centered, ui_button
extern app_goto, app_state, app_entered, surv, rpg_state, rpg_title, str_append, i32_to_str

%define EN_W        300                 ; the page
%define EN_H        200
%define EN_ROW      10                  ; text rows from EN_TOP, centred
%define EN_TOP      16
%define EN_BTN_Y    174

section .rodata
align 4
f_delay:    dd 4.0                      ; seconds from the King's fall to the ending
s_l1:       db "The Fallen King is no more.", 0
s_l2:       db "The crypt is silent and the roads are safe.", 0
s_l3:       db "For a while.", 0
s_level:    db ", level ", 0
s_time:     db "Time played: ", 0
s_h:        db "h ", 0
s_m:        db "m", 0
s_kills:    db "Monsters slain: ", 0
s_deaths:   db "Deaths: ", 0
s_blocks:   db "Blocks mined: ", 0
s_game:     db "AssemblyCraft", 0
s_written:  db "Written entirely in x86-64 assembly", 0
s_by:       db "A game by Laurent Baaziz", 0
s_help:     db "with a fair bit of help from Claude", 0
s_thanks:   db "Thank you for playing.", 0
s_continue: db "Continue", 0

section .bss
align 4
ending_timer: resd 1                    ; seconds left before the ending opens, 0 = not armed
line_buf:   resb 96

section .text

; ending_arm(): the ending opens in f_delay seconds of play
ending_arm:
    movss   xmm0, [f_delay]
    movss   [ending_timer], xmm0
    ret

; ending_step(xmm0 dt) -> eax 1 when the ending is due now (the caller opens ST_ENDING): an armed
; countdown runs only while the player plays (ST_PLAYING) and lives. Leaf.
ending_step:
    xor     eax, eax
    xorps   xmm2, xmm2
    movss   xmm1, [ending_timer]
    comiss  xmm1, xmm2
    jbe     .ret
    cmp     dword [app_state], ST_PLAYING
    jne     .ret
    cmp     dword [surv + SURVIVAL.dead], 0
    jne     .ret
    subss   xmm1, xmm0
    movss   [ending_timer], xmm1
    comiss  xmm1, xmm2
    ja      .ret
    mov     dword [ending_timer], 0
    inc     eax
.ret:
    ret

%macro LINE 2                           ; zstr, rgba: one centred row at r13d, then the next row
    lea     rdi, [%1]
    mov     ecx, %2
    call    row
%endmacro
%macro GAP 0                            ; an empty row
    add     r13d, EN_ROW
%endmacro

; screen_ending(): the page, its lines and Continue
; r12d = the page's centre x, r13d = y of the next row, r14d = the page's top, r15 = write cursor
screen_ending:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 8
    mov     dword [app_entered], 0
    xor     edi, edi                    ; the veil over the world
    xor     esi, esi
    mov     edx, [ui_w]
    mov     ecx, [ui_h]
    mov     r8d, C_DIM
    call    ui_rect
    mov     eax, [ui_h]
    sub     eax, EN_H
    sar     eax, 1
    xor     ecx, ecx
    cmp     eax, ecx
    cmovl   eax, ecx
    mov     r14d, eax
    mov     r12d, [ui_w]
    shr     r12d, 1
    lea     edi, [r12 - EN_W / 2]
    mov     esi, r14d
    mov     edx, EN_W
    mov     ecx, EN_H
    call    ui_panel
    lea     r13d, [r14 + EN_TOP]
    LINE    s_l1, C_RUBRIC
    LINE    s_l2, C_INK
    LINE    s_l3, C_INK
    GAP
    call    rpg_title                   ; "<title>, level <N>"
    lea     rdi, [line_buf]
    mov     rsi, rax
    call    str_append
    mov     rdi, rax
    lea     rsi, [s_level]
    call    str_append
    movzx   edi, byte [rpg_state + RPGSAVE.level]
    mov     rsi, rax
    call    i32_to_str
    mov     byte [rax], 0
    LINE    line_buf, C_INK
    lea     rdi, [line_buf]             ; "Time played: <H>h <MM>m"
    lea     rsi, [s_time]
    call    str_append
    mov     r15, rax
    mov     eax, [rpg_state + RPGSAVE.stat_play]
    xor     edx, edx
    mov     ecx, 3600
    div     ecx
    mov     ebx, edx                    ; seconds into the hour
    mov     edi, eax
    mov     rsi, r15
    call    i32_to_str
    mov     rdi, rax
    lea     rsi, [s_h]
    call    str_append
    mov     r15, rax
    mov     eax, ebx
    xor     edx, edx
    mov     ecx, 60
    div     ecx                         ; minutes
    cmp     eax, 10
    jae     .minutes
    mov     byte [r15], '0'
    inc     r15
.minutes:
    mov     edi, eax
    mov     rsi, r15
    call    i32_to_str
    mov     rdi, rax
    lea     rsi, [s_m]
    call    str_append
    mov     byte [rax], 0
    LINE    line_buf, C_INK
    lea     rsi, [s_kills]
    mov     edi, [rpg_state + RPGSAVE.stat_kills]
    call    count_line
    LINE    line_buf, C_INK
    lea     rsi, [s_deaths]
    movzx   edi, word [rpg_state + RPGSAVE.stat_deaths]
    call    count_line
    LINE    line_buf, C_INK
    lea     rsi, [s_blocks]
    mov     edi, [rpg_state + RPGSAVE.stat_blocks]
    call    count_line
    LINE    line_buf, C_INK
    GAP
    LINE    s_game, C_GOLD_DEEP
    LINE    s_written, C_INK
    LINE    s_by, C_INK
    LINE    s_help, C_INK
    LINE    s_thanks, C_INK
    lea     rdi, [s_continue]
    lea     esi, [r12 - 59]
    lea     edx, [r14 + EN_BTN_Y]
    mov     ecx, 118
    mov     r8d, 1
    call    ui_button
    test    eax, eax
    jnz     .back
    cmp     dword [ui_input + UIINPUT.escape], 0
    je      .ret
.back:
    mov     edi, ST_PLAYING
    call    app_goto
.ret:
    add     rsp, 8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; row(rdi zstr, ecx rgba): screen_ending's helper: the text centred on r12d at r13d, and r13d moves to
; the next row (r12d, r13d are screen_ending's, kept: callee-saved)
row:
    sub     rsp, 8
    mov     esi, r12d
    mov     edx, r13d
    mov     r8d, 1
    call    ui_text_ink_centered
    add     r13d, EN_ROW
    add     rsp, 8
    ret

; count_line(rsi label, edi n): "<label><n>" (n unsigned) into line_buf
count_line:
    push    rbx
    mov     ebx, edi
    lea     rdi, [line_buf]
    call    str_append
    mov     rsi, rax
    mov     edi, ebx
    call    u32_to_str
    mov     byte [rax], 0
    pop     rbx
    ret

; u32_to_str(edi n, rsi dst) -> rax end: i32_to_str for the unsigned counters (a saturated one must not
; print negative): a value over 2^31 - 1 prints as 2147483647
u32_to_str:
    test    edi, edi
    jns     i32_to_str
    mov     edi, 0x7FFFFFFF
    jmp     i32_to_str
