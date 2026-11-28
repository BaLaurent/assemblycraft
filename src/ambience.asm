; ambience.asm - the world's ambient sounds: birds by day, crickets and an owl at night, wind on open
; heights, drips underground, lapping water. Every half second the context around the player is read
; (ambience_ctx: under the sky or not, night, biome, water near, high up); six emitters count down
; while their condition holds (a false condition freezes the countdown) and, at zero, play their sound
; at a random volume and pan and draw a new interval. The sounds are local (audio_play_pan: never
; sent to the other players) and scaled by the Ambience slider (CAT_AMBIENT); the module's own LCG
; draws, so the game's RNG is left alone.
%include "common.inc"
default rel

global ambience_update, ambience_reset, ambience_ctx, ambience_read_context, amb_fired, amb_mask

extern audio_play_pan, settings, surv, player, game_time
extern light_get, sky_is_night, world_biome_at, world_get, player_eye_in_water, floor_i

; the context, refreshed every AMB_REFRESH seconds (a test sets .frozen to keep its own flags)
struc AMBCTX
    .under:  resd 1                     ; no sky light at the eye: a cave, a cellar
    .night:  resd 1
    .biome:  resd 1                     ; BIOME_*, -1 unknown
    .water:  resd 1                     ; the eye in water, or water 6 blocks around the feet
    .high:   resd 1                     ; above y 110
    .frozen: resd 1                     ; 1: the flags above are not refreshed
endstruc

; one emitter: interval min / max (s), its sound (or one of two, 50/50), volume min / max
struc AMBEMIT
    .min:  resd 1
    .max:  resd 1
    .snd0: resd 1
    .snd1: resd 1
    .vmin: resd 1
    .vmax: resd 1
endstruc

%define AMB_EMITTERS 6
%define E_BIRDS    0                    ; emitter index = its bit in the condition mask
%define E_CRICKETS 1
%define E_OWL      2
%define E_WIND     3
%define E_DRIPS    4
%define E_WATER    5
%define AMB_HIGH_Y 110
%define AMB_WATER_R 6                   ; the ring of cells looked at for water

%define BIRD_BIOMES  ((1 << BIOME_PLAINS) | (1 << BIOME_FOREST) | (1 << BIOME_BIRCH) | (1 << BIOME_TAIGA) | (1 << BIOME_SAVANNA) | (1 << BIOME_SWAMP))
%define OWL_BIOMES   ((1 << BIOME_FOREST) | (1 << BIOME_BIRCH) | (1 << BIOME_TAIGA))
%define WIND_BIOMES  ((1 << BIOME_MOUNTAINS) | (1 << BIOME_SNOW) | (1 << BIOME_DESERT) | (1 << BIOME_PLAINS))
%define NO_CRICKETS  ((1 << BIOME_SNOW) | (1 << BIOME_OCEAN))

section .rodata
align 4
f_refresh:  dd 0.5                      ; seconds between context reads
f_half:     dd 0.5
f_eye:      dd 1.62
f_pan:      dd 1.2                      ; pan = -0.6 + rnd * 1.2
f_pan_lo:   dd -0.6
f_inv_2_24: dd 5.9604644775390625e-8    ; 2^-24
emitters:                               ; per E_*: min, max, sound(s), volume min, max
    dd 6.0, 18.0, SND_AMB_BIRD, SND_AMB_BIRD2, 0.25, 0.5
    dd 2.0, 5.0, SND_AMB_CRICKET, SND_AMB_CRICKET, 0.2, 0.35
    dd 30.0, 70.0, SND_AMB_OWL, SND_AMB_OWL, 0.3, 0.3
    dd 5.0, 12.0, SND_AMB_WIND, SND_AMB_WIND, 0.2, 0.4
    dd 4.0, 11.0, SND_AMB_DRIP, SND_AMB_DRIP, 0.3, 0.5
    dd 2.0, 4.0, SND_AMB_WATER, SND_AMB_WATER, 0.2, 0.3
%if $ - emitters != AMB_EMITTERS * AMBEMIT_size
%error "emitters needs AMB_EMITTERS rows"
%endif
ring:                                   ; the water ring: dx, dz
    dd AMB_WATER_R, 0, -AMB_WATER_R, 0, 0, AMB_WATER_R, 0, -AMB_WATER_R
    dd AMB_WATER_R, AMB_WATER_R, AMB_WATER_R, -AMB_WATER_R, -AMB_WATER_R, AMB_WATER_R, -AMB_WATER_R, -AMB_WATER_R

