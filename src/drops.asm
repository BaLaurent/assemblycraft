; drops.asm - items lying in the world: they pop out of broken blocks and dead pigs, fall,
; slide to a stop, spin and bob, and are picked up when the player walks over them.
; Drops are not saved with the world and live in local coordinates: drops_shift follows the
; origin, drops_remove_box removes the drops of a column that unloads.
; In multiplayer the host owns the drops: a guest only stages what it makes in the last slot (net_drop_flush sends it), the
; host gives a remote player what he walks over (net_give_out), and the snapshots show the guests the host's.
%include "common.inc"
%include "gl.inc"
default rel

global drops, drops_clear, drops_spawn, drops_toss, drops_step, drops_render
global drops_shift, drops_remove_box

extern player, player_eye, player_forward, world_is_solid, rng_next, sincos_deg
extern inv_add_dmg, audio_play, surv, item_max_stack, item_model_draw, item_model_is_block
extern light_bind_at, light_bind_index, gear_rarity, gear_rarity_color
extern glIsEnabled, glGetFloatv
extern net_role, net_peers, net_give_out, net_drop_flush

%define DESPAWN_STEPS 18000             ; 5 minutes
%define SPAWN_DELAY   10                ; steps before a fresh drop can be picked up
%define TOSS_DELAY    40
%define GL_CURRENT_COLOR 0x0B00

section .rodata
align 4
c_dt:        dd 0.016666668
c_gravity:   dd 0.33333334              ; 20 blocks/s^2 per step
c_vy_min:    dd -30.0
c_pop_vy:    dd 3.0
c_scatter:   dd 0.0078125               ; (rng & 255) / 128 - 1 -> +-1 block/s
c_one:       dd 1.0
c_ground_fr: dd 0.6
c_air_fr:    dd 0.98
c_top:       dd 0.25                    ; head room checked when rising
c_step_y:    dd 0.1
c_out_y:     dd -8.0
c_pick_r2:   dd 1.0                     ; horizontal pickup radius^2
c_pick_lo:   dd -0.6                    ; drop y - player y window
c_pick_hi:   dd 1.9
c_pop_vol:   dd 0.35
c_toss_spd:  dd 5.0
c_toss_up:   dd 1.5
c_toss_dy:   dd -0.3
c_lift:      dd 0.2                     ; model centre above the drop's bottom
c_bob:       dd 0.08
c_bob_rate:  dd 3.0                     ; degrees per step
c_spin_rate: dd 2.0
c_block_sc:  dd 0.25
c_item_sc:   dd 0.45
c_stack_off: dd 0.25                    ; second copy of a stack, in model units
c_light_dy:  dd 0.25                    ; the light is sampled this far above the drop's bottom
c_inv255:    dd 0.003921569             ; 1 / 255
c_beam_a:    dd 0.5                     ; beam alpha
; the 8 corners of a rarity beam, relative to the drop: two crossed vertical quads, 0.06 wide
; and 1.6 tall (x-y plane, then z-y plane)
beam_offsets:
    dd -0.03, 0.0, 0.0,   0.03, 0.0, 0.0,   0.03, 1.6, 0.0,  -0.03, 1.6, 0.0
    dd 0.0, 0.0, -0.03,   0.0, 0.0, 0.03,   0.0, 1.6, 0.03,   0.0, 1.6, -0.03

section .bss
alignb 16
drops:       resb MAX_DROPS * DROP_size
drops_end:
beam_rar:    resb MAX_DROPS             ; rarity of each drop for the beam pass, 0 = no beam

section .text

; drops_clear()
drops_clear:
    lea     rdi, [drops]
    mov     ecx, MAX_DROPS * DROP_size
    xor     eax, eax
    rep     stosb
    ret

; scatter() -> xmm0 random speed in [-1, 1)
scatter:
    sub     rsp, 8
    call    rng_next
    and     eax, 255
    cvtsi2ss xmm0, eax
    mulss   xmm0, [c_scatter]
    subss   xmm0, [c_one]
    add     rsp, 8
    ret

