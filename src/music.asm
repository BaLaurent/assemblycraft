; music.asm - a small sequencer for sparse background music. A track (musicdata.inc) is a header
; {bpm, length in sixteenths, flags} and NOTE rows {tick, instrument, MIDI note, velocity} sorted by
; tick (a tick is a sixteenth), ended by tick -1. The four instruments are sounds of the pool rendered
; at a reference note (pad C4, pluck C5, bass C2, bell C6); a note plays its instrument at
; 2^((note - reference) / 12) times the rendered pitch (audio_play_note), in the music's own voices,
; scaled by the Music slider. What plays follows the context, read every frame:
;   the ending screen   -> Dawn, once;
;   the title screens   -> Hearth, again and again with MUS_TITLE_GAP seconds between;
;   the Fallen King up  -> The Fallen King, without a gap (the boss is looked for every 30 frames);
;   in the world        -> silence, then one piece for the moment (Depths underground, Nocturne at
;                          night, Meadow by day), then 180..480 s of silence, and so on.
; A new context stops the scheduling (ringing notes die away) and starts its track after 1 s (the
; world: after 20 s of silence).
%include "common.inc"
default rel

global music_update, music_reset, music_start, music_track, music_wait, music_ctx
global trk_hearth, trk_meadow, trk_nocturne, trk_depths, trk_king, trk_dawn

extern audio_play_note, exp2_ss, voices, settings, app_state, app_in_world, mob_count_type
extern ambience_read_context, ambience_ctx

%define MI_PAD   0                      ; NOTE instruments
%define MI_PLUCK 1
%define MI_BASS  2
%define MI_BELL  3
%define MUS_REF_0 60                    ; their reference notes (the pitch the pool holds)
%define MUS_REF_1 72
%define MUS_REF_2 36
%define MUS_REF_3 84

%define CTX_NONE   0
%define CTX_ENDING 1
%define CTX_TITLE  2
%define CTX_BOSS   3
%define CTX_WORLD  4
%define BOSS_LOOK_FRAMES 30

; TRACK bpm, sixteenths: the header of a track
%macro TRACK 2
    dd %1, %2
%endmacro
; NOTE tick, instrument, MIDI note, velocity 1..127; the note must lie within an octave of its
; instrument's reference (the pool's sound pitched further sounds wrong)
%macro NOTE 4
%if (%3) < MUS_REF_%2 - 12 || (%3) > MUS_REF_%2 + 12
    %error "NOTE out of its instrument's range"
%endif
%if (%4) < 1 || (%4) > 127
    %error "NOTE velocity out of 1..127"
%endif
    dd %1
    db %2, %3, %4, 0
%endmacro
%macro TEND 0
    dd -1, 0
%endmacro

struc MNOTE
    .tick: resd 1
    .inst: resb 1
    .midi: resb 1
    .vel:  resb 1
    .pad:  resb 1
endstruc

section .rodata
align 4
f_inv12:    dd 0.083333336              ; 1 / 12
f_inv127:   dd 0.007874016              ; 1 / 127
f_15:       dd 15.0                     ; 60 s / 4 sixteenths per beat
f_start:    dd 1.0                      ; seconds from a new context to its first note
f_world:    dd 20.0                     ; ... the world's first silence
f_title_gap: dd 8.0                     ; seconds between two plays of the title's track
f_never:    dd 1.0e30
inst_snd:   db SND_MUS_PAD, SND_MUS_PLUCK, SND_MUS_BASS, SND_MUS_BELL
inst_ref:   db MUS_REF_0, MUS_REF_1, MUS_REF_2, MUS_REF_3
align 4
inst_pan:   dd 0.0, -0.25, 0.0, 0.25    ; pad and bass centred, pluck left, bell right
%include "musicdata.inc"

section .data
align 4
mus_seed:   dd 0x1F123BB5               ; the module's LCG (the game's RNG is left alone)