section .data
align 4
amb_seed:   dd 0x2545F491               ; the LCG state

section .bss
alignb 4
ambience_ctx: resb AMBCTX_size
amb_left:   resd AMB_EMITTERS           ; seconds before each emitter plays
amb_refresh: resd 1                     ; seconds before the next context read
amb_cond:   resd 1                      ; bit E_* set while that emitter's condition holds
amb_fired:  resd 1                      ; sounds played since the last reset (the tests count them)
amb_mask:   resd 1                      ; bit (snd - SND_AMB_BIRD) of every sound played since then

section .text

; amb_rnd() -> xmm0 a float in [0, 1) from the module's LCG. Leaf.
amb_rnd:
    imul    eax, [amb_seed], 1664525
    add     eax, 1013904223
    mov     [amb_seed], eax
    shr     eax, 8
    cvtsi2ss xmm0, eax
    mulss   xmm0, [f_inv_2_24]
    ret

; amb_between(rdi float[2] {min, max}) -> xmm0 min + rnd * (max - min). Leaf.
amb_between:
    call    amb_rnd
    movss   xmm1, [rdi + 4]
    subss   xmm1, [rdi]
    mulss   xmm0, xmm1
    addss   xmm0, [rdi]
    ret

; ambience_reset(): every emitter draws a fresh interval, the context is read at the next update and
; the counters start over (a world is entered)
ambience_reset:
    push    rbx
    xor     ebx, ebx
.l:
    imul    eax, ebx, AMBEMIT_size
    lea     rdi, [emitters]
    add     rdi, rax
    call    amb_between
    lea     rax, [amb_left]
    movss   [rax + rbx*4], xmm0
    inc     ebx
    cmp     ebx, AMB_EMITTERS
    jb      .l
    mov     dword [amb_refresh], 0
    mov     dword [amb_fired], 0
    mov     dword [amb_mask], 0
    pop     rbx
    ret

; ambience_update(xmm0 dt): once a frame while the world plays. Nothing with the Ambience slider at 0 or
; a dead player.
; rbx = emitter, r12 = its record; frame: [rsp] dt
ambience_update:
    cmp     dword [settings + SETTINGS.vol_ambience], 0
    je      .off
    cmp     dword [surv + SURVIVAL.dead], 0
    jne     .off
    push    rbx
    push    r12
    sub     rsp, 8
    movss   [rsp], xmm0
    movss   xmm1, [amb_refresh]
    subss   xmm1, xmm0
    movss   [amb_refresh], xmm1
    xorps   xmm2, xmm2
    comiss  xmm1, xmm2
    ja      .emit
    addss   xmm1, [f_refresh]
    comiss  xmm1, xmm2
    ja      .stamp
    movss   xmm1, [f_refresh]           ; (a long frame: no backlog of reads)
.stamp:
    movss   [amb_refresh], xmm1
    cmp     dword [ambience_ctx + AMBCTX.frozen], 0
    jne     .conditions
    call    ambience_read_context
.conditions:
    call    conditions
    mov     [amb_cond], eax
.emit:
    xor     ebx, ebx
.emitter:
    bt      dword [amb_cond], ebx
    jnc     .next                       ; its condition does not hold: the countdown waits
    lea     rax, [amb_left]
    movss   xmm0, [rax + rbx*4]
    subss   xmm0, [rsp]
    movss   [rax + rbx*4], xmm0
    xorps   xmm1, xmm1
    comiss  xmm0, xmm1
    ja      .next
    imul    eax, ebx, AMBEMIT_size
    lea     r12, [emitters]
    add     r12, rax
    mov     rdi, r12
    call    amb_between
    lea     rax, [amb_left]
    movss   [rax + rbx*4], xmm0
    call    play
.next:
    inc     ebx
    cmp     ebx, AMB_EMITTERS
    jb      .emitter
    add     rsp, 8
    pop     r12
    pop     rbx
.off:
    ret

; play(): ambience_update's helper: the sound of emitter r12 (snd0, or snd1 half the time) at a random
; volume between vmin and vmax and a random pan in -0.6..0.6, counted in amb_fired and amb_mask
; frame: [rsp] the sound, [rsp+4] the volume
play:
    sub     rsp, 24
    mov     eax, [r12 + AMBEMIT.snd0]
    mov     [rsp], eax
    call    amb_rnd
    comiss  xmm0, [f_half]
    jb      .one
    mov     eax, [r12 + AMBEMIT.snd1]
    mov     [rsp], eax
