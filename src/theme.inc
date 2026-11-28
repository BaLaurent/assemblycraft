; theme.inc: grimoire UI palette. Include after common.inc in every UI file.
; The texgen art (tiles NINE0.., sil, compass) uses the same RGB values.

%define WHITE           0xFFFFFFFF

%define C_INK           RGBA(58, 38, 24, 255)       ; text on parchment, no shadow
%define C_INK_SOFT      RGBA(110, 84, 58, 255)      ; secondary / disabled text on parchment
%define C_RUBRIC        RGBA(150, 32, 28, 255)      ; headings and highlights on parchment
%define C_GOLD          RGBA(214, 170, 70, 255)     ; gold rules, lit web edges, reachable ring
%define C_GOLD_TEXT     RGBA(255, 214, 110, 255)    ; gold text on dark surfaces
%define C_CREAM         RGBA(244, 232, 200, 255)    ; light text on dark surfaces
%define C_UMBER         RGBA(46, 30, 20, 235)       ; flat dark surface
%define C_DIM           RGBA(20, 12, 6, 140)        ; dimmer behind books and pages
%define C_HOVER         RGBA(255, 236, 170, 70)     ; hover wash on cells and rows
%define C_LOCKED        RGBA(110, 84, 58, 110)      ; faint tracks, gauges and hairlines on parchment
%define C_EDGE_LOCKED  RGBA(110, 84, 58, 200)      ; web edges nothing ranked touches
%define C_GOLD_DEEP    RGBA(150, 100, 20, 255)     ; gold lines and rings drawn on parchment (C_GOLD is for dark surfaces)
%define C_MANA          RGBA(70, 110, 230, 255)
%define C_STAMINA       RGBA(226, 184, 60, 255)
%define C_STAMINA_LOW   RGBA(200, 60, 40, 255)      ; stamina below 25
%define C_XP            RGBA(120, 200, 70, 255)
%define C_BLOOD         RGBA(200, 40, 40, 255)      ; the health vial's liquid; the red of a mob's bar and its mark
%define C_HUNGER        RGBA(186, 108, 44, 255)     ; the hunger vial's liquid
%define C_VIAL_EDGE     RGBA(28, 16, 10, 255)       ; the dark outline of a HUD vial
%define C_VIAL_GLASS    RGBA(10, 8, 16, 215)        ; its empty glass
%define C_VIAL_OUTLINE  RGBA(8, 5, 3, 255)          ; the outline around the counter text inside a vial

; status and mark colours: the status pips of the player and of the mob bars, an elite's frame and level, the cheater
; mark, the red veil behind the death page
%define C_BURN          RGBA(255, 120, 30, 255)     ; burning
%define C_CHILL         RGBA(120, 190, 255, 255)    ; chilled
%define C_SHOCK         RGBA(255, 240, 80, 255)     ; shocked
%define C_POISON        RGBA(110, 220, 70, 255)     ; poisoned
%define C_BLEED         RGBA(210, 30, 30, 255)      ; bleeding
%define C_ELITE         RGBA(255, 200, 60, 255)     ; an elite mob's frame and level
%define C_CHEAT         RGBA(255, 85, 85, 255)      ; the cheater mark: bright red on the dark world
%define C_DEATH         RGBA(80, 0, 0, 120)         ; the red veil over the world behind the death page