section .bss
alignb 8
music_track: resq 1                     ; the track playing, 0 none
mus_next:   resq 1                      ; its next NOTE
mus_time:   resd 1                      ; seconds since it started
mus_tick_s: resd 1                      ; seconds per sixteenth
music_wait: resd 1                      ; seconds before the context's next track starts
music_ctx:  resd 1                      ; CTX_* the music follows
mus_boss:   resd 1                      ; a Fallen King lives (looked for every BOSS_LOOK_FRAMES)
mus_look:   resd 1                      ; frames to the next look
mus_done:   resd 1                      ; the ending's track was played

section .text

; music_reset(): nothing playing, the context read again at the next update
music_reset:
    mov     qword [music_track], 0
    mov     dword [music_ctx], CTX_NONE
    mov     dword [mus_look], 0
    mov     dword [mus_done], 0
    ret

; music_start(rdi track): the track starts now, for the context in force (the tests' seam: the
; context does not change, so nothing replaces it)
music_start:
    mov     [music_track], rdi
    lea     rax, [rdi + 8]
    mov     [mus_next], rax
    mov     dword [mus_time], 0
    cvtsi2ss xmm0, dword [rdi]
    movss   xmm1, [f_15]
    divss   xmm1, xmm0
    movss   [mus_tick_s], xmm1
    ret

; context() -> eax CTX_* of this frame
context:
    sub     rsp, 8
    mov     eax, CTX_ENDING
    cmp     dword [app_state], ST_ENDING
    je      .ret
    mov     eax, CTX_TITLE
    cmp     dword [app_in_world], 0
    je      .ret
    dec     dword [mus_look]
    jns     .boss
    mov     dword [mus_look], BOSS_LOOK_FRAMES - 1
    mov     edi, MOB_BOSS
    call    mob_count_type
    mov     [mus_boss], eax
.boss:
    mov     eax, CTX_BOSS
    cmp     dword [mus_boss], 0
    jne     .ret
    mov     eax, CTX_WORLD
.ret:
    add     rsp, 8
    ret

; music_update(xmm0 dt): once a frame, in every state: follow the context, start its track when its
; wait is over, play the notes that fell due. Nothing while the Music slider is at 0.
; frame: [rsp] dt
music_update:
    cmp     dword [settings + SETTINGS.vol_music], 0
    je      .off
    push    rbx
    sub     rsp, 16
    movss   [rsp], xmm0
    call    context
    cmp     eax, [music_ctx]
    je      .same
    mov     [music_ctx], eax            ; a new context: the track stops, the next starts after a while
    mov     qword [music_track], 0
    movss   xmm0, [f_start]
    cmp     eax, CTX_WORLD
    jne     .wait
    movss   xmm0, [f_world]
.wait:
    movss   [music_wait], xmm0
.same:
    cmp     qword [music_track], 0
    jne     .play
    movss   xmm0, [music_wait]
    subss   xmm0, [rsp]
    movss   [music_wait], xmm0
    xorps   xmm1, xmm1
    comiss  xmm0, xmm1
    ja      .ret
    call    pick                        ; rax = the context's track, or 0
    test    rax, rax
    jz      .ret
    mov     rdi, rax
    call    music_start
    mov     dword [rsp], 0              ; the first notes play now, at time 0
.play:
    movss   xmm0, [mus_time]
    addss   xmm0, [rsp]
    movss   [mus_time], xmm0
.note:
    mov     rbx, [mus_next]
    mov     eax, [rbx + MNOTE.tick]
    test    eax, eax
    js      .end
    cvtsi2ss xmm0, eax
    mulss   xmm0, [mus_tick_s]
    comiss  xmm0, [mus_time]
    ja      .ret                        ; not due yet
    mov     rdi, rbx
    call    play_note
    add     qword [mus_next], MNOTE_size
    jmp     .note
.end:
    mov     rax, [music_track]          ; the last note played: the piece ends with its length
    cvtsi2ss xmm0, dword [rax + 4]
    mulss   xmm0, [mus_tick_s]
    comiss  xmm0, [mus_time]
    ja      .ret
    mov     qword [music_track], 0
    call    after_piece
    movss   [music_wait], xmm0
.ret:
    add     rsp, 16
    pop     rbx
.off:
    ret