.one:
    lea     rdi, [r12 + AMBEMIT.vmin]
    call    amb_between
    movss   [rsp + 4], xmm0
    call    amb_rnd
    mulss   xmm0, [f_pan]
    addss   xmm0, [f_pan_lo]
    movaps  xmm1, xmm0
    movss   xmm0, [rsp + 4]
    mov     edi, [rsp]
    call    audio_play_pan
    inc     dword [amb_fired]
    mov     ecx, [rsp]
    sub     ecx, SND_AMB_BIRD
    mov     eax, 1
    shl     eax, cl
    or      [amb_mask], eax
    add     rsp, 24
    ret

; conditions() -> eax the E_* bits whose condition holds in ambience_ctx. Leaf.
conditions:
    xor     eax, eax
    mov     edx, [ambience_ctx + AMBCTX.biome]
    xor     ecx, ecx                    ; the biome's bit, 0 for an unknown one
    cmp     edx, 31
    ja      .bits
    bts     ecx, edx
.bits:
    cmp     dword [ambience_ctx + AMBCTX.water], 0
    je      .no_water
    bts     eax, E_WATER
.no_water:
    cmp     dword [ambience_ctx + AMBCTX.under], 0
    je      .open
    bts     eax, E_DRIPS                ; underground: drips (and water), nothing of the open air
    ret
.open:
    cmp     dword [ambience_ctx + AMBCTX.night], 0
    jne     .night
    test    ecx, BIRD_BIOMES
    jz      .wind
    bts     eax, E_BIRDS
    jmp     .wind
.night:
    test    ecx, ecx
    jz      .owl                        ; an unknown biome: no crickets
    test    ecx, NO_CRICKETS
    jnz     .owl
    bts     eax, E_CRICKETS
.owl:
    test    ecx, OWL_BIOMES
    jz      .wind
    bts     eax, E_OWL
.wind:
    test    ecx, WIND_BIOMES
    jnz     .windy
    cmp     dword [ambience_ctx + AMBCTX.high], 0
    je      .ret
.windy:
    bts     eax, E_WIND
.ret:
    ret

; ambience_read_context(): ambience_ctx from the world around the player (local coordinates); the
; music reads it too to pick a piece for the moment
; ebx = eye x, r12d = eye y, r13d = eye z, r14d = the feet's y - 1, r15 = ring entry
ambience_read_context:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    movss   xmm0, [player + BODY.x]
    call    floor_i
    mov     ebx, eax
    movss   xmm0, [player + BODY.y]
    call    floor_i
    lea     r14d, [rax - 1]
    xor     ecx, ecx
    cmp     eax, AMB_HIGH_Y
    setg    cl
    mov     [ambience_ctx + AMBCTX.high], ecx
    movss   xmm0, [player + BODY.y]
    addss   xmm0, [f_eye]
    call    floor_i
    mov     r12d, eax
    movss   xmm0, [player + BODY.z]
    call    floor_i
    mov     r13d, eax
    mov     edi, ebx
    mov     esi, r12d
    mov     edx, r13d
    call    light_get
    xor     ecx, ecx
    cmp     eax, 0x10                   ; sky light (the high nibble) 0
    setb    cl
    mov     [ambience_ctx + AMBCTX.under], ecx
    mov     edi, [game_time]
    call    sky_is_night
    mov     [ambience_ctx + AMBCTX.night], eax
    mov     edi, ebx
    mov     esi, r13d
    call    world_biome_at
    mov     [ambience_ctx + AMBCTX.biome], eax
    call    player_eye_in_water
    test    eax, eax
    jnz     .water
    lea     r15, [ring]
    mov     r12d, 8
.ring:
    mov     edi, ebx
    add     edi, [r15]
    mov     esi, r14d
    mov     edx, r13d
    add     edx, [r15 + 4]
    call    world_get
    cmp     eax, WATER
    je      .water
    add     r15, 8
    dec     r12d
    jnz     .ring
    xor     eax, eax
    jmp     .store
.water:
    mov     eax, 1
.store:
    mov     [ambience_ctx + AMBCTX.water], eax
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret
