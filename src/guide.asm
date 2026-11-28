; guide.asm - How to Play (ST_HELP, from the pause menu): five pages of help on a parchment panel.
; Page 0 lists the main bindings with the keys bound now; pages 1-4 are word-wrapped text in which
; the bytes 1, 2 and 3 stand for the names of the Inventory, Grimoire and Cast keys. "<" and ">"
; turn the pages; Back and Escape return to the pause menu.
%include "common.inc"
%include "theme.inc"
default rel

global screen_help

extern ui_input, ui_text_ink, ui_text_ink_centered, ui_button
extern panel_begin, wrap_next, s_px, s_py
extern app_goto, app_entered, settings, key_name, str_append

%define HP_W        300                 ; the panel
%define HP_H        176
%define HP_PAGES    5
%define HP_TEXT_X   10                  ; body text: left edge, width, first row and row height
%define HP_TEXT_W   280
%define HP_TEXT_Y   28
%define HP_ROW      10
%define HP_BTN_Y    150
%define HP_COLUMN   140                 ; the controls page: the second column's offset
%define HP_CTRL_ROWS 6

section .rodata
s_ribbon:   db "How to Play", 0
s_prev:     db "<", 0
s_next:     db ">", 0
s_back:     db "Back", 0
s_colon:    db ": ", 0
t_controls: db "Controls", 0
t_survival: db "Survival", 0
t_crafting: db "Crafting", 0
t_paths:    db "Paths and runes", 0
t_peoples:  db "Peoples and quests", 0
s_mouse_l:  db "Left mouse: attack, mine", 0
s_mouse_r:  db "Right mouse: use, place, talk", 0
s_esc:      db "Esc: pause", 0
p_survival:
    db "Your vials show health, hunger, mana and stamina. Eat to refill hunger. At 18 or more you are "
    db "well fed: health slowly returns. At 6 or less you cannot sprint. At zero you starve. Sleep in a "
    db "bed to set where you wake after death. Dying empties your XP bar. Well fed also speeds stamina and "
    db "mana; hungry slows them.", 0
p_crafting:
    db "Open your pack with ", 1, " for a small crafting grid. A workbench gives the full grid and a "
    db "furnace smelts ore. The recipe book in your pack lists what you can make: click a recipe to lay "
    db "it out, then take the result.", 0
p_paths:
    db "Each level gives a skill point and three attribute points. Open the grimoire with ", 2, " and "
    db "spend your first point on a path: Warrior, Mage, Archer, Rogue or Marksman. Your first path "
    db "decides which people welcome you. Warriors, Archers, Rogues and Marksmen learn abilities; the "
    db "Mage's grimoire teaches runes. Anyone casts the runes they know, from the grimoire or from Rune "
    db "items: hold or tap up to four rune keys, then press ", 3, ".", 0
p_peoples:
    db "Villagers, Bandits, the Ashen Cult, Beastfolk and Stonekin each have camps or villages. Killing "
    db "their folk lowers your standing; tribute at their shrines and helping in events raises it. A "
    db "leader who will speak to you gives quests. Traders deal with friends. The quests lead to the "
    db "Fallen King.", 0