; drops_spawn(edi id, esi count, edx dmg, xmm0 x, xmm1 y, xmm2 z) -> eax index or -1.
; Pops upward with a small random horizontal speed. When every slot is used the oldest
; drop is replaced.
drops_spawn:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 16
    movss   [rsp], xmm0
    movss   [rsp + 4], xmm1
    movss   [rsp + 8], xmm2
    mov     eax, -1
    cmp     edi, NUM_ITEMS
    jae     .ret
    test    esi, esi
    jz      .ret
    cmp     byte [item_max_stack + rdi], 0
    je      .ret
    mov     r12d, edi
    mov     r13d, esi
    mov     r14d, edx
    lea     r8, [drops_end]             ; the slots a drop may take
    cmp     byte [net_role], NET_ROLE_OFF
    je      .search
    cmp     byte [net_role], NET_ROLE_GUEST
    je      .stage
    sub     r8, DROP_size               ; the host leaves the last slot to a guest's staging (snapshots never touch it)
.search:
    lea     rbx, [drops]                ; first free slot, else the oldest
    lea     rcx, [drops]
    mov     edx, -1                     ; oldest age seen
.find:
    cmp     byte [rcx + DROP.id], 0
    je      .free
    mov     eax, [rcx + DROP.age]
    cmp     eax, edx
    jle     .next
    mov     edx, eax
    mov     rbx, rcx
.next:
    add     rcx, DROP_size
    cmp     rcx, r8
    jb      .find
    jmp     .fill
.free:
    mov     rbx, rcx
    jmp     .fill
.stage:                                 ; a guest only stages its drop, in the last slot: the host makes the real one
    call    net_drop_flush              ; eax 1 once the slot is free (what was staged before has been sent)
    test    eax, eax
    jnz     .staged
    mov     eax, -1                     ; it could not be sent: this drop is not made, the staged one is kept
    jmp     .ret
.staged:
    lea     rbx, [drops + (MAX_DROPS - 1) * DROP_size]
.fill:
    mov     eax, [rsp]
    mov     [rbx + DROP.x], eax
    mov     eax, [rsp + 4]
    mov     [rbx + DROP.y], eax
    mov     eax, [rsp + 8]
    mov     [rbx + DROP.z], eax
    call    scatter
    movss   [rbx + DROP.vx], xmm0
    call    scatter
    movss   [rbx + DROP.vz], xmm0
    mov     eax, [c_pop_vy]
    mov     [rbx + DROP.vy], eax
    mov     dword [rbx + DROP.age], 0
    mov     dword [rbx + DROP.delay], SPAWN_DELAY
    mov     [rbx + DROP.id], r12b
    mov     ecx, 255
    cmp     r13d, ecx
    cmova   r13d, ecx
    mov     [rbx + DROP.count], r13b
    mov     [rbx + DROP.dmg], r14w
    mov     rax, rbx
    lea     rcx, [drops]
    sub     rax, rcx
    xor     edx, edx
    mov     ecx, DROP_size
    div     ecx
.ret:
    add     rsp, 16
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; drops_toss(edi id, esi count, edx dmg): thrown forward from just under the player's eyes
drops_toss:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 40                     ; [rsp] eye[3], [rsp+12] dir[3]
    mov     ebx, edi
    mov     r12d, esi
    mov     r13d, edx
    mov     rdi, rsp
    call    player_eye
    lea     rdi, [rsp + 12]
    call    player_forward
    mov     edi, ebx
    mov     esi, r12d
    mov     edx, r13d
    movss   xmm0, [rsp]
    movss   xmm1, [rsp + 4]
    addss   xmm1, [c_toss_dy]
    movss   xmm2, [rsp + 8]
    call    drops_spawn
    test    eax, eax
    js      .ret
    imul    eax, eax, DROP_size
    lea     rcx, [drops]
    add     rcx, rax
    movss   xmm0, [rsp + 12]
    mulss   xmm0, [c_toss_spd]
    movss   [rcx + DROP.vx], xmm0
    movss   xmm0, [rsp + 16]
    mulss   xmm0, [c_toss_spd]
    addss   xmm0, [c_toss_up]
    movss   [rcx + DROP.vy], xmm0
    movss   xmm0, [rsp + 20]
    mulss   xmm0, [c_toss_spd]
    movss   [rcx + DROP.vz], xmm0
    mov     dword [rcx + DROP.delay], TOSS_DELAY
.ret:
    add     rsp, 40
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; solid_at(xmm0 x, xmm1 y, xmm2 z) -> eax world_is_solid of the cell holding the point
solid_at:
    sub     rsp, 8
    roundss xmm0, xmm0, 9
    cvttss2si edi, xmm0
    roundss xmm1, xmm1, 9
    cvttss2si esi, xmm1
    roundss xmm2, xmm2, 9
    cvttss2si edx, xmm2
    call    world_is_solid
    add     rsp, 8
    ret