; pick() -> rax the track the context plays now, 0 none (the ending's, once played)
pick:
    sub     rsp, 8
    mov     eax, [music_ctx]
    cmp     eax, CTX_ENDING
    je      .ending
    lea     rdx, [trk_hearth]
    cmp     eax, CTX_TITLE
    je      .have
    lea     rdx, [trk_king]
    cmp     eax, CTX_BOSS
    je      .have
    call    ambience_read_context       ; the world: the piece for the moment
    lea     rdx, [trk_depths]
    cmp     dword [ambience_ctx], 0     ; AMBCTX.under
    jne     .have
    lea     rdx, [trk_nocturne]
    cmp     dword [ambience_ctx + 4], 0 ; AMBCTX.night
    jne     .have
    lea     rdx, [trk_meadow]
    jmp     .have
.ending:
    xor     edx, edx
    cmp     dword [mus_done], 0
    jne     .have
    mov     dword [mus_done], 1
    lea     rdx, [trk_dawn]
.have:
    mov     rax, rdx
    add     rsp, 8
    ret

; after_piece() -> xmm0 the wait after a piece ended: the title's gap, none for the boss, 180..480 s
; in the world, forever after the ending
after_piece:
    mov     eax, [music_ctx]
    movss   xmm0, [f_title_gap]
    cmp     eax, CTX_TITLE
    je      .ret
    xorps   xmm0, xmm0
    cmp     eax, CTX_BOSS
    je      .ret
    movss   xmm0, [f_never]
    cmp     eax, CTX_WORLD
    jne     .ret
    imul    eax, [mus_seed], 1664525
    add     eax, 1013904223
    mov     [mus_seed], eax
    shr     eax, 8
    xor     edx, edx
    mov     ecx, 301
    div     ecx
    add     edx, 180
    cvtsi2ss xmm0, edx
.ret:
    ret

; play_note(rdi MNOTE*): its instrument at the note's pitch, velocity / 127, the instrument's pan, in
; the music voice that is free or nearest its end
; rbx = the note; frame: [rsp] the slot
play_note:
    push    rbx
    sub     rsp, 16
    mov     rbx, rdi
    call    pick_slot
    mov     [rsp], eax
    movzx   eax, byte [rbx + MNOTE.inst]
    and     eax, 3
    lea     rcx, [inst_ref]
    movzx   ecx, byte [rcx + rax]
    movzx   edx, byte [rbx + MNOTE.midi]
    sub     edx, ecx
    cvtsi2ss xmm0, edx
    mulss   xmm0, [f_inv12]
    call    exp2_ss                     ; the ratio
    movaps  xmm2, xmm0
    movzx   eax, byte [rbx + MNOTE.inst]
    and     eax, 3
    lea     rcx, [inst_pan]
    movss   xmm1, [rcx + rax*4]
    lea     rcx, [inst_snd]
    movzx   edi, byte [rcx + rax]
    movzx   eax, byte [rbx + MNOTE.vel]
    cvtsi2ss xmm0, eax
    mulss   xmm0, [f_inv127]
    mov     esi, [rsp]
    call    audio_play_note
    add     rsp, 16
    pop     rbx
    ret

; pick_slot() -> eax 0..MUSIC_VOICES - 1: a free music voice, else the one with the fewest samples
; left (a note near its end is the one cut). Leaf.
pick_slot:
    lea     rdx, [voices + SFX_VOICES * VOICE_size]
    xor     ecx, ecx
    xor     eax, eax                    ; best slot
    mov     r8d, 0x7FFFFFFF             ; its samples left
.l:
    mov     r9d, [rdx + VOICE.len]
    test    r9d, r9d
    jz      .free
    mov     r10, [rdx + VOICE.pos]
    shr     r10, 32
    sub     r9d, r10d
    cmp     r9d, r8d
    jge     .next
    mov     r8d, r9d
    mov     eax, ecx
.next:
    add     rdx, VOICE_size
    inc     ecx
    cmp     ecx, MUSIC_VOICES
    jb      .l
    ret
.free:
    mov     eax, ecx
    ret