; the bindings of the controls page, in its order (two columns of HP_CTRL_ROWS), and their short names
; there (the Controls page's own names are too long for two columns)
control_binds:
    db BIND_FORWARD, BIND_BACK, BIND_LEFT, BIND_RIGHT, BIND_JUMP, BIND_SNEAK
    db BIND_SPRINT, BIND_DODGE, BIND_INVENTORY, BIND_SKILLS, BIND_CAST, BIND_RELOAD
%define HP_CONTROLS 12
c_forward:  db "Forward", 0
c_back:     db "Back", 0
c_left:     db "Left", 0
c_right:    db "Right", 0
c_jump:     db "Jump", 0
c_sneak:    db "Sneak", 0
c_sprint:   db "Sprint", 0
c_dodge:    db "Dodge", 0
c_pack:     db "Inventory", 0
c_grimoire: db "Grimoire", 0
c_cast:     db "Cast", 0
c_reload:   db "Reload", 0
; the binding whose key name stands in for marker byte 1, 2, 3
marker_binds: db BIND_INVENTORY, BIND_SKILLS, BIND_CAST
align 8
control_labels: dq c_forward, c_back, c_left, c_right, c_jump, c_sneak
                dq c_sprint, c_dodge, c_pack, c_grimoire, c_cast, c_reload
page_titles: dq t_controls, t_survival, t_crafting, t_paths, t_peoples
page_texts:  dq 0, p_survival, p_crafting, p_paths, p_peoples

section .bss
help_page:  resd 1                      ; 0 .. HP_PAGES - 1; back to 0 each time the screen opens
text_buf:   resb 768                    ; the page with its key names put in
row_buf:    resb 128

section .text

%macro ENTER_FRAME 1                    ; frame with %1 bytes of locals (%1 = 8 mod 16)
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, %1
%endmacro
%macro LEAVE_FRAME 1
    add     rsp, %1
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret
%endmacro
%macro TXTL 4                           ; zstr, x, y, rgba (1x ink, left aligned)
    lea     rdi, [%1]
    mov     esi, %2
    mov     edx, %3
    mov     ecx, %4
    mov     r8d, 1
    call    ui_text_ink
%endmacro

; screen_help(): the page, its title and the buttons
; r12d, r13d = panel origin, rbx = text left to wrap, r14d = y of the next row
screen_help:
    ENTER_FRAME 8
    cmp     dword [app_entered], 0
    je      .drawn
    mov     dword [app_entered], 0
    mov     dword [help_page], 0
.drawn:
    mov     edi, HP_W
    mov     esi, HP_H
    lea     rdx, [s_ribbon]
    call    panel_begin
    mov     r12d, [s_px]
    mov     r13d, [s_py]
    mov     eax, [help_page]
    lea     rcx, [page_titles]
    mov     rdi, [rcx + rax*8]
    lea     esi, [r12 + HP_W / 2]
    lea     edx, [r13 + 12]
    mov     ecx, C_RUBRIC
    mov     r8d, 1
    call    ui_text_ink_centered
    cmp     dword [help_page], 0
    jne     .text
    call    draw_controls
    jmp     .buttons
.text:
    mov     eax, [help_page]
    lea     rcx, [page_texts]
    mov     rdi, [rcx + rax*8]
    call    expand_page
    lea     rbx, [text_buf]
    lea     r14d, [r13 + HP_TEXT_Y]
.row:
    mov     rdi, rbx
    mov     esi, HP_TEXT_W
    lea     rdx, [row_buf]
    call    wrap_next
    test    rax, rax
    jz      .buttons
    mov     rbx, rax
    lea     eax, [r12 + HP_TEXT_X]
    TXTL    row_buf, eax, r14d, C_INK
    add     r14d, HP_ROW
    jmp     .row
.buttons:
    xor     r8d, r8d
    cmp     dword [help_page], 0
    seta    r8b
    lea     rdi, [s_prev]
    lea     esi, [r12 + 8]
    lea     edx, [r13 + HP_BTN_Y]
    mov     ecx, 30
    call    ui_button
    test    eax, eax
    jz      .no_prev
    dec     dword [help_page]
.no_prev:
    xor     r8d, r8d
    cmp     dword [help_page], HP_PAGES - 1
    setb    r8b
    lea     rdi, [s_next]
    lea     esi, [r12 + 42]
    lea     edx, [r13 + HP_BTN_Y]
    mov     ecx, 30
    call    ui_button
    test    eax, eax
    jz      .no_next
    inc     dword [help_page]
.no_next:
    lea     rdi, [s_back]
    lea     esi, [r12 + 174]
    lea     edx, [r13 + HP_BTN_Y]
    mov     ecx, 118
    mov     r8d, 1
    call    ui_button
    test    eax, eax
    jnz     .back
    cmp     dword [ui_input + UIINPUT.escape], 0
    je      .ret
.back:
    mov     edi, ST_PAUSED
    call    app_goto
.ret:
    LEAVE_FRAME 8

; draw_controls(): the controls page: "<binding>: <key>" for control_binds in two columns, then the
; mouse and Escape lines under them (panel origin in s_px, s_py)
; ebx = entry, r12d = x, r13d = y, r14 = write cursor
draw_controls:
    ENTER_FRAME 8
    xor     ebx, ebx
.entry:
    lea     rcx, [control_binds]
    movzx   r15d, byte [rcx + rbx]      ; the binding
    lea     rcx, [control_labels]
    mov     rsi, [rcx + rbx*8]
    lea     rdi, [row_buf]
    call    str_append
    mov     rdi, rax
    lea     rsi, [s_colon]
    call    str_append
    mov     edi, [settings + SETTINGS.keys + r15*4]
    mov     rsi, rax
    call    key_name
    mov     eax, ebx                    ; column ebx / HP_CTRL_ROWS, row ebx % HP_CTRL_ROWS
    xor     edx, edx
    mov     ecx, HP_CTRL_ROWS
    div     ecx
    imul    r12d, eax, HP_COLUMN
    add     r12d, [s_px]
    add     r12d, HP_TEXT_X
    imul    r13d, edx, HP_ROW
    add     r13d, [s_py]
    add     r13d, HP_TEXT_Y
    TXTL    row_buf, r12d, r13d, C_INK
    inc     ebx
    cmp     ebx, HP_CONTROLS
    jb      .entry
    mov     r12d, [s_px]
    add     r12d, HP_TEXT_X
    mov     r13d, [s_py]
    add     r13d, HP_TEXT_Y + HP_CTRL_ROWS * HP_ROW + 4
    TXTL    s_mouse_l, r12d, r13d, C_INK
    add     r13d, HP_ROW
    TXTL    s_mouse_r, r12d, r13d, C_INK
    add     r13d, HP_ROW
    TXTL    s_esc, r12d, r13d, C_INK
    LEAVE_FRAME 8

; expand_page(rdi text): text into text_buf with each marker byte 1..3 replaced by the name of the key
; bound to marker_binds[byte - 1]
; rbx = read cursor, r12 = write cursor
expand_page:
    push    rbx
    push    r12
    sub     rsp, 8
    mov     rbx, rdi
    lea     r12, [text_buf]
.l:
    movzx   eax, byte [rbx]
    inc     rbx
    cmp     eax, 3
    jbe     .marker
    mov     [r12], al
    inc     r12
    jmp     .l
.marker:
    test    eax, eax
    jz      .done
    lea     rcx, [marker_binds - 1]
    movzx   eax, byte [rcx + rax]
    mov     edi, [settings + SETTINGS.keys + rax*4]
    mov     rsi, r12
    call    key_name
    mov     r12, rax
    jmp     .l
.done:
    mov     byte [r12], 0
    add     rsp, 8
    pop     r12
    pop     rbx
    ret