; drops_step(): one fixed step for every drop: physics, pickup, despawn
drops_step:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 24                     ; [rsp] new coordinate, [rsp+4] ground flag
    lea     rbx, [drops]
.loop:
    cmp     byte [rbx + DROP.id], 0
    je      .next
    inc     dword [rbx + DROP.age]
    cmp     dword [rbx + DROP.age], DESPAWN_STEPS
    jae     .remove
    cmp     dword [rbx + DROP.delay], 0
    je      .delay_ok
    dec     dword [rbx + DROP.delay]
.delay_ok:
    ; pushed up out of a block that was placed on it
    movss   xmm0, [rbx + DROP.x]
    movss   xmm1, [rbx + DROP.y]
    movss   xmm2, [rbx + DROP.z]
    call    solid_at
    test    eax, eax
    jz      .fall
    movss   xmm0, [rbx + DROP.y]
    roundss xmm0, xmm0, 9
    addss   xmm0, [c_one]
    movss   [rbx + DROP.y], xmm0
    mov     dword [rbx + DROP.vy], 0
.fall:
    ; vertical: gravity, land on the cell below, stop under a ceiling
    mov     dword [rsp + 4], 0
    movss   xmm0, [rbx + DROP.vy]
    subss   xmm0, [c_gravity]
    maxss   xmm0, [c_vy_min]
    movss   [rbx + DROP.vy], xmm0
    mulss   xmm0, [c_dt]
    addss   xmm0, [rbx + DROP.y]
    movss   [rsp], xmm0                 ; new y
    xorps   xmm3, xmm3
    comiss  xmm3, [rbx + DROP.vy]
    jbe     .rising
    movss   xmm0, [rbx + DROP.x]
    movss   xmm1, [rsp]
    movss   xmm2, [rbx + DROP.z]
    call    solid_at
    test    eax, eax
    jz      .move_y
    movss   xmm0, [rsp]                 ; landed on top of that cell
    roundss xmm0, xmm0, 9
    addss   xmm0, [c_one]
    movss   [rbx + DROP.y], xmm0
    mov     dword [rbx + DROP.vy], 0
    mov     dword [rsp + 4], 1
    jmp     .horizontal
.rising:
    movss   xmm0, [rbx + DROP.x]
    movss   xmm1, [rsp]
    addss   xmm1, [c_top]
    movss   xmm2, [rbx + DROP.z]
    call    solid_at
    test    eax, eax
    jz      .move_y
    mov     dword [rbx + DROP.vy], 0
    jmp     .horizontal
.move_y:
    mov     eax, [rsp]
    mov     [rbx + DROP.y], eax
.horizontal:
%macro MOVE_H 3                         ; position field, velocity field, 0 = x / 1 = z
    movss   xmm0, [rbx + %2]
    mulss   xmm0, [c_dt]
    addss   xmm0, [rbx + %1]
    movss   [rsp], xmm0
    movss   xmm0, [rbx + DROP.x]
    movss   xmm1, [rbx + DROP.y]
    addss   xmm1, [c_step_y]
    movss   xmm2, [rbx + DROP.z]
    movss   xmm3, [rsp]
%if %3 == 0
    movss   xmm0, xmm3
%else
    movss   xmm2, xmm3
%endif
    call    solid_at
    test    eax, eax
    jz      %%free
    mov     dword [rbx + %2], 0
    jmp     %%done
%%free:
    mov     eax, [rsp]
    mov     [rbx + %1], eax
%%done:
%endmacro
    MOVE_H  DROP.x, DROP.vx, 0
    MOVE_H  DROP.z, DROP.vz, 1
    movss   xmm1, [c_air_fr]
    cmp     dword [rsp + 4], 0
    je      .friction
    movss   xmm1, [c_ground_fr]
.friction:
    movss   xmm0, [rbx + DROP.vx]
    mulss   xmm0, xmm1
    movss   [rbx + DROP.vx], xmm0
    movss   xmm0, [rbx + DROP.vz]
    mulss   xmm0, xmm1
    movss   [rbx + DROP.vz], xmm0
    movss   xmm0, [rbx + DROP.y]
    comiss  xmm0, [c_out_y]
    jb      .remove                     ; fell out of the world

    ; pickup: inside the player's reach box once the delay has run out
    cmp     dword [rbx + DROP.delay], 0
    jne     .next
    cmp     dword [surv + SURVIVAL.dead], 0
    jne     .remote
    movss   xmm0, [rbx + DROP.x]
    subss   xmm0, [player + BODY.x]
    mulss   xmm0, xmm0
    movss   xmm1, [rbx + DROP.z]
    subss   xmm1, [player + BODY.z]
    mulss   xmm1, xmm1
    addss   xmm0, xmm1
    comiss  xmm0, [c_pick_r2]
    jae     .remote
    movss   xmm0, [rbx + DROP.y]
    subss   xmm0, [player + BODY.y]
    comiss  xmm0, [c_pick_lo]
    jb      .remote
    comiss  xmm0, [c_pick_hi]
    ja      .remote
    movzx   edi, byte [rbx + DROP.id]
    movzx   esi, byte [rbx + DROP.count]
    movzx   edx, word [rbx + DROP.dmg]
    call    inv_add_dmg
    cmp     al, [rbx + DROP.count]
    je      .remote                     ; inventory full: it stays on the ground (a remote player may take it)
    mov     [rbx + DROP.count], al
    mov     [rsp + 8], eax
    mov     edi, SND_POP
    movss   xmm0, [c_pop_vol]
    call    audio_play
    cmp     dword [rsp + 8], 0
    jne     .next
.remove:
    mov     byte [rbx + DROP.id], 0
    jmp     .next
.remote:                                ; the host: a remote player's pickup (net_give_out sends it to him)
    cmp     byte [net_role], NET_ROLE_HOST
    jne     .next
    lea     rax, [drops_end]            ; the last slot is the guests' staging slot: no snapshot shows what lies in it,
    sub     rax, DROP_size              ; so no remote player takes it (the host's own pickup above still does)
    cmp     rbx, rax
    je      .next
    mov     rdi, rbx
    call    drop_remote
    test    eax, eax
    jz      .next
    mov     byte [rbx + DROP.id], 0
.next:
    add     rbx, DROP_size
    lea     rax, [drops_end]
    cmp     rbx, rax
    jb      .loop
    add     rsp, 24
    pop     rbx
    pop     rbp
    ret

; drop_remote(rdi drop) -> eax 1 when a remote player took it: the first READY, living peer (slot 1..7) inside the same reach
; box as the local player's gets the stack (net_give_out); what fits his inventory is his (nx_on_give). 0 when nobody did.
drop_remote:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    mov     rbx, rdi
    mov     r12d, 1                     ; slot 0 is the host's own player
.slot:
    imul    eax, r12d, PEER_size
    lea     rcx, [net_peers]
    add     rcx, rax
    cmp     dword [rcx + PEER.state], PEER_READY
    jne     .next
    test    word [rcx + PEER.ps + PSTATE.flags], PS_DEAD
    jnz     .next
    movss   xmm0, [rbx + DROP.x]
    subss   xmm0, [rcx + PEER.body + BODY.x]
    mulss   xmm0, xmm0
    movss   xmm1, [rbx + DROP.z]
    subss   xmm1, [rcx + PEER.body + BODY.z]
    mulss   xmm1, xmm1
    addss   xmm0, xmm1
    comiss  xmm0, [c_pick_r2]
    jae     .next
    movss   xmm0, [rbx + DROP.y]
    subss   xmm0, [rcx + PEER.body + BODY.y]
    comiss  xmm0, [c_pick_lo]
    jb      .next
    comiss  xmm0, [c_pick_hi]
    ja      .next
    mov     edi, r12d
    movzx   esi, byte [rbx + DROP.id]
    movzx   edx, byte [rbx + DROP.count]
    movzx   ecx, word [rbx + DROP.dmg]
    call    net_give_out                ; eax 1 when it was queued
    test    eax, eax
    jnz     .ret
.next:
    inc     r12d
    cmp     r12d, NET_MAX_PEERS
    jb      .slot
    xor     eax, eax
.ret:
    pop     r12
    pop     rbx
    pop     rbp
    ret

; drops_render(): every drop spinning and bobbing above its spot, then the rarity beams. Called
; inside the world pass (atlas bound, alpha test on, light map active): each drop binds the light
; of the cell it floats in on unit 1 (sky-full again afterwards), so the model light is 1.
drops_render:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    sub     rsp, 16
    lea     rbx, [drops]
.loop:
    movzx   r12d, byte [rbx + DROP.id]
    test    r12d, r12d
    jz      .next
    movss   xmm0, [rbx + DROP.x]
    movss   xmm1, [rbx + DROP.y]
    addss   xmm1, [c_light_dy]
    movss   xmm2, [rbx + DROP.z]
    call    light_bind_at
    call    glPushMatrix
    cvtsi2ss xmm0, dword [rbx + DROP.age]
    mulss   xmm0, [c_bob_rate]
    call    sincos_deg
    mulss   xmm0, [c_bob]
    addss   xmm0, [c_lift]
    addss   xmm0, [rbx + DROP.y]
    movaps  xmm1, xmm0
    movss   xmm0, [rbx + DROP.x]
    movss   xmm2, [rbx + DROP.z]
    call    glTranslatef
    cvtsi2ss xmm0, dword [rbx + DROP.age]
    mulss   xmm0, [c_spin_rate]
    xorps   xmm1, xmm1
    movss   xmm2, [c_one]
    xorps   xmm3, xmm3
    call    glRotatef
    mov     edi, r12d
    call    item_model_is_block
    movss   xmm0, [c_item_sc]
    test    eax, eax
    jz      .scale
    movss   xmm0, [c_block_sc]
.scale:
    movss   xmm1, xmm0
    movss   xmm2, xmm0
    call    glScalef
    mov     edi, r12d
    movss   xmm0, [c_one]
    call    item_model_draw
    cmp     byte [rbx + DROP.count], 1
    jbe     .pop
    ; stacks show a second copy, shifted diagonally
    movss   xmm0, [c_stack_off]
    movss   xmm1, xmm0
    movss   xmm2, xmm0
    call    glTranslatef
    mov     edi, r12d
    movss   xmm0, [c_one]
    call    item_model_draw
.pop:
    call    glPopMatrix
.next:
    add     rbx, DROP_size
    lea     rax, [drops_end]
    cmp     rbx, rax
    jb      .loop
    mov     edi, LIGHT_SKY_FULL
    call    light_bind_index
    call    drops_beams
    add     rsp, 16
    pop     r12
    pop     rbx
    pop     rbp
    ret

; drops_beams(): a vertical beam over every gear drop of magic rarity or better, in its rarity
; colour at half alpha: two crossed quads. Drawn after the items, fullbright (texturing off on
; texture units 0 and 1, so neither the atlas nor the light map touches it), blended, without
; depth writes, culling or alpha test (which would reject alpha 0.5). Every state it touches is
; put back; when no drop qualifies nothing is touched at all. The world pass state it expects:
; alpha test and face culling on, blending off, unit 0 active.
; Frame: [rsp] the saved current colour (4 floats), +16 unit 0 enabled, +20 unit 1 enabled.
; r12 walks beam_rar alongside the drops in rbx, r13d counts.
drops_beams:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 56
    lea     rbx, [drops]                ; which drops get a beam
    lea     r12, [beam_rar]
    xor     r13d, r13d
.scan:
    xor     eax, eax
    movzx   edi, byte [rbx + DROP.id]
    test    edi, edi
    jz      .mark
    movzx   esi, word [rbx + DROP.dmg]
    call    gear_rarity
.mark:
    mov     [r12], al
    cmp     eax, RAR_MAGIC
    jb      .scan_next
    inc     r13d
.scan_next:
    add     rbx, DROP_size
    inc     r12
    lea     rax, [drops_end]
    cmp     rbx, rax
    jb      .scan
    test    r13d, r13d
    jz      .ret
    mov     edi, GL_CURRENT_COLOR
    mov     rsi, rsp
    call    glGetFloatv
    mov     edi, GL_TEXTURE_2D
    call    glIsEnabled
    movzx   eax, al
    mov     [rsp + 16], eax
    mov     edi, GL_TEXTURE1
    call    glActiveTexture
    mov     edi, GL_TEXTURE_2D
    call    glIsEnabled
    movzx   eax, al
    mov     [rsp + 20], eax
    mov     edi, GL_TEXTURE_2D
    call    glDisable
    mov     edi, GL_TEXTURE0
    call    glActiveTexture
    mov     edi, GL_TEXTURE_2D
    call    glDisable
    mov     edi, GL_ALPHA_TEST
    call    glDisable
    mov     edi, GL_CULL_FACE
    call    glDisable
    mov     edi, GL_BLEND
    call    glEnable
    mov     edi, GL_SRC_ALPHA
    mov     esi, GL_ONE_MINUS_SRC_ALPHA
    call    glBlendFunc
    xor     edi, edi
    call    glDepthMask
    mov     edi, GL_QUADS
    call    glBegin
    lea     rbx, [drops]
    lea     r12, [beam_rar]
.beam:
    movzx   edi, byte [r12]
    cmp     edi, RAR_MAGIC
    jb      .beam_next
    call    gear_rarity_color           ; packed r, g, b, a bytes
    movzx   ecx, al
    cvtsi2ss xmm0, ecx
    mulss   xmm0, [c_inv255]
    movzx   ecx, ah
    cvtsi2ss xmm1, ecx
    mulss   xmm1, [c_inv255]
    shr     eax, 16
    movzx   ecx, al
    cvtsi2ss xmm2, ecx
    mulss   xmm2, [c_inv255]
    movss   xmm3, [c_beam_a]
    call    glColor4f
    xor     r13d, r13d
.vertex:
    lea     ecx, [r13 + r13*2]
    lea     rax, [beam_offsets]
    lea     rax, [rax + rcx*4]
    movss   xmm0, [rbx + DROP.x]
    addss   xmm0, [rax]
    movss   xmm1, [rbx + DROP.y]
    addss   xmm1, [rax + 4]
    movss   xmm2, [rbx + DROP.z]
    addss   xmm2, [rax + 8]
    call    glVertex3f
    inc     r13d
    cmp     r13d, 8
    jb      .vertex
.beam_next:
    add     rbx, DROP_size
    inc     r12
    lea     rax, [drops_end]
    cmp     rbx, rax
    jb      .beam
    call    glEnd
    mov     edi, 1
    call    glDepthMask
    mov     edi, GL_BLEND
    call    glDisable
    mov     edi, GL_CULL_FACE
    call    glEnable
    mov     edi, GL_ALPHA_TEST
    call    glEnable
    cmp     dword [rsp + 16], 0
    je      .unit1
    mov     edi, GL_TEXTURE_2D
    call    glEnable
.unit1:
    cmp     dword [rsp + 20], 0
    je      .colour
    mov     edi, GL_TEXTURE1
    call    glActiveTexture
    mov     edi, GL_TEXTURE_2D
    call    glEnable
    mov     edi, GL_TEXTURE0
    call    glActiveTexture
.colour:
    movss   xmm0, [rsp]
    movss   xmm1, [rsp + 4]
    movss   xmm2, [rsp + 8]
    movss   xmm3, [rsp + 12]
    call    glColor4f
.ret:
    add     rsp, 56
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; drops_shift(edi dx, esi dz): the origin moved by (dx, dz) blocks: every drop's local x and z
; drop by that much (exact: dx and dz are multiples of 512)
drops_shift:
    cvtsi2ss xmm0, edi
    cvtsi2ss xmm1, esi
    lea     rax, [drops]
    lea     rcx, [drops_end]
.l:
    cmp     byte [rax + DROP.id], 0
    je      .next
    movss   xmm2, [rax + DROP.x]
    subss   xmm2, xmm0
    movss   [rax + DROP.x], xmm2
    movss   xmm2, [rax + DROP.z]
    subss   xmm2, xmm1
    movss   [rax + DROP.z], xmm2
.next:
    add     rax, DROP_size
    cmp     rax, rcx
    jb      .l
    ret

; drops_remove_box(edi x0, esi z0, edx x1, ecx z1): every drop whose cell (the floor of its x and z)
; lies in the inclusive local box x0..x1, z0..z1 is removed
drops_remove_box:
    lea     rax, [drops]
    lea     r8, [drops_end]
.l:
    cmp     byte [rax + DROP.id], 0
    je      .next
    movss   xmm0, [rax + DROP.x]
    roundss xmm0, xmm0, 9
    cvttss2si r9d, xmm0
    cmp     r9d, edi
    jl      .next
    cmp     r9d, edx
    jg      .next
    movss   xmm0, [rax + DROP.z]
    roundss xmm0, xmm0, 9
    cvttss2si r9d, xmm0
    cmp     r9d, esi
    jl      .next
    cmp     r9d, ecx
    jg      .next
    mov     byte [rax + DROP.id], 0
.next:
    add     rax, DROP_size
    cmp     rax, r8
    jb      .l
    ret
