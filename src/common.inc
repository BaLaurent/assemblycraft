; common.inc - shared constants and struct layouts for every AssemblyCraft module.
; Every .asm file includes this first. It switches to .note.GNU-stack, so the
; including file MUST select its own section before emitting anything.

; Windows build (-DWIN64, see win/): every `syscall` becomes a call into the emulation layer
%ifdef WIN64
%define syscall call syscall_stub
extern syscall_stub
%endif

section .note.GNU-stack noalloc noexec nowrite progbits

; the release this source builds: the title screen, the F3 screen and the Windows archive name show it
%define AC_VERSION "0.15.0"

; one more in a saturating counter (the run counters, bounties, shards): it stops at its maximum. Plain
; cmp / inc forms: tools/x86rc translates no sbb and no 16-bit add to memory.
%macro SAT_INC_D 1                      ; the dword at %1 (a memory operand without its size)
    cmp     dword %1, -1
    je      %%full
    inc     dword %1
%%full:
%endmacro
%macro SAT_INC_W 1                      ; the word at %1
    cmp     word %1, -1
    je      %%full
    inc     word %1
%%full:
%endmacro

; ---- world: infinite, streamed; 16x16 columns of 16 chunks, local = absolute - world_origin ----
%define WORLD_H        256
%define CHUNK          16
%define COL_CHUNKS     16
%define MAX_COLUMNS    4096
%define CHUNK_BYTES    8192             ; 4096 block bytes, then 4096 packed-light bytes
%define POOL_CHUNKS    49152            ; >= COL_CHUNKS * 53^2 = 44944: every column of the largest keep radius full to y 255
%define REGION_COLS    32               ; 32x32 columns per region file
%define SEA_LEVEL      96
%define REBASE_AT      1024
%define REBASE_STEP    512
%define MAX_RENDER_DIST 24              ; keep radius MAX + 2 must fit MAX_COLUMNS: (2 * 26 + 1)^2 = 2809 <= 4096
%define COL_FREE       0                ; COLUMN.state
%define COL_PENDING    1
%define COL_BLOCKS     2
%define COL_LIT        3
%define CF_MODIFIED    1                ; COLUMN.flags
%define CF_CONTS       2
%define GEN_SLOTS      8                ; generator buffers
%define GB_FREE        0                ; GENBUF.state
%define GB_REQ         1
%define GB_BUSY        2
%define GB_DONE        3
%define MAX_GEN_CHESTS 16
%define MAX_COL_CONTS  64
%define BIOME_OCEAN    0
%define BIOME_PLAINS   1
%define BIOME_FOREST   2
%define BIOME_DESERT   3
%define BIOME_SNOW     4
%define BIOME_SWAMP    5
%define BIOME_MOUNTAINS 6
%define BIOME_RIVER    7
%define BIOME_TAIGA    8                ; 0.10.1 transition biomes of the climate ladder
%define BIOME_SAVANNA  9
%define BIOME_SHORE    10
%define BIOME_BIRCH    11
%define NUM_BIOMES     12
; the biomes the world spawn may stand in (land with a ground to build on)
%define SPAWN_BIOMES   ((1 << BIOME_PLAINS) | (1 << BIOME_FOREST) | (1 << BIOME_DESERT) | (1 << BIOME_SNOW) | (1 << BIOME_SWAMP) | (1 << BIOME_TAIGA) | (1 << BIOME_SAVANNA) | (1 << BIOME_BIRCH))

; ---- block ids ------------------------------------------------------------
%define AIR            0
%define STONE          1
%define GRASS          2
%define DIRT           3
%define COBBLE         4
%define PLANKS         5
%define LOG            6
%define LEAVES         7
%define SAND           8
%define GLASS          9
%define BRICK          10
%define BEDROCK        11
%define CRAFTING_TABLE 12
%define COAL_ORE       13
%define IRON_ORE       14
%define GOLD_ORE       15
%define DIAMOND_ORE    16
%define FURNACE        17
%define FURNACE_LIT    18
%define CHEST          19
%define GRAVEL         20
%define TNT            21
%define FIRE           22               ; not solid, drawn by fire.asm, not an item
%define STONE_BRICK    23
%define MOSSY_STONE_BRICK 24
%define SANDSTONE      25
%define SMOOTH_STONE   26
%define MOSSY_COBBLESTONE 27
%define CRACKED_STONE_BRICK 28
%define BOOKSHELF      29
%define WOOL           30
%define IRON_BLOCK     31
%define GOLD_BLOCK     32
%define DIAMOND_BLOCK  33
%define COAL_BLOCK     34
%define PLANK_SLAB     35               ; slabs 35..39: bottom half only
%define COBBLE_SLAB    36
%define STONE_BRICK_SLAB 37
%define BRICK_SLAB     38
%define SANDSTONE_SLAB 39
%define PLANK_STAIRS   40               ; stairs: 4 ids each, base + facing (DIR_*)
%define COBBLE_STAIRS  44
%define STONE_BRICK_STAIRS 48
%define BRICK_STAIRS   52
%define SANDSTONE_STAIRS 56
%define WOOD_DOOR      60               ; 16 ids: base + facing*4 + open*2 + upper
%define IRON_DOOR      76
%define TRAPDOOR       92               ; 8 ids: base + facing*2 + open
%define LADDER         100              ; 4 ids: base + support side (DIR_*)
%define TORCH          104              ; standing torch, param 0
%define TORCH_WALL     105              ; 105..108: param = 1 + support side
%define FENCE          109
%define GLASS_PANE     110
%define WATER          111              ; translucent, not solid, not an item
%define ICE            112
%define SNOW_LAYER     113              ; 2/16 high, replaceable
%define SNOW_BLOCK     114
%define MUD            115
%define TALL_GRASS     116              ; cross-shaped plant, replaceable
%define CACTUS         117
%define PINE_LOG       118
%define PINE_LEAVES    119
%define BIRCH_LOG      120
%define BIRCH_LEAVES   121
%define BED            122              ; 8 ids: base + head*4 + facing (DIR_*, foot -> head)
%define SHRINE         130              ; 5 ids: base + faction (FAC_*), unbreakable, no item form
%define DRY_GRASS      135              ; savanna and warm-edge grass; digs to dirt
%define LAVA           136              ; a liquid like WATER (SHAPE_LIQUID), light 15, burns
%define NUM_BLOCKS     137              ; ids 137..143 unused

; ---- item ids -------------------------------------------------------------
%define FIRST_ITEM     144
%define STICK          (FIRST_ITEM + 0)
%define WOOD_PICKAXE   (FIRST_ITEM + 1)
%define WOOD_AXE       (FIRST_ITEM + 2)
%define WOOD_SHOVEL    (FIRST_ITEM + 3)
%define WOOD_SWORD     (FIRST_ITEM + 4)
%define STONE_PICKAXE  (FIRST_ITEM + 5)
%define STONE_AXE      (FIRST_ITEM + 6)
%define STONE_SHOVEL   (FIRST_ITEM + 7)
%define STONE_SWORD    (FIRST_ITEM + 8)
%define APPLE          (FIRST_ITEM + 9)
%define PORKCHOP       (FIRST_ITEM + 10)
%define COAL           (FIRST_ITEM + 11)
%define IRON_INGOT     (FIRST_ITEM + 12)
%define GOLD_INGOT     (FIRST_ITEM + 13)
%define DIAMOND        (FIRST_ITEM + 14)
%define IRON_PICKAXE   (FIRST_ITEM + 15)
%define IRON_AXE       (FIRST_ITEM + 16)
%define IRON_SHOVEL    (FIRST_ITEM + 17)
%define IRON_SWORD     (FIRST_ITEM + 18)
%define GOLD_PICKAXE   (FIRST_ITEM + 19)
%define GOLD_AXE       (FIRST_ITEM + 20)
%define GOLD_SHOVEL    (FIRST_ITEM + 21)
%define GOLD_SWORD     (FIRST_ITEM + 22)
%define DIAMOND_PICKAXE (FIRST_ITEM + 23)
%define DIAMOND_AXE    (FIRST_ITEM + 24)
%define DIAMOND_SHOVEL (FIRST_ITEM + 25)
%define DIAMOND_SWORD  (FIRST_ITEM + 26)
%define BOW            (FIRST_ITEM + 27)
%define ARROW          (FIRST_ITEM + 28)
%define STRING         (FIRST_ITEM + 29)
%define GUNPOWDER      (FIRST_ITEM + 30)
%define FLINT          (FIRST_ITEM + 31)
%define FLINT_AND_STEEL (FIRST_ITEM + 32)
%define ROTTEN_FLESH   (FIRST_ITEM + 33)
%define COOKED_PORKCHOP (FIRST_ITEM + 34)
%define FEATHER        (FIRST_ITEM + 35)
%define RAW_CHICKEN    (FIRST_ITEM + 36)
%define COOKED_CHICKEN (FIRST_ITEM + 37)
%define IRON_HELMET    (FIRST_ITEM + 38)
%define IRON_CHESTPLATE (FIRST_ITEM + 39)
%define IRON_LEGGINGS  (FIRST_ITEM + 40)
%define IRON_BOOTS     (FIRST_ITEM + 41)
%define GOLD_HELMET    (FIRST_ITEM + 42)
%define GOLD_CHESTPLATE (FIRST_ITEM + 43)
%define GOLD_LEGGINGS  (FIRST_ITEM + 44)
%define GOLD_BOOTS     (FIRST_ITEM + 45)
%define DIAMOND_HELMET (FIRST_ITEM + 46)
%define DIAMOND_CHESTPLATE (FIRST_ITEM + 47)
%define DIAMOND_LEGGINGS (FIRST_ITEM + 48)
%define DIAMOND_BOOTS  (FIRST_ITEM + 49)
%define PISTOL         (FIRST_ITEM + 50)
%define MUSKET         (FIRST_ITEM + 51)
%define SHOTGUN        (FIRST_ITEM + 52)
%define KALASHNIKOV    (FIRST_ITEM + 53)
%define ROCKET_LAUNCHER (FIRST_ITEM + 54)
%define PISTOL_ROUND   (FIRST_ITEM + 55)
%define MUSKET_BALL    (FIRST_ITEM + 56)
%define SHOTGUN_SHELL  (FIRST_ITEM + 57)
%define RIFLE_ROUND    (FIRST_ITEM + 58)
%define ROCKET         (FIRST_ITEM + 59)
%define STAFF          (FIRST_ITEM + 60)
%define ARCHMAGE_STAFF (FIRST_ITEM + 61)
%define IRON_DAGGER    (FIRST_ITEM + 62)
%define DIAMOND_DAGGER (FIRST_ITEM + 63)
%define SHADOW_FANG    (FIRST_ITEM + 64)
%define KINGS_BLADE    (FIRST_ITEM + 65)
%define CELESTIAL_BOW  (FIRST_ITEM + 66)
%define HEALTH_POTION  (FIRST_ITEM + 67)
%define MANA_POTION    (FIRST_ITEM + 68)
%define GOLD_COIN      (FIRST_ITEM + 69)
%define RING           (FIRST_ITEM + 70) ; jewelry: GK_RING / GK_AMULET, drops and shop only
%define AMULET         (FIRST_ITEM + 71)
%define PHOENIX_RING   (FIRST_ITEM + 72) ; legendary jewelry
%define STORM_BAND     (FIRST_ITEM + 73)
%define EMBER_AMULET   (FIRST_ITEM + 74)
%define VIPER_AMULET   (FIRST_ITEM + 75)
%define IRON_HAMMER    (FIRST_ITEM + 76)
%define DIAMOND_HAMMER (FIRST_ITEM + 77)
%define IRON_SPEAR     (FIRST_ITEM + 78)
%define DIAMOND_SPEAR  (FIRST_ITEM + 79)
%define BOAT           (FIRST_ITEM + 80)
%define REVOLVER       (FIRST_ITEM + 81) ; 0.10.4: two guns and four gun attachments
%define HUNTING_RIFLE  (FIRST_ITEM + 82)
%define SCOPE          (FIRST_ITEM + 83) ; attachments, fixed onto a gun in the crafting grid
%define EXTENDED_MAG   (FIRST_ITEM + 84)
%define RIFLED_BARREL  (FIRST_ITEM + 85)
%define COMPENSATOR    (FIRST_ITEM + 86)
%define PLANE_ENGINE   (FIRST_ITEM + 87) ; 0.13: the plane and its five components
%define PLANE_WING     (FIRST_ITEM + 88)
%define PLANE_FUSELAGE (FIRST_ITEM + 89)
%define PLANE_PROP     (FIRST_ITEM + 90)
%define PLANE_TAIL     (FIRST_ITEM + 91)
%define PLANE          (FIRST_ITEM + 92)
%define RUNE_FIRST     (FIRST_ITEM + 93) ; the NUM_RUNES Rune items, one per rune in rune order (237..252)
%define NUM_ITEMS      (RUNE_FIRST + 16) ; 253

; ---- directions / block shapes ---------------------------------------------
%define DIR_N          0                ; -z
%define DIR_E          1                ; +x
%define DIR_S          2                ; +z
%define DIR_W          3                ; -x
%define SHAPE_NONE     0
%define SHAPE_CUBE     1
%define SHAPE_SLAB     2
%define SHAPE_STAIRS   3
%define SHAPE_DOOR     4
%define SHAPE_TRAPDOOR 5
%define SHAPE_LADDER   6
%define SHAPE_TORCH    7
%define SHAPE_FENCE    8
%define SHAPE_PANE     9
%define SHAPE_BED      10               ; one 9/16 high box
%define SHAPE_CROSS    11               ; two diagonal quads (drawn by the mesher)
%define SHAPE_LIQUID   12               ; no boxes (drawn by the mesher's water path)
%define SHAPE_SNOW     13               ; a 2/16 layer, no collision
%define SHAPE_CACTUS   14               ; inset 1/16 on x and z
%define BOXES_RENDER   0                ; shape_boxes purposes
%define BOXES_COLLIDE  1
%define BOXES_SELECT   2
%define MAX_SHAPE_BOXES 9
%define RECIPE_SIZE    13               ; w, h, out id, out count, cells[9] (row-major in w x h)
%define LIGHT_SKY_FULL 0xF0             ; packed light: sky<<4 | block
%define NUM_GUNS       7                ; gun indexes 0..6: PISTOL..ROCKET_LAUNCHER, REVOLVER, HUNTING_RIFLE (gun_index)

; a firearm stack's ITEMSTACK.dmg word = rounds loaded | attachments
%define GUN_ROUNDS_MASK 0x00FF          ; bits 0..7: rounds loaded
%define ATT_SCOPE      0x100            ; bit = 0x100 << (attachment id - SCOPE)
%define ATT_EXTMAG     0x200
%define ATT_RIFLED     0x400
%define ATT_COMP       0x800
%define BOW_FULL       11               ; bow damage at full draw
%define WEB_SUB        8                ; WEBNODE.x/.y are in 1/8 cell
%define WEB_EXTENT     71               ; every node lies within +-WEB_EXTENT

; ---- tools ----------------------------------------------------------------
%define TOOL_NONE      0
%define TOOL_PICKAXE   1
%define TOOL_AXE       2
%define TOOL_SHOVEL    3
%define TOOL_SWORD     4
%define TOOL_DAGGER    5
%define TOOL_HAMMER    6
%define TOOL_SPEAR     7
%define TIER_WOOD      1
%define TIER_STONE     2
%define TIER_IRON      3
%define TIER_DIAMOND   4
%define TIER_GOLD      5

%define ARMOR_HEAD     1                ; item_armor_slot values
%define ARMOR_CHEST    2
%define ARMOR_LEGS     3
%define ARMOR_FEET     4

%define FLAG_SOLID     1
%define FLAG_OPAQUE    2
%define FLAG_CULL_SAME 4
%define FLAG_TRANSLUCENT 8              ; drawn in the blended pass (WATER, ICE)

; ---- mesh / texture -------------------------------------------------------
%define MAX_CHUNK_VERTS    196608       ; cubes need <= 98304; shaped blocks use the rest
%define VERTEX_SIZE        16
%define ATLAS_W            256
%define ATLAS_H            4096
%define TILE_PX            16
%define TEX_UNITS_PER_TILE 256          ; texcoords in 1/16 px; atlas = 4096 x 65536 units

; ---- 0.13 looks: item icons, model skins ------------------------------------------------------------
%define ICON32_Y0      512              ; atlas rows 512..1023: item icon k = id - FIRST_ITEM, 32x32,
%define ICON32_PX      32               ; at x (k & 7) * 32, y ICON32_Y0 + (k >> 3) * 32
%define ICON32_COUNT   (NUM_ITEMS - FIRST_ITEM)
%define SKIN_Y0        1024             ; atlas rows 1024..ATLAS_H-1: model skins (skin_build packs them)
; skin model records: SKREC_SIZE bytes each, a bone or a part, the stream ends with SKR_END
%define SKREC_SIZE     20
%define SKR_END        0
%define SKR_BONE       1
%define SKR_PART       2
%define SKR_TYPE       0                ; byte SKR_*
%define SKR_KIND       1                ; bone: byte BK_*
%define SKR_PIVY       4                ; bone: int16 pivot y, texels
%define SKR_PIVZ       6                ; bone: int16 pivot z
%define SKR_SWING      8                ; bone: float, limb angle = swing * walk swing degrees
%define SKR_FLAGS      1                ; part: byte SKPF_*
%define SKR_GROW       2                ; part: byte, inflation in 1/8 texel per side (geometry only)
%define SKR_AS         3                ; part: byte, index of the part whose size and skin it shares
%define SKAS_NONE      255              ;       (SKAS_NONE: its own)
%define SKR_X0         4                ; part: int16 low corner, texels, model space
%define SKR_Y0         6
%define SKR_Z0         8
%define SKR_W          10               ; part: byte sizes, texels
%define SKR_H          11
%define SKR_D          12
%define SKR_U          14               ; part: uint16 unwrap origin, atlas texels (skin_build writes)
%define SKR_V          16
%define BK_BODY        0                ; bone kinds: the rigid root
%define BK_HEAD        1
%define BK_LLEG        2
%define BK_RLEG        3
%define BK_LARM        4
%define BK_RARM        5                ; carries the held item at SKMODEL.hand
%define BK_LIMB        6                ; any other swinging limb (quadruped legs, spider legs)
%define SKPF_ACCENT    1                ; part also multiplied by SKPOSE.accent
%define SKPF_CUTOUT    2                ; part may hold transparent texels (hair, hoods, frames)
%define SKF_RIGHT      0                ; faces, box_draw order: +X = the model's right
%define SKF_LEFT       1                ; -X
%define SKF_TOP        2                ; +Y
%define SKF_BOTTOM     3                ; -Y
%define SKF_BACK       4                ; +Z
%define SKF_FRONT      5                ; -Z (models face -Z)
%define SKM_RIGHT      1
%define SKM_LEFT       2
%define SKM_TOP        4
%define SKM_BOTTOM     8
%define SKM_BACK       16
%define SKM_FRONT      32
%define SKM_SIDES      51               ; right, left, back, front
%define SKM_ALL        63
; paint ops: SKOP_SIZE bytes each, the list ends with SKO_END
%define SKOP_SIZE      24
%define SKO_END        0
%define SKO_FILL       1
%define SKO_RECT       2
%define SKO_BMP        3
%define SKO_GRAD       4
%define SKOP_OP        0                ; byte SKO_*
%define SKOP_PART      1                ; byte part index
%define SKOP_FACES     2                ; byte: SKM_* mask (FILL, GRAD) or SKF_* face (RECT, BMP)
%define SKOP_NOISE     3                ; byte noise mask: m = 256 - (hash & noise)
%define SKOP_X         4                ; bytes: face-local rect (RECT) or position (BMP)
%define SKOP_Y         5
%define SKOP_W         6
%define SKOP_H         7
%define SKOP_COLOUR    8                ; dword RGBO (FILL, RECT)
%define SKOP_TOP       8                ; GRAD: uint16 multiplier at the top row, 256 = unchanged
%define SKOP_BOTTOM    10               ; GRAD: uint16 multiplier at the bottom row
%define SKOP_BMP       16               ; qword SKBMP* (BMP)
%define SKP_ARM_UP     1                ; SKPOSE.flags: right arm raised by .arm_deg
%define SKP_SEATED     2                ; only the BK_BODY and BK_HEAD bones
%define SKP_ARM_ONLY   4                ; only the BK_RARM bone, unrotated, no held item
struc SKMODEL
    .recs:  resq 1                      ; bone/part record stream
    .ops:   resq 1                      ; paint op list
    .tpb:   resw 1                      ; texels per block: 32 characters and vehicles, 64 guns
    .held:  resw 1                      ; default held item id, 0 none
    .hand:  resw 3                      ; held item origin (x, y, z), texels, in the BK_RARM bone
    .hscale: resw 1                     ; held item size multiplier (whole number), 0 = 1
endstruc                                ; 28
struc SKPOSE
    .flags:   resd 1                    ; SKP_*
    .arm_deg: resd 1                    ; float, the extra right-arm angle with SKP_ARM_UP
    .held:    resd 1                    ; item id in the right hand; 0 = SKMODEL.held
    .accent:  resd 3                    ; float rgb for SKPF_ACCENT parts
endstruc                                ; 24
struc SKBMP
    .pal:   resq 1                      ; palette: 8-byte PAL records, a zero qword ends it
    .rows:  resq 1                      ; w * h chars, row-major; '.' and chars missing from
    .w:     resb 1                      ; the palette are skipped (left as they are)
    .h:     resb 1
    .pad:   resb 6
endstruc                                ; 24

; 0.13 looks: entities are skin models and item icons are 32x32 cells (ICON32_Y0, SKIN_Y0 above), so the tiles
; that depicted mobs, folk, the boss, the player's arm and the items are gone. Free atlas tiles: 32..42, 49..53, 64..72,
; 74..76, 78, 80..137, 173..179, 203..207, 216, 225, 304..323, 357..362, 368..373. Kept: 73, 77, 79 (the arrows'
; steel, fletching and brass: arrows.asm; the muzzle flash: gunmodel.asm), 138 (a stat glyph) and the block, HUD, UI
; and ability tiles.

; atlas tiles beyond the 0.1 block tiles 0..12
%define TILE_TABLE_TOP     13
%define TILE_TABLE_SIDE    14
%define TILE_CRACK0        16           ; crack stages 16..25
%define TILE_COAL_ORE      26
%define TILE_IRON_ORE      27
%define TILE_GOLD_ORE      28
%define TILE_DIAMOND_ORE   29
%define TILE_FURNACE_FRONT 30
%define TILE_FURNACE_LIT   31
%define TILE_CHEST_TOP     43
%define TILE_CHEST_SIDE    44
%define TILE_GRAVEL        45
%define TILE_TNT_SIDE      46
%define TILE_TNT_TOP       47
%define TILE_HEART_FULL    48
; tiles 49..53 are unused: the half and empty hearts and the drumstick icons of the old bars (the health and hunger vials
; replaced them)
%define TILE_ARMOR_FULL    54
%define TILE_ARMOR_HALF    55
%define TILE_ARMOR_EMPTY   56
%define TILE_FIRE0         57           ; two flame frames, transparent around the flames
%define TILE_FIRE1         58
%define TILE_STONE_BRICK   59
%define TILE_MOSSY_BRICK   60
%define TILE_SKELETON_BONE 73
%define TILE_CHICKEN_BODY  77
%define TILE_CHICKEN_LEG   79
%define TILE_STAT_COIN     138          ; the gold coin glyph of the XP bonus, Gold find and Magic find stats (rpg.asm)
%define TILE_ABILITY0      139          ; 139 + (archetype-1)*3 + slot, slots 0..2
%define TILE_CLASS0        151          ; 151..154, archetype-1 (the path node icons)
%define TILE_STAT0         155          ; 155 + stat id
%define TILE_DOOR_IRON_UPPER 15
%define TILE_SANDSTONE_TOP 61
%define TILE_SANDSTONE_SIDE 62
%define TILE_SANDSTONE_BOTTOM 63
%define TILE_SMOOTH_STONE  180
%define TILE_MOSSY_COBBLE  181
%define TILE_CRACKED_BRICK 182
%define TILE_BOOKSHELF     183
%define TILE_WOOL          184
%define TILE_IRON_BLOCK    185
%define TILE_GOLD_BLOCK    186
%define TILE_DIAMOND_BLOCK 187
%define TILE_COAL_BLOCK    188
%define TILE_DOOR_WOOD_LOWER 189
%define TILE_DOOR_WOOD_UPPER 190
%define TILE_DOOR_IRON_LOWER 191
%define TILE_TRAPDOOR      200
%define TILE_LADDER        201
%define TILE_TORCH         202
%define TILE_ICON_STAIRS0  240          ; 240..244: planks, cobble, stone brick, brick, sandstone
%define TILE_ICON_SLAB0    245          ; 245..249, same order
%define TILE_ICON_WOOD_DOOR 250
%define TILE_ICON_IRON_DOOR 251
%define TILE_ICON_FENCE    252
%define TILE_ICON_GLASS_PANE 253
; 0.8 tiles: 217..223, 232..239, 254, 255 (203..207 and 216 held the jewelry, hammer and spear icons before 0.13)
%define TILE_ABILITY3_0    217          ; 217..220: slot-3 icon, archetype-1
%define TILE_ATTR_STR      221
%define TILE_ATTR_DEX      222
%define TILE_ATTR_INT      223
%define TILE_ATTR_VIT      232
%define TILE_ELEM_FIRE     233          ; 233..236: fire, frost, shock, poison
%define TILE_ELEM_FROST    234
%define TILE_ELEM_SHOCK    235
%define TILE_ELEM_POISON   236
%define TILE_STAT_ASPD     237
%define TILE_STAT_BLEED    238
%define TILE_STAT_AREA     239
%define TILE_STAT_ELITE    254
%define TILE_STAT_GUN      230          ; the last two free byte tiles
%define TILE_STAT_RELOAD   231
%define TILE_KEYSTONE      255
; 0.9 tiles: the 24 tiles the font left at y 192..239 (192..199, 208..215, 224..231)
%define TILE_WATER         192
%define TILE_ICE           193
%define TILE_SNOW          194
%define TILE_MUD           195
%define TILE_TALL_GRASS    196
%define TILE_CACTUS_SIDE   197
%define TILE_CACTUS_TOP    198
%define TILE_PINE_LOG      199
%define TILE_PINE_LOG_TOP  208
%define TILE_PINE_LEAVES   209
%define TILE_BIRCH_LOG     210
%define TILE_BIRCH_LEAVES  211
%define TILE_BED_HEAD_TOP  212
%define TILE_BED_FOOT_TOP  213
%define TILE_BED_HEAD_SIDE 214
%define TILE_BED_FOOT_SIDE 215
%define TILE_ICON_BED      224
%define TILE_BUBBLE        226
%define TILE_BUBBLE_POP    227
%define TILE_SHRINE_TOP    228          ; 0.10: the last free byte tiles
%define TILE_SHRINE_SIDE   229
%define FONT_Y             256          ; glyph rows at atlas y 256..303, x 0..127
; 0.10.1 block tiles, 16-bit ids past the font
%define TILE_DRY_GRASS_TOP  324
%define TILE_DRY_GRASS_SIDE 325
%define TILE_LAVA           326
; 0.10.2 grimoire UI tiles (9-slice kinds NINE_*, one tile each, see theme.inc palette)
%define TILE_NINE0          327         ; 327..342: NINE_* kind k is tile 327 + k
%define TILE_COMPASS        343         ; web centre ornament, drawn at 32x32
%define TILE_SLOT_HEAD      344         ; empty-slot glyphs, ink on transparency
%define TILE_SLOT_CHEST     345
%define TILE_SLOT_LEGS      346
%define TILE_SLOT_FEET      347
%define TILE_SLOT_RING      348
%define TILE_SLOT_AMULET    349
%define TILE_QUILL          351         ; quill left of a hovered button label
%define TILE_CLASS_MARKSMAN 352         ; Path of the Marksman emblem
%define TILE_MK_ABIL0       353         ; 353 + slot: Powder Grenade, Bullseye, Fan the Hammer, Flashbang
%define TILE_SIL0           365         ; character silhouette: 3x6 tile block, sub-tile (r,c) = 365+16r+c
%define NINE_PAGE           0           ; ui_nine kinds
%define NINE_LEATHER        1
%define NINE_SLOT           2
%define NINE_BUTTON         3
%define NINE_BUTTON_HOT     4
%define NINE_BUTTON_OFF     5
%define NINE_TOOLTIP        6
%define NINE_RIBBON         7
%define NINE_BAR            8
%define NINE_RUNE           9
%define NINE_SELECT         10
%define NINE_NOTE           11
%define NINE_NODE_STAT      12
%define NINE_NODE_ABIL      13
%define NINE_NODE_KEY       14
%define NINE_NODE_PATH      15
%define NINE_MAX_QUADS      2048
; cave column flags (caves.asm cave_flags)
%define CF_RAVINE      1
%define CF_PILLAR      2
%define CF_CAVERN      4
%define CF_MOUTH       8

; ---- save file ------------------------------------------------------------
%define WORLD_HDR_SIZE  32768
%define HOTBAR_SLOTS    9

; ---- game -----------------------------------------------------------------
%define MODE_SURVIVAL   0
%define MODE_CREATIVE   1
%define DAY_LENGTH      72000           ; fixed 1/60 s steps (20 minutes)
%define NEW_WORLD_TIME  6000
%define PANORAMA_SEED   20261107

%define DIFF_PEACEFUL   0
%define DIFF_EASY       1
%define DIFF_NORMAL     2
%define DIFF_HARD       3

%define CAUSE_FALL      1
%define CAUSE_ZOMBIE    2
%define CAUSE_STARVE    3
%define CAUSE_SUFFOCATE 4
%define CAUSE_SKELETON  5
%define CAUSE_EXPLOSION 6
%define CAUSE_SPIDER    7
%define CAUSE_FIRE      8
%define CAUSE_BOSS      9
%define CAUSE_POISON    10
%define CAUSE_DROWN     11
%define CAUSE_FOLK      12              ; + faction: slain by a faction's folk (12..16)
%define CAUSE_PLAYER    17              ; slain by another player (multiplayer PvP)
%define CAUSE_LAST      17
%define MAX_BREATH      600             ; steps of air under water
%define MAX_FOOD        20              ; the hunger vial's maximum (the food points a full stomach holds)
%define FOOD_WELL_FED   18              ; this much food or more: health returns, stamina and mana come back faster, the vial is gold
%define FOOD_HUNGRY     6               ; this much or less: no sprinting, stamina and mana come back slower, the vial is red
%define MAX_BOATS       16
%define MAX_PLANES      4
%define PLANE_SEATS     4               ; 0 pilot, 1 left gunner, 2 right gunner, 3 tail gunner

%define MOB_NONE        0
%define MOB_ZOMBIE      1
%define MOB_PIG         2
%define MOB_CREEPER     3
%define MOB_SKELETON    4
%define MOB_SPIDER      5
%define MOB_CHICKEN     6
%define MOB_BOSS        7
%define MOB_FOLK        8               ; a faction member: MOB.faction/.role/.fclass (folk.asm)
%define NUM_MOB_TYPES   8
%define ROLE_NONE       0               ; MOB.role of a MOB_FOLK
%define ROLE_LEADER     1
%define ROLE_TRADER     2
%define ROLE_GUARD      3               ; fighters: GUARD, CHAMPION, PATROL
%define ROLE_WORKER     4
%define ROLE_CAPTIVE    5
%define ROLE_CHAMPION   6
%define ROLE_PATROL     7
%define ROLE_TRAVELLER  8
%define ROLE_CARAVAN    9               ; an event's merchant: walks its route (events.asm), trades once the event is won
%define NUM_ROLES       10
%define FCLASS_NONE     0               ; MOB.fclass of a fighter
%define FCLASS_ARCHER   1
%define FCLASS_BRUTE    2
%define FCLASS_ACOLYTE  3
%define FCLASS_BERSERKER 4
%define NUM_FCLASSES    5
%define FF_ASLEEP       1               ; MOB.fflags
%define FF_RAGE         2
%define FF_FOLKDOT      4               ; the burn or poison it suffers came from a folk: nobody's kill
%define FF_HELP         8               ; offers an event: gold plate, right-click opens ST_EVENT
%define FF_HALT         16              ; a caravan merchant stands still
%define TIER_HATED      0               ; faction_tier
%define TIER_HOSTILE    1
%define TIER_NEUTRAL    2
%define TIER_FRIENDLY   3
%define TIER_ALLIED     4
%define STANDING_HOSTILE  -200          ; the lowest standing of each tier above Hated
%define STANDING_NEUTRAL  0
%define STANDING_FRIENDLY 200
%define STANDING_ALLIED   500
%define STANDING_MIN    -1000
%define STANDING_MAX    1000
%define CULT_MAX        199             ; the Ashen Cult never becomes Friendly
%define MOB_ELITE_BIT   0x100           ; MOBSAVE.type flag
%define MS_LEVEL_SHIFT  16              ; MOBSAVE.type bits 16..23 = level (0 = derive on load)
%define MS_AFFIX_SHIFT  24              ; MOBSAVE.type bits 24..31 = elite affixes (AFX_*)
%define AFX_MOLTEN      1               ; MOB.affix bits
%define AFX_FROZEN      2
%define AFX_VENOMOUS    4
%define AFX_STORM       8
%define AFX_VAMPIRIC    16
%define AFX_SWIFT       32
%define AFX_JUGGERNAUT  64
%define AFX_ARMORED     128
%define NUM_AFFIX_KINDS 8
%define MAX_MOBS        64
%define GROUND_HOSTILE  0               ; spawn_at_ground / spawn_near_player: solid, opaque, not bedrock or foliage
%define GROUND_PASSIVE  1               ; ...grass
%define STUN_PARRIED    50              ; a parried zombie, spider or folk is dazed this long
%define MAX_DROPS       64              ; item entities lying in the world
%define MAX_ARROWS      96

%define OWNER_PLAYER    0               ; ARROWENT.owner
%define OWNER_MONSTER   1               ; a skeleton's arrow
%define OWNER_BOSS      2               ; the Fallen King's volley
%define OWNER_FOLK      3               ; + faction
%define PROJ_ARROW      0               ; ARROWENT.kind
%define PROJ_BULLET     1
%define PROJ_ROCKET     2
%define PROJ_BOLT       3
%define PROJ_FIREBALL   4
%define AF_CRIT         1               ; ARROWENT.flags
%define AF_EXPLOSIVE    2
%define AF_BIG          4
%define AF_BLEED        8
%define AF_ATTACK       16              ; a weapon attack (bow shot, staff bolt), not a skill
%define AF_NOWIN        32              ; a bow arrow that ignores the mob hurt window
%define AF_FLASH        64              ; a grenade that flashes (stuns) instead of exploding
%define AF_ELEM_SHIFT   8               ; ARROWENT.flags bits 8..10 = element (ELEM_*)
%define PROJ_KNIFE      5
%define PROJ_GRENADE    6               ; lobbed powder charge
%define PROJ_SPELL      7               ; rune spell orb (ARROWENT.kind); spells.asm owns its side tables
%define MAX_PRIMED      32              ; primed TNT
%define MAX_FIRES       1024
%define MAX_PARTICLES   768
%define FX_FIRE         1               ; PARTICLE.kind (0 = free)
%define FX_SMOKE        2
%define FX_DEBRIS       3
%define FX_SPARK        4
%define FX_MAGIC        5
%define FX_GOLD         6
%define FX_FROST        7
%define FX_POISON       8

; ---- RPG ------------------------------------------------------------------
%define ARCH_NONE       0               ; archetypes (the five sectors of the skill web)
%define ARCH_WARRIOR    1
%define ARCH_MAGE       2
%define ARCH_ARCHER     3
%define ARCH_ROGUE      4
%define ARCH_MARKSMAN   5
%define NUM_ARCHETYPES  5
%define MAX_LEVEL       50
%define NUM_ABILITY_SLOTS 4             ; slots of the ability bar
%define RPGX_VERSION    5               ; 5: RPGSAVE.intro and the run counters (older saves migrate in rpg_load)
%define INTRO_WOOD      0               ; RPGSAVE.intro: the first-steps objective (intro.asm)
%define INTRO_BENCH     1
%define INTRO_PICK      2
%define INTRO_PATH      3
%define INTRO_LEADER    4
%define INTRO_DONE      5
%define WF_PATH_PROFILE 1               ; WORLDHDR.world_flags: the first path set the starting standings
%define WF_BOSS_ARMED   2               ; the King's tribute is paid: the crypt wakes him again
%define WF_ENDING_SEEN  4               ; the ending screen was shown in this world
%define BOSS_TIER_MAX   9               ; WORLDHDR.boss_tier: King kills, +5 levels each
%define NODE_STAT       0               ; WEBNODE.kind
%define NODE_ABILITY    1
%define NODE_KEYSTONE   2
%define NODE_PATH       3               ; archetype path node
%define NODE_RUNE       4               ; teaches a rune (stat = rune id)
%define NUM_ABILITIES   16              ; ability id = ABIL_BASE(archetype) + slot (the Mage has none: runes)
%define ABIL_BASE(a)    ((((a) - 1) - ((a) > ARCH_MAGE)) * 4) ; Warrior 0, Archer 4, Rogue 8, Marksman 12
%define ABIL_SHADOWSTEP 8
%define ABIL_GRENADE    12
%define ABIL_BULLSEYE   13
%define ABIL_FANHAMMER  14
%define ABIL_FLASHBANG  15
%define NUM_KEYSTONES   15
%define NUM_WEB_NODES   110             ; 5 paths, 5 * 18 archetype nodes, 15 bridges
%define WEB_MAX         128             ; RPGEXT.web capacity
%define KIT_COMMON_BIT  0x80            ; RPGEXT.kits: bit a-1 = archetype a's kit was given
%define DEBUG_BONUS_MAX 5000            ; the debug menu's stat bonus is kept within +-this (rpg_load clamps a save to it)

; ---- Runes (spells.asm) ----------------------------------------------------
%define NUM_RUNES       16              ; rune id = bit in a rune mask; the id order is canonical
%define RUNE_BALL       0
%define RUNE_LASER      1
%define RUNE_NOVA       2
%define RUNE_PHASE      3
%define RUNE_DASH       4
%define RUNE_FIRE       5
%define RUNE_FROST      6
%define RUNE_SHOCK      7
%define RUNE_POISON     8
%define RUNE_BURST      9
%define RUNE_PIERCE     10
%define RUNE_SEEK       11
%define RUNE_CHAIN      12
%define RUNE_HEAL       13
%define RUNE_HASTE      14
%define RUNE_FEATHER    15
%define RUNES_DELIVERY  0x001F
%define RUNES_ELEMENT   0x01E0          ; element rune r deals ELEM_* = r - 4
%define RUNES_MOD       0x1E00
%define RUNES_BOON      0xE000
%define MAGE_PATH_RUNES ((1 << RUNE_BALL) | (1 << RUNE_FIRE)) ; taught by the Mage path
%define SPELL_MAX_RUNES 4               ; runes kept in one cast
%define SPELL_ARM_STEPS 45              ; fixed steps a tapped rune stays armed

%define ATTR_STR        0
%define ATTR_DEX        1
%define ATTR_INT        2
%define ATTR_VIT        3
%define NUM_ATTRS       4
%define ATTR_PER_LEVEL  3

%define KS_EXECUTIONER  0               ; keystone id = (archetype-1)*3 + branch
%define KS_JUGGERNAUT   1
%define KS_BLOODRAGE    2
%define KS_INFERNO      3
%define KS_BLOOD_MAGIC  4
%define KS_MANA_SHIELD  5
%define KS_DEADEYE      6
%define KS_BARRAGE      7
%define KS_WIND_RUNNER  8
%define KS_ASSASSINATE  9
%define KS_SHADOW_DANCE 10
%define KS_VENOM_BLADES 11
%define KS_DEADSHOT     12
%define KS_QUARTERMASTER 13
%define KS_POWDER_KEG   14

%define ELEM_PHYS       0
%define ELEM_FIRE       1
%define ELEM_FROST      2
%define ELEM_SHOCK      3
%define ELEM_POISON     4
%define NUM_ELEMS       5

%define STS_BURN        0               ; status kinds
%define STS_CHILL       1
%define STS_SHOCK       2
%define STS_POISON      3
%define STS_BLEED       4

%define SRC_MELEE       0               ; damage sources (combat_hit_mob / combat_calc)
%define SRC_BOW         1
%define SRC_BOLT        2
%define SRC_MELEE_SKILL 3
%define SRC_RANGED_SKILL 4
%define SRC_SPELL       5
%define SRC_THORNS      6
%define SRC_GUN         7               ; bullets (family stat STAT_GUN_DMG)
%define SRC_GUN_SKILL   8               ; grenades (family stat STAT_GUN_DMG)

%define HITF_ELEM_MASK  7               ; combat_hit_mob flags: bits 0..2 element
%define HITF_CRIT       0x100
%define HITF_BLEED      0x200
%define HITF_HURTWIN    0x400           ; respect the mob hurt window (mob_hurt)
%define HITF_CHILL3     0x800
%define HITF_EXECUTE    0x1000
%define HITF_NOSTATUS   0x2000
%define HITF_CHAIN      0x4000

%define GK_NONE         0               ; item_gear kinds
%define GK_MELEE        1
%define GK_BOW          2
%define GK_STAFF        3
%define GK_HEAD         4
%define GK_CHEST        5
%define GK_LEGS         6
%define GK_FEET         7
%define GK_RING         8
%define GK_AMULET       9
%define GEAR_RARITY_SHIFT 14            ; gear dmg word: rarity<<14 | tier<<10 | seed
%define GEAR_TIER_SHIFT 10
%define GEAR_SEED_MASK  1023
%define RAR_COMMON      0
%define RAR_MAGIC       1
%define RAR_RARE        2
%define RAR_EPIC        3
%define RAR_LEGENDARY   4               ; display only (legendary items carry RAR_RARE bits)
%define MAX_AFFIXES     5
%define LOOT_MOB        0
%define LOOT_ELITE      1
%define LOOT_BOSS       2
%define LOOT_CHEST      3
%define LOOT_SHOP       4
%define LP_NONE         0               ; legendary powers; gear_powers bit = 1 << lp
%define LP_KINGSLAYER   1
%define LP_ARCHMAGE     2
%define LP_CELESTIAL    3
%define LP_SHADOW_FANG  4
%define LP_PHOENIX      5
%define LP_STORMS       6
%define LP_EMBERS       7
%define LP_VIPER        8

%define FMT_PCT         0               ; STATINFO.fmt: "+N%"
%define FMT_FLAT        1               ; "+N"
%define FMT_TENTH       2               ; "+N.N"
%define FMT_NEGPCT      3               ; "-N%" (stored positive)

%define STAT_MAX_HEALTH    0
%define STAT_MELEE_DMG     1
%define STAT_RANGED_DMG    2
%define STAT_SPELL_DMG     3
%define STAT_CRIT_CHANCE   4
%define STAT_CRIT_DMG      5
%define STAT_MAX_MANA      6
%define STAT_MANA_REGEN    7
%define STAT_MAX_STAMINA   8
%define STAT_STAMINA_REGEN 9
%define STAT_ARMOR_BONUS   10
%define STAT_MOVE_SPEED    11
%define STAT_BACKSTAB      12
%define STAT_PARRY_WINDOW  13
%define STAT_LIFESTEAL     14
%define STAT_COOLDOWN_RED  15
%define STAT_ARROW_SAVE    16
%define STAT_DODGE_COST    17
%define STAT_ATTACK_SPEED  18
%define STAT_FIRE_DMG      19           ; 19..22: % damage of element (elem-1)
%define STAT_FROST_DMG     20
%define STAT_SHOCK_DMG     21
%define STAT_POISON_DMG    22
%define STAT_ADD_FIRE      23           ; 23..26: flat element damage added to weapon attacks
%define STAT_ADD_FROST     24
%define STAT_ADD_SHOCK     25
%define STAT_ADD_POISON    26
%define STAT_RES_FIRE      27           ; 27..30: % element damage taken reduction
%define STAT_RES_FROST     28
%define STAT_RES_SHOCK     29
%define STAT_RES_POISON    30
%define STAT_BLEED_CHANCE  31
%define STAT_DOT_DMG       32
%define STAT_ELITE_DMG     33
%define STAT_AREA          34
%define STAT_LIFE_REGEN    35           ; tenths of health per second
%define STAT_LIFE_ON_KILL  36
%define STAT_THORNS        37
%define STAT_BLOCK_COST    38
%define STAT_XP_BONUS      39
%define STAT_GOLD_FIND     40
%define STAT_MAGIC_FIND    41
%define STAT_ALL_DMG       42
%define STAT_WEAPON_DMG    43
%define STAT_GUN_DMG       44
%define STAT_RELOAD_SPEED  45
%define NUM_STATS          46

%define RES_STAMINA     0
%define RES_MANA        1

%define HIT_NONE        0               ; player_take_hit results
%define HIT_TAKEN       1
%define HIT_BLOCKED     2
%define HIT_PARRIED     3

%define HF_CRIT         1               ; combat_hit_flags bits
%define HF_PLAYER       2
%define HF_DOT          4
%define HF_ELEM_SHIFT   4
%define HF_ELEM_MASK    0x70

%define TXT_PARRY       0               ; dmgnum_text ids
%define TXT_BLOCKED     1
%define TXT_DODGED      2
%define TXT_STUNNED     3
%define TXT_FROZEN      4
%define TXT_IMMUNE      5

%define SITE_VILLAGE    1
%define SITE_DUNGEON    2
%define SITE_CRYPT      3
%define SITE_CAMP       4               ; a faction camp clearing (index = FAC_*)
%define MAX_REGION_SITES 9              ; region_plan output
%define MAX_SITES       81              ; runtime cache: the 3x3 regions around the player
%define MAX_SITESTATES  1024            ; WORLDHDR.sites
%define SS_CLEARED      1               ; SITESTATE.flags
%define SS_FREED        2               ; a camp's captive was freed
%define FAC_VILLAGERS   0
%define FAC_BANDITS     1
%define FAC_CULT        2
%define FAC_BEASTFOLK   3
%define FAC_STONEKIN    4
%define NUM_FACTIONS    5
%define DUNGEON_KILLS   8

%define Q_KILL          1
%define Q_BRING         2
%define Q_CLEAR         3
%define Q_ELITE         4
%define Q_BOSS          5
%define NUM_QUESTS      8

%define INV_SLOTS       36              ; 0..8 hotbar, 9..35 main
%define SLOTREF_GRID    36              ; grid cell c = 36 + c (c 0..8, 3 wide)
%define SLOTREF_RESULT  45
                                        ; 46 = cursor (never clickable)
%define SLOTREF_ARMOR   47              ; 47..50: head, chest, legs, feet
%define SLOTREF_CONTAINER 51            ; 51..77: open container cells
%define SLOTREF_JEWELRY 78              ; 78, 79 rings, 80 amulet

%define CONT_FURNACE    1
%define CONT_CHEST      2
%define MAX_CONTAINERS  256             ; runtime table conts[]
%define SMELT_STEPS     200

; ---- app states -----------------------------------------------------------
%define ST_TITLE        0
%define ST_WORLDS       1
%define ST_CREATE       2
%define ST_RENAME       3
%define ST_DELETE       4
%define ST_SETTINGS     5
%define ST_CONTROLS     6
%define ST_PLAYING      7
%define ST_PAUSED       8
%define ST_INVENTORY    9
%define ST_CRAFTING     10
%define ST_DEATH        11
%define ST_QUIT         12
%define ST_FURNACE      13
%define ST_CHEST        14
%define ST_TRADE        15
%define ST_DIALOG       16
%define ST_SKILLS       17              ; the grimoire
%define ST_CHARACTER    18
%define ST_SHRINE       19
%define ST_LEADER       20
%define ST_DEBUG        21              ; the debug menu (debugmenu.asm)
%define ST_MP_JOIN      22              ; multiplayer: join screen (mpmenu.asm)
%define ST_MP_HOST      23              ; multiplayer: host screen (mpmenu.asm)
%define ST_CHAT         24              ; multiplayer: chat input (mpmenu.asm)
%define ST_EVENT        25              ; an event offer: Accept / Decline (rpgscreens.asm)
%define ST_HELP         26              ; How to Play, from the pause menu (guide.asm)
%define ST_ENDING       27              ; the ending after the King's first fall (ending.asm)
%define ST_AUDIO        28              ; Settings > Audio: the volume sliders (options.asm)

; ---- key bindings (index into SETTINGS.keys) -----------------------------
%define BIND_FORWARD    0
%define BIND_BACK       1
%define BIND_LEFT       2
%define BIND_RIGHT      3
%define BIND_JUMP       4
%define BIND_SNEAK      5
%define BIND_SPRINT     6
%define BIND_INVENTORY  7
%define BIND_FLY        8
%define BIND_RELOAD     9
%define BIND_DODGE      10
%define BIND_ABILITY1   11
%define BIND_ABILITY2   12
%define BIND_ABILITY3   13
%define BIND_SKILLS     14
%define BIND_ABILITY4   15
%define NUM_BINDINGS    36
%define BIND_CHAT       16
%define BIND_PLAYERS    17
%define BIND_VEHICLE_VIEW 18            ; read only while seated in a vehicle (V by default); ABILITY3 only on foot
%define BIND_CAST       19              ; casts the runes held or tapped (Right Shift by default)
%define BIND_RUNE0      20              ; BIND_RUNE0 + r: rune r's key (Controls page 2); a bound digit no longer picks a hotbar slot

; ---- sounds ---------------------------------------------------------------
%define SND_CLICK       0
%define SND_DIG_STONE   1
%define SND_DIG_WOOD    2
%define SND_DIG_SOFT    3
%define SND_DIG_GLASS   4
%define SND_STEP_STONE  5
%define SND_STEP_WOOD   6
%define SND_STEP_SOFT   7
%define SND_HURT        8
%define SND_EAT         9
%define SND_BURP        10
%define SND_ZOMBIE_SAY  11
%define SND_ZOMBIE_HURT 12
%define SND_PIG_SAY     13
%define SND_PIG_HURT    14
%define SND_TOOL_BREAK  15
%define SND_POP         16
%define SND_EXPLODE     17
%define SND_FUSE        18
%define SND_BOW         19
%define SND_ARROW_HIT   20
%define SND_SKELETON_SAY 21
%define SND_SKELETON_HURT 22
%define SND_SPIDER_SAY  23
%define SND_SPIDER_HURT 24
%define SND_CREEPER_HURT 25
%define SND_CHICKEN_SAY 26
%define SND_CHICKEN_HURT 27
%define SND_PISTOL      28
%define SND_MUSKET      29
%define SND_SHOTGUN     30
%define SND_RIFLE       31
%define SND_LAUNCHER    32
%define SND_RELOAD      33
%define SND_DRY_FIRE    34
%define SND_SWING       35
%define SND_PARRY       36
%define SND_BLOCK       37
%define SND_DODGE       38
%define SND_CRIT        39
%define SND_LEVELUP     40
%define SND_SPELL       41
%define SND_FIREBALL    42
%define SND_BLINK       43
%define SND_WARCRY      44
%define SND_WHIRL       45
%define SND_SMOKE       46
%define SND_COIN        47
%define SND_QUEST       48
%define SND_BOSS_ROAR   49
%define SND_SLAM        50
%define SND_VILLAGER    51
%define SND_DRINK       52
%define SND_DOOR_OPEN   53
%define SND_DOOR_CLOSE  54
%define SND_FREEZE      55
%define SND_HEAVY       56
%define SND_KNIVES      57
%define SND_LOOT_RARE   58
%define SND_LEGENDARY   59
%define SND_ENGINE      60              ; a plane's engine: idle chunk and flat-out chunk (planes_hum)
%define SND_ENGINE_HIGH 61
%define SND_DEATH       62              ; the player dies
%define SND_CRAFT       63              ; a crafted item is taken
%define SND_SMELT       64              ; a furnace finishes an item
%define SND_RUNE_LEARN  65
%define SND_RESPEC      66
%define SND_MOB_DIE     67
%define SND_BOSS_HURT   68
%define SND_BOSS_DIE    69
%define SND_FROST_CAST  70
%define SND_SHOCK_CAST  71
%define SND_POISON_CAST 72
%define SND_AMB_BIRD    73              ; ambience (ambience.asm, CAT_AMBIENT)
%define SND_AMB_BIRD2   74
%define SND_AMB_CRICKET 75
%define SND_AMB_OWL     76
%define SND_AMB_WIND    77
%define SND_AMB_DRIP    78
%define SND_AMB_WATER   79
%define SND_MUS_PAD     80              ; the music's instruments (music.asm, CAT_MUSIC), at their reference notes
%define SND_MUS_PLUCK   81
%define SND_MUS_BASS    82
%define SND_MUS_BELL    83
%define NUM_SOUNDS      84
%define W_PULSE   0                     ; SFXLAYER.wave
%define W_TRI     1                     ; 2A03 32-step triangle
%define W_SAW     2
%define W_NOISE   3                     ; 15-bit LFSR, long mode
%define W_NOISE93 4                     ; 15-bit LFSR, short (metallic) mode
%define SOUND_MAX_SAMPLES 88200         ; 2.0 s, longest sound
%define POOL_SAMPLES 2646000            ; 60 s, every sound back to back

; ---- colours: packed for glColor4ub as four bytes r,g,b,a -----------------
%define RGBA(r,g,b,a) ((r)|((g)<<8)|((b)<<16)|((a)<<24))

; ---- syscalls -------------------------------------------------------------
%define SYS_READ    0
%define SYS_WRITE   1
%define SYS_OPEN    2
%define SYS_CLOSE   3
%define SYS_STAT    4
%define SYS_LSEEK   8
%define SYS_FSTAT   5
%define SYS_PREAD64 17
%define SYS_PWRITE64 18
%define SYS_RENAME  82
%define SYS_MKDIR   83
%define SYS_UNLINK  87
%define SYS_RMDIR   84
%define SYS_TIME    201
%define SYS_GETDENTS64 217
%define SYS_CLOCK_GETTIME 228
%define CLOCK_MONOTONIC 1
%define O_RDONLY    0
%define O_WRONLY    1
%define O_RDWR      2
%define O_CREAT     0x40
%define O_WCT       0x241               ; O_WRONLY|O_CREAT|O_TRUNC
%define SEEK_END    2
%define DT_DIR      4
%define DT_REG      8
%define O_DIRECTORY 0x10000
%define MODE_644    420
%define ENOENT      2
%define EINTR       4
%define EEXIST      17
%define ENAMETOOLONG 36

; ---- structs --------------------------------------------------------------
struc INPUT
    .fwd:    resd 1                     ; W=+1 S=-1
    .strafe: resd 1                     ; D=+1 A=-1
    .jump:   resd 1
    .down:   resd 1
    .sprint: resd 1
endstruc

struc FRAMEINPUT
    .move:        resb INPUT_size
    .look_dx:     resd 1                ; float pixels
    .look_dy:     resd 1                ; float pixels
    .lmb_held:    resd 1
    .lmb_pressed: resd 1
    .rmb_held:    resd 1
    .rmb_pressed: resd 1
    .mmb_pressed: resd 1
    .slot:        resd 1                ; -1 or 0..8
    .scroll:      resd 1                ; +1 = wheel up
    .toggle_fly:  resd 1
    .inventory:   resd 1                ; edge of the inventory binding
    .debug:       resd 1                ; F3 edge
    .fullscreen:  resd 1                ; F11 edge
    .reload:      resd 1                ; edge of the Reload binding (every state)
    .skills:      resd 1                ; edge of the Skill Tree binding (every state)
    .dodge:       resd 1                ; edges below: only while the cursor is captured
    .ability:     resd 4
    .chat:        resd 1                ; edge of the Chat binding (captured only)
    .players:     resd 1                ; Player list binding held (captured only)
    .vehicle_view: resd 1               ; edge of the Vehicle view binding (captured only)
    .runes_held:  resd 1                ; bit r = rune r's binding is down (captured only)
    .runes_down:  resd 1                ; bit r = rune r's binding rose this frame (captured only)
    .cast:        resd 1                ; edge of the Cast binding (captured only)
endstruc

struc UIINPUT
    .mouse_px:     resd 1               ; int framebuffer pixels
    .mouse_py:     resd 1
    .lmb_pressed:  resd 1
    .lmb_held:     resd 1
    .rmb_pressed:  resd 1
    .shift:        resd 1
    .scroll:       resd 1
    .double_click: resd 1
    .enter:        resd 1
    .escape:       resd 1
    .backspace:    resd 1               ; presses + repeats this frame
    .key_pressed:  resd 1               ; last key code pressed this frame, or -1
    .typed_len:    resd 1
    .typed:        resb 32
endstruc

struc BODY
    .x:         resd 1                  ; floats; .y = feet
    .y:         resd 1
    .z:         resd 1
    .vx:        resd 1
    .vy:        resd 1
    .vz:        resd 1
    .yaw:       resd 1
    .pitch:     resd 1
    .on_ground: resd 1                  ; int32
    .flying:    resd 1                  ; int32
    .half_w:    resd 1                  ; float box half width
    .height:    resd 1                  ; float box height
    .speed:     resd 1                  ; float walk speed
    .kbx:       resd 1                  ; float knockback velocity (decays)
    .kbz:       resd 1
    .fall:      resd 1                  ; float distance fallen since last on ground
    .blocked:   resd 1                  ; int32: 1 if an X or Z collision happened this step
endstruc                                ; 68 bytes

struc RAYHIT
    .bx: resd 1                         ; block hit
    .by: resd 1
    .bz: resd 1
    .px: resd 1                         ; cell entered just before it
    .py: resd 1
    .pz: resd 1
endstruc

struc ITEMSTACK
    .id:    resb 1
    .count: resb 1
    .dmg:   resw 1                      ; tool damage taken
endstruc

struc INVENTORY
    .slots:  resb INV_SLOTS * 4
    .grid:   resb 9 * 4
    .result: resb 4
    .cursor: resb 4
    .armor:  resb 4 * 4                 ; head, chest, legs, feet (refs 47..50)
    .jewelry: resb 3 * 4                ; ring, ring, amulet (refs 78..80)
endstruc

struc SURVIVAL
    .health:          resd 1
    .food:            resd 1
    .saturation:      resd 1            ; float
    .exhaustion:      resd 1            ; float
    .regen_timer:     resd 1
    .starve_timer:    resd 1
    .invuln:          resd 1
    .hurt_flash:      resd 1
    .suffocate_timer: resd 1
    .eat_timer:       resd 1
    .eat_sound:       resd 1
    .dead:            resd 1
    .death_cause:     resd 1
    .breath:          resd 1            ; steps of air, 0..MAX_BREATH
    .drown_timer:     resd 1            ; steps at 0 breath
    .god:             resd 1            ; debug menu: 1 = nothing hurts (survival_damage, survival_dot)
endstruc

struc MOB
    .body:     resb BODY_size
    .type:     resd 1
    .health:   resd 1
    .hurt:     resd 1                   ; steps
    .cooldown: resd 1                   ; steps
    .ai_timer: resd 1                   ; steps
    .panic:    resd 1                   ; steps
    .fuse:     resd 1                   ; creeper fuse, steps
    .walk:     resd 1                   ; float, degrees of walk-cycle phase
    .input:    resb INPUT_size
    .windup:   resd 1                   ; steps left in a telegraphed attack, 0 = none
    .stun:     resd 1                   ; steps
    .elite:    resd 1                   ; 0/1
    .tagged:   resd 1                   ; steps; > 0 = a player hit counts for XP
    .origin:   resd 1                   ; 0 none, else WORLDHDR.sites index + 1 (dungeon, crypt)
    .bar:      resd 1                   ; steps the health bar stays visible
    .max_health: resd 1
    .timer_a:  resd 1                   ; boss timers, steps
    .timer_b:  resd 1
    .home_x:   resd 1                   ; floats, NPC home
    .home_z:   resd 1
    .level:    resd 1                   ; 1..
    .affix:    resd 1                   ; AFX_* bits (elites)
    .burn_t:   resd 1                   ; steps
    .burn_dmg: resd 1                   ; float per tick
    .bleed_t:  resd 1
    .bleed_dmg: resd 1                  ; float per tick
    .poison_t: resd 1
    .poison:   resd 1                   ; stacks
    .poison_dmg: resd 1                 ; float per stack per tick
    .chill_t:  resd 1
    .chill:    resd 1                   ; stacks 0..2
    .freeze_cd: resd 1
    .shock_t:  resd 1
    .shock:    resd 1                   ; stacks 0..3
    .mark_t:   resd 1                   ; Hunter's Mark steps
    .dot_tick: resd 1                   ; steps to the next DoT tick
    .faction:  resb 1                   ; MOB_FOLK: FAC_*
    .role:     resb 1                   ; ROLE_*
    .fclass:   resb 1                   ; FCLASS_* of a fighter, else 0
    .fflags:   resb 1                   ; FF_ASLEEP, FF_RAGE
    .wid:      resb 1                   ; weapon item id, 0 = none
    .captor:   resb 1                   ; ROLE_CAPTIVE: the faction holding it
    .wdmg:     resw 1                   ; weapon dmg word (gear roll)
    .target:   resd 1                   ; 0 none, 1 the player, 2 + slot: another mob
    .provoked: resd 1                   ; steps the player stays a target whatever the standing
    .patrol:   resd 1                   ; road key of a patrol member, else 0
    .dest_x:   resd 1                   ; patrol: the end it walks to (local float); home_x/home_z hold the other end
    .dest_z:   resd 1
    .greet:    resd 1                   ; steps before this guard greets again
    .peer:     resd 1                   ; slot of the last player who hit this mob: XP credit, folk retaliation
endstruc

struc MOBSAVE
    .type:   resd 1
    .health: resd 1
    .x:      resd 1                     ; floats
    .y:      resd 1
    .z:      resd 1
endstruc

; a furnace or chest (runtime table conts[], absolute cell coordinates)
struc CONTAINER
    .x:        resd 1
    .y:        resd 1
    .z:        resd 1
    .kind:     resb 1                   ; 0 free, CONT_FURNACE, CONT_CHEST
    .pad0:     resb 3
    .slots:    resb 27 * 4              ; furnace: 0 input, 1 fuel, 2 output
    .burn:     resw 1                   ; steps of fuel left
    .burn_max: resw 1
    .cook:     resw 1
    .pad:      resb 6
endstruc                                ; 136 bytes

; RPG progression, stored in WORLDHDR.rpg; skill points are derived (level - sum of ranks)
struc RPGSAVE
    .legacy_class:   resb 1             ; the 0.10.1 class, read only by the v1 migration (rpg_load), written 0
    .level:          resb 1             ; 1..MAX_LEVEL
    .quest:          resb 1             ; next quest index 0..8 (8 = chain finished)
    .quest_state:    resb 1             ; 0 not accepted, 1 accepted
    .xp:             resd 1             ; into the current level
    .ranks_v4:       resb 12            ; 0.7 ranks, unused since 0.8 (RPGEXT.legacy)
    .retired:        resb 2             ; 0.8 dungeon/boss flags, unused since 0.9 (WORLDHDR.sites)
    .quest_progress: resw 1
    .intro:          resb 1             ; @24: first-steps objective 0..INTRO_DONE
    .intro_n:        resb 1             ; progress of the current objective
    .shards:         resw 1             ; @26: relic currency
    .bounty_n:       resw 1             ; @28: bounties completed in this world
    .stat_deaths:    resw 1             ; @30: run counters (saturating), shown on the ending screen
    .stat_kills:     resd 1             ; @32
    .stat_blocks:    resd 1             ; @36
    .stat_play:      resd 1             ; @40: seconds played in survival
    .pad:            resb 20
endstruc
%if RPGSAVE_size != 64
%error "RPGSAVE must be 64 bytes"
%endif

; one node of the shared skill web (rpg_web_node)
struc WEBNODE
    .name:  resq 1
    .desc:  resq 1                      ; zstr or 0
    .kind:  resb 1                      ; NODE_STAT / ABILITY / KEYSTONE / PATH
    .stat:  resb 1                      ; stat id / ability id / KS id / archetype 1..5
    .max:   resb 1                      ; max rank
    .arch:  resb 1                      ; owning archetype 1..5, 0 = bridge
    .value: resd 1                      ; per rank
    .x:     resb 1                      ; web cell in 1/WEB_SUB cell, signed, screen axes (y down)
    .y:     resb 1
    .level: resb 1                      ; level required
    .pad:   resb 5
endstruc
%if WEBNODE_size != 32
%error "WEBNODE must be 32 bytes"
%endif

; rpg_ability_info record: one ability (ability id = ABIL_BASE(archetype) + slot)
struc ABILINFO
    .name:     resq 1
    .desc:     resq 1
    .resource: resd 1                   ; RES_*
    .cost:     resd 1
    .cooldown: resd 1                   ; seconds
    .tile:     resd 1                   ; atlas tile of its icon
endstruc
%if ABILINFO_size != 32
%error "ABILINFO must be 32 bytes"
%endif

; RPG extension, stored in WORLDHDR.rpgx (version 3: the five-sector skill web)
struc RPGEXT
    .legacy:  resb 32                   ; the 0.8..0.10.1 class ranks; always 0 now
    .attr:    resw NUM_ATTRS            ; attribute points spent
    .version: resb 1                    ; RPGX_VERSION; 0, 1, 2 and 3 are migrated on load
    .kits:    resb 1                    ; bit a-1: archetype a's starting kit was given; KIT_COMMON_BIT: the common one
    .bar:     resb NUM_ABILITY_SLOTS    ; ability id + 1 per bar slot, 0 = empty
    .pad1:    resb 2
    .web:     resb WEB_MAX              ; rank of web node i (0..NUM_WEB_NODES-1)
    .bonus_sp: resw 1                   ; debug menu: skill points granted on top of the level
    .bonus_ap: resw 1                   ; ... and attribute points
    .runes:   resw 1                    ; runes learned from Rune items (bit r = rune r); the web's are derived
    .prepared: resw 4                   ; the Mage's prepared spells: the rune stack of each bar slot, 0 = empty
    .pad2:    resb 66
endstruc
%if RPGEXT_size != 256
%error "RPGEXT must be 256 bytes"
%endif
%if RPGEXT.runes != 180
%error "RPGEXT.runes is at +180"
%endif
%if RPGEXT.prepared != 182
%error "RPGEXT.prepared is at +182"
%endif

; spells.asm rune table record
struc RUNEINFO
    .name: resq 1
    .desc: resq 1
    .cost: resd 1                       ; mana
    .dmg:  resd 1                       ; base damage of a delivery rune, 0 otherwise
    .pad:  resd 2
endstruc
%if RUNEINFO_size != 32
%error "RUNEINFO must be 32 bytes"
%endif

; spells_resolve output: runes are rune bitmasks, delivery is a rune id or -1
struc SPELLPLAN
    .runes:    resd 1                   ; kept runes (+ the implicit Ball)
    .dropped:  resd 1                   ; over the SPELL_MAX_RUNES cap
    .delivery: resd 1
    .elems:    resd 1
    .nelem:    resd 1
    .mods:     resd 1                   ; modifiers that apply to the delivery
    .inert:    resd 1                   ; kept runes that do nothing here
    .boons:    resd 1
    .cost:     resd 1                   ; mana
    .dmg:      resd 1
    .pad:      resd 1
endstruc
%if SPELLPLAN_size != 44
%error "SPELLPLAN must be 44 bytes"
%endif

; rpg_stat_info record: display data of one stat
struc STATINFO
    .label:  resq 1                     ; zstr "Melee damage"
    .suffix: resq 1                     ; zstr "% melee damage"
    .fmt:    resb 1                     ; FMT_*
    .icon:   resb 1                     ; atlas tile
    .pad:    resb 6
endstruc
%if STATINFO_size != 24
%error "STATINFO must be 24 bytes"
%endif

; gear.asm affix table record
struc AFFIXDEF
    .stat:  resb 1
    .lo:    resb 1
    .hi:    resb 1
    .tlo:   resb 1                      ; per tier
    .thi:   resb 1
    .pad:   resb 1
    .kinds: resw 1                      ; bit 1 << GK_*
    .word:  resq 1                      ; zstr name prefix
endstruc
%if AFFIXDEF_size != 16
%error "AFFIXDEF must be 16 bytes"
%endif

; one decoded gear affix
struc GEARAFFIX
    .stat:  resd 1
    .value: resd 1
endstruc

; quests_current record: one quest of the chain
struc QUESTINFO
    .type:       resd 1                 ; Q_*
    .target:     resd 1                 ; mob type (Q_KILL) or item id (Q_BRING), else 0
    .count:      resd 1
    .xp:         resd 1
    .coins:      resd 1
    .item:       resd 1
    .item_count: resd 1
    .pad:        resd 1
    .title:      resq 1
    .line1:      resq 1
    .line2:      resq 1
endstruc
%if QUESTINFO_size != 56
%error "QUESTINFO must be 56 bytes"
%endif

; trade_offer record: give give_n items for get get_n items
struc TRADEOFFER
    .give:   resd 1
    .give_n: resd 1
    .get:    resd 1
    .get_n:  resd 1
endstruc
%if TRADEOFFER_size != 16
%error "TRADEOFFER must be 16 bytes"
%endif

; a relic a leader sells for shards (quests.asm relic_tab): the item and its price
struc RELIC
    .id:   resd 1
    .cost: resd 1
endstruc
%define NUM_RELICS 8                    ; four legendary weapons, four legendary jewels

; a site (village, dungeon, crypt, camp); lo/hi = inclusive trigger box. Absolute coordinates in
; region_plan's output, local ones in the runtime cache sites[]
struc SITE
    .kind:  resd 1
    .index: resd 1                      ; FAC_* for camps
    .x:     resd 1
    .y:     resd 1                      ; ground level (village, camp) or floor y (dungeon, crypt)
    .z:     resd 1
    .lo_x:  resd 1
    .lo_y:  resd 1
    .lo_z:  resd 1
    .hi_x:  resd 1
    .hi_y:  resd 1
    .hi_z:  resd 1
    .rx:    resd 1                      ; its region
    .rz:    resd 1
    .slot:  resd 1                      ; its index in region_plan's output
endstruc                                ; 56 bytes

; persistent state of one site, WORLDHDR.sites, keyed by (rx, rz, slot)
struc SITESTATE
    .rx:    resd 1
    .rz:    resd 1
    .slot:  resb 1
    .kind:  resb 1
    .kills: resb 1
    .flags: resb 1                      ; SS_CLEARED, SS_FREED
endstruc                                ; 12 bytes

; one loaded 16 x 256 x 16 column of the streamed world
struc COLUMN
    .cx:     resd 1                     ; absolute chunk coordinates
    .cz:     resd 1
    .state:  resd 1                     ; COL_*
    .flags:  resd 1                     ; CF_*
    .dirty:  resd 1                     ; bit cy = chunk cy needs a remesh
    .top:    resd 1                     ; highest non-AIR y, -1 if none
    .chunks: resq COL_CHUNKS            ; CHUNK_BYTES each; 0 = all AIR, light 0xF0
    .biome:  resb 256                   ; BIOME_* at (lz<<4)|lx
endstruc                                ; 408 bytes

; a chest the generator placed; its loot is rolled on install
struc GENCHEST
    .x:     resd 1                      ; absolute cell
    .y:     resd 1
    .z:     resd 1
    .table: resd 1                      ; 0 dungeon, 1 crypt, 2 camp
endstruc                                ; 16 bytes

; a column being generated (worker thread) or decoded from a region file
struc GENBUF
    .cx:      resd 1                    ; absolute chunk coordinates
    .cz:      resd 1
    .state:   resd 1                    ; GB_*
    .session: resd 1
    .top:     resd 1
    .nchests: resd 1
    .nconts:  resd 1                    ; containers decoded from a region blob
    .pad:     resd 1
    .blocks:  resb 65536                ; (y<<8)|(lz<<4)|lx
    .biome:   resb 256
    .chests:  resb MAX_GEN_CHESTS * GENCHEST_size
    .conts:   resb MAX_COL_CONTS * CONTAINER_size
endstruc

; the terrain of one block column (worldgen.asm terrain_cell's output)
struc TCELL
    .h:      resd 1                     ; surface height in 8..240
    .biome:  resd 1                     ; BIOME_*
    .top:    resd 1                     ; block at y = h
    .f1:     resd 1                     ; blocks at h - 1, h - 2, h - 3 (the filler)
    .f2:     resd 1
    .f3:     resd 1
    .deep:   resd 1                     ; blocks at h - 4 .. h - 6 (STONE, or SANDSTONE in deserts)
    .cover:  resd 1                     ; block placed at h + 1 when the column is above water (0 = none)
    .cold:   resd 1                     ; 1 when the temperature is below the snow line (water freezes)
endstruc
; terrain cells around a column being generated: the column plus a 3 cell margin (trees that cross its
; border, cave pools), index (lz + 3) * TC_W + lx + 3
%define TC_W        22
%define TC_CELLS    484

; a road between two camps of one super-region (structures.asm roads_edges), absolute cells
struc ROADEDGE
    .ax:      resd 1                    ; camp centres: A = the start, B = the end
    .az:      resd 1
    .bx:      resd 1
    .bz:      resd 1
    .faction: resd 1                    ; A's faction
    .key:     resd 1                    ; hash32(sx, sz, 900 + i) | 1
endstruc                                ; 24 bytes

; a boat: boats[MAX_BOATS] in boats.asm, local coordinates; named BOATENT because BOAT is the item id
struc BOATENT
    .body:  resb BODY_size              ; y = bottom; yaw = heading
    .used:  resd 1
    .speed: resd 1                      ; float, blocks/s along yaw
endstruc                                ; 76 bytes

struc BOATSAVE
    .x:   resd 1                        ; floats, local
    .y:   resd 1
    .z:   resd 1
    .yaw: resd 1
endstruc                                ; 16 bytes

; a plane: planes[MAX_PLANES] in planes.asm, local coordinates; named PLANEENT because PLANE is the item id
struc PLANEENT
    .body:     resb BODY_size           ; y = bottom; yaw = heading
    .used:     resd 1
    .speed:    resd 1                   ; float, blocks/s along the heading
    .pitch:    resd 1                   ; float degrees, + = nose up
    .roll:     resd 1                   ; float degrees, + = banked right (cosmetic)
    .throttle: resd 1                   ; float 0..1
    .vmax:     resd 1                   ; float, the streaming governor's current speed cap
    .prop:     resd 1                   ; float degrees, propeller angle
    .air:      resd 1                   ; 1 while off the ground (the vertical speed is BODY.vy)
    .occ:      resd 4                   ; per seat the peer slot + 1 of who sits there, 0 free (0 pilot, 1 left gunner, 2 right gunner, 3 tail gunner)
    .dmg:      resd 1                   ; wear from crashes: the PLANE item's ITEMSTACK.dmg, the plane is gone at item_durability[PLANE]
endstruc

struc PLANESAVE
    .x:   resd 1                        ; floats, local
    .y:   resd 1
    .z:   resd 1
    .yaw: resd 1
endstruc                                ; 16 bytes

; v6 world header (world.hdr); offsets are load-bearing (save files, verification patches)
struc WORLDHDR
    .magic:      resb 8                 ; "ACRAFT06"
    .seed:       resd 1
    .mode:       resd 1
    .time:       resd 1
    .name:       resb 33                ; NUL-terminated, <= 32 chars
    .pad0:       resb 3
    .spawn_x:    resd 1                 ; world spawn cell, absolute
    .spawn_y:    resd 1
    .spawn_z:    resd 1
    .player:     resb BODY_size         ; @68, local
    .health:     resd 1                 ; @136
    .food:       resd 1
    .saturation: resd 1                 ; float
    .exhaustion: resd 1                 ; float
    .sel:        resd 1                 ; @152
    .inventory:  resb INV_SLOTS * 4     ; @156
    .origin_x:   resd 1                 ; @300
    .origin_z:   resd 1                 ; @304
    .bed_x:      resd 1                 ; @308: absolute foot cell
    .bed_y:      resd 1
    .bed_z:      resd 1
    .bed_set:    resd 1                 ; @320
    .breath:     resd 1                 ; @324
    .boat_count: resd 1                 ; @328
    .boats:      resb MAX_BOATS * BOATSAVE_size ; @332
    .standing:   resw 8                 ; @588: int16 per faction (FAC_*), 5 used
    .champions:  resb 1                 ; @604: bit f = faction f's champion is defeated
    .cheater:    resb 1                 ; @605: 1 once the debug menu was opened in this world, never cleared
    .boss_tier:  resb 1                 ; @606: Fallen King kills, 0..BOSS_TIER_MAX
    .world_flags: resb 1                ; @607: WF_*
    .plane_count: resd 1                ; @608
    .planes:     resb MAX_PLANES * PLANESAVE_size ; @612
    .plane_dmg:  resd MAX_PLANES        ; @676: the crash wear of the saved planes, in record order (old saves read 0)
    .pad_b:      resb 944 - 692
    .armor:      resb 16                ; @944
    .rpg:        resb RPGSAVE_size      ; @960
    .mob_count:  resd 1                 ; @1024
    .mobs:       resb MAX_MOBS * MOBSAVE_size ; @1028, local floats
    .site_count: resd 1                 ; @2308
    .sites:      resb MAX_SITESTATES * SITESTATE_size ; @2312
    .pad1:       resb 16384 - 14600
    .jewelry:    resb 16                ; @16384: 3 ITEMSTACKs + 4 spare
    .rpgx:       resb RPGEXT_size       ; @16400
    .debug_stats: resw 46               ; @16656: the debug menu's flat bonus per stat (int16; NUM_STATS used)
    .pad2:       resb WORLD_HDR_SIZE - 16656 - 92
endstruc                                ; 32768 bytes
%if WORLDHDR_size != WORLD_HDR_SIZE
%error "WORLDHDR must be WORLD_HDR_SIZE bytes"
%endif
%if WORLDHDR.boats + MAX_BOATS * BOATSAVE_size != 588 || WORLDHDR.mobs + MAX_MOBS * MOBSAVE_size != 2308 || WORLDHDR.sites + MAX_SITESTATES * SITESTATE_size != 14600 || WORLDHDR.rpgx + RPGEXT_size != 16656
%error "WORLDHDR v6 layout drifted"
%endif
%if WORLDHDR.cheater != 605 || WORLDHDR.debug_stats != 16656 || NUM_STATS > 46
%error "WORLDHDR debug fields drifted (cheater @605, debug_stats @16656, at most 46 stats)"
%endif
%if WORLDHDR.planes + MAX_PLANES * PLANESAVE_size != 676 || WORLDHDR.plane_dmg + MAX_PLANES * 4 != 692 || WORLDHDR.armor != 944
%error "WORLDHDR plane fields drifted (planes end @676, plane_dmg end @692, armor @944)"
%endif

struc SETTINGS
    .fov:          resd 1               ; 50..110, default 70
    .sensitivity:  resd 1               ; 10..300 %, 100
    .render_dist:  resd 1               ; 2..24 chunks, 8
    .volume:       resd 1               ; 0..100, 100
    .difficulty:   resd 1               ; 0..3, 2
    .invert_mouse: resd 1               ; 0/1, 0
    .vsync:        resd 1               ; 0/1, 1
    .fullscreen:   resd 1               ; 0/1, 0
    .gui_scale:    resd 1               ; 0 = auto, 1..4
    .rune_alpha:   resd 1               ; opacity of the rune strip, 10..100 %, 100
    .first_steps:  resd 1               ; 0/1, 1: the first-steps objectives on the quest note
    .vol_music:    resd 1               ; 0..100 %, 70: the music (CAT_MUSIC)
    .vol_ambience: resd 1               ; 0..100 %, 80: birds, wind, drips (CAT_AMBIENT)
    .vol_steps:    resd 1               ; 0..100 %, 100: footsteps (CAT_STEPS)
    .keys:         resd NUM_BINDINGS    ; GLFW key codes, 32..348
endstruc

struc TEXTFIELD
    .buf: resb 33
    .pad: resb 3
    .len: resd 1
    .max: resd 1
endstruc

struc SLIDERDEF
    .value:  resq 1                     ; int32*
    .prefix: resq 1                     ; zstr
    .suffix: resq 1                     ; zstr
    .min:    resd 1
    .max:    resd 1
endstruc

struc WORLDENTRY
    .file:  resb 64                     ; file name only
    .name:  resb 33
    .pad:   resb 7
    .mtime: resq 1
    .mode:  resd 1                      ; MODE_*
    .seed:  resd 1
    .valid: resd 1                      ; 0 unreadable, 1 ok, 2 old version (pre-0.9)
    .cheater: resd 1                    ; 1 when world.hdr carries the cheater mark
endstruc                                ; 128 bytes

; one layer of a procedural sound (sfx.asm); field order is load-bearing for sfx.asm's LEND macro
struc SFXLAYER
    .sound:     resd 1                  ; int32 SND_*
    .wave:      resd 1                  ; int32 W_*
    .start:     resd 1                  ; floats from here on: seconds
    .dur:       resd 1
    .amp:       resd 1                  ; relative within the sound (normalised to SFXINFO.level)
    .note0:     resd 1                  ; MIDI note numbers (noise: clock = 16 x the note's Hz)
    .note1:     resd 1
    .glide:     resd 1                  ; seconds from note0 to note1, 0 = hold note0
    .arp1:      resd 1                  ; semitones; tracker arpeggio 0, arp1[, arp2]
    .arp2:      resd 1
    .arp_hz:    resd 1                  ; arpeggio steps per second, 0 = off
    .vib_depth: resd 1                  ; semitones
    .vib_hz:    resd 1
    .vib_delay: resd 1                  ; seconds
    .duty0:     resd 1                  ; pulse duty at the start and end of the layer
    .duty1:     resd 1
    .attack:    resd 1                  ; seconds
    .decay:     resd 1                  ; time constant, seconds; 0 = none
    .sustain:   resd 1                  ; level the decay settles to
    .release:   resd 1                  ; seconds before dur
    .lp_hz:     resd 1                  ; one-pole low-pass, 0 = off
    .hp_hz:     resd 1                  ; one-pole high-pass, 0 = off
endstruc                                ; 88 bytes

; per-sound mixing info (sfx_info[NUM_SOUNDS], sfx.asm)
struc SFXINFO
    .level:  resw 1                     ; target loudness: K-weighted RMS of the loudest 100 ms, int16 units
    .jitter: resw 1                     ; +- cents of random pitch per play
    .cap:    resb 1                     ; most simultaneous voices of this sound
    .send:   resb 1                     ; echo send 0..255
    .cat:    resb 1                     ; CAT_*: which volume slider scales it
    .pad:    resb 1
endstruc                                ; 8 bytes
%define CAT_SFX     0                   ; the game's effects: the main volume only
%define CAT_STEPS   1                   ; SETTINGS.vol_steps
%define CAT_AMBIENT 2                   ; SETTINGS.vol_ambience
%define CAT_MUSIC   3                   ; SETTINGS.vol_music

; one mixer voice (audio.asm)
struc VOICE
    .pos:    resq 1                     ; 32.32 position from the sound's start, samples
    .step:   resq 1                     ; 32.32 rate, 1 << 32 = as rendered
    .ptr:    resq 1                     ; first int16 of the sound in sfx_pool
    .len:    resd 1                     ; samples, 0 = free
    .snd:    resd 1
    .gl:     resd 1                     ; floats: left, right and echo-send gains
    .gr:     resd 1
    .send:   resd 1
    .serial: resd 1                     ; start order, for stealing the oldest of a capped sound
endstruc                                ; 48 bytes
%define VOICES 24                       ; audio.asm's voices[VOICES]: the effects' first, then the music's
%define SFX_VOICES 16                   ; voices start_voice picks from
%define MUSIC_VOICES 8                  ; the last voices, the music's own (audio_play_note; a power of 2)

; an item entity lying in the world (not saved with the world)
struc DROP
    .x:     resd 1                      ; floats, .y = bottom
    .y:     resd 1
    .z:     resd 1
    .vx:    resd 1
    .vy:    resd 1
    .vz:    resd 1
    .age:   resd 1                      ; steps since spawn
    .delay: resd 1                      ; steps before it can be picked up
    .id:    resb 1                      ; 0 = free slot
    .count: resb 1
    .dmg:   resw 1
endstruc

; a flying or stuck arrow (not saved with the world); named ARROWENT because ARROW is the item id
struc ARROWENT
    .x:      resd 1                     ; floats
    .y:      resd 1
    .z:      resd 1
    .vx:     resd 1
    .vy:     resd 1
    .vz:     resd 1
    .age:    resd 1                     ; steps
    .stuck:  resd 1                     ; 0 flying, else steps stuck
    .owner:  resd 1                     ; OWNER_PLAYER, OWNER_MONSTER, OWNER_FOLK + faction
    .damage: resd 1
    .pickup: resd 1                     ; 0/1
    .live:   resd 1                     ; 0/1
    .kind:   resd 1                     ; PROJ_ARROW, PROJ_BULLET, PROJ_ROCKET, PROJ_BOLT, PROJ_FIREBALL
    .flags:  resd 1                     ; AF_CRIT, AF_EXPLOSIVE, AF_BIG, AF_BLEED, AF_ATTACK; bits 8..10 element
endstruc                                ; 56 bytes

; a primed TNT block: a physics body (y = bottom of the 0.98 cube) burning down (not saved)
struc PRIMED
    .body: resb BODY_size
    .fuse: resd 1                       ; steps; 0 = free
endstruc

; a burning cell (the world holds FIRE there)
struc FIREENT
    .x:    resd 1
    .y:    resd 1                       ; -1 = free slot
    .z:    resd 1
    .age:  resd 1                       ; steps
    .tick: resd 1                       ; steps to the next spread / burn roll
endstruc

; an effect particle: explosion fire, smoke, block debris (not saved)
struc PARTICLE
    .x:    resd 1                       ; floats, centre
    .y:    resd 1
    .z:    resd 1
    .vx:   resd 1
    .vy:   resd 1
    .vz:   resd 1
    .age:  resd 1                       ; steps
    .life: resd 1                       ; steps
    .size: resd 1                       ; float edge length
    .kind: resd 1                       ; 0 free, FX_FIRE .. FX_GOLD
    .tile: resd 1                       ; atlas tile of a debris cube
endstruc

struc VERTEX
    .x:   resw 1
    .y:   resw 1
    .z:   resw 1
    .pad: resw 1
    .u:   resw 1
    .v:   resw 1
    .r:   resb 1
    .g:   resb 1
    .b:   resb 1
    .a:   resb 1
endstruc

; ---- multiplayer (0.11) ----------------------------------------------------------------------
%define NET_VERSION      2                ; 2: WORLDINFO and QUEST_SYNC carry the bounties, the King's tier, the world flags
%define NET_MAGIC        0xAC17           ; game packet magic (u16 LE)
%define RV_MAGIC         0xAC52           ; rendezvous packet magic (u16 LE)
%define NET_PORT         27615            ; host UDP port, tries +0..+9
%define RV_PORT          27600
%define RV_DEFAULT_IP    0xE2A37F5D       ; 93.127.163.226, network byte order read as LE dword
%define NET_MAX_PEERS    8                ; slot 0 host, 1..7 guests
%define NET_MTU          1200             ; max UDP payload we send
%define NET_PKT_HDR      16
%define NET_MSG_MAX      1100             ; max message payload
%define NET_PART_MAX     1088             ; data bytes per MT_BLOB_PART
%define NET_RQ           2048             ; reliable send-queue entries per connection
%define NET_RWIN         512              ; reliable receive window
%define NET_BLOB_MAX     262144           ; largest big message
%define NET_PKTS_FRAME   8                ; packets per connection per flush
%define NET_TIMEOUT_MS   10000
%define NET_KEEPALIVE_MS 50
%define NET_RTO_MIN_MS   100
%define NAME_MAX         16
%define PLAYER_IMG_SIZE  16748            ; WORLDHDR bytes 0 .. end of .debug_stats
%define MP_SIM_R         4                ; host loads radius 4 (+1 load, +2 keep) around remote players
%define MP_HOST_RDIST    12               ; host render distance cap while hosting
%define SNAP_STEPS       3                ; snapshots / PSTATE every 3 sim steps (20 Hz)

%define NET_ROLE_OFF     0
%define NET_ROLE_HOST    1
%define NET_ROLE_GUEST   2

%define PK_CONNECT 1
%define PK_ACCEPT 2
%define PK_DENY 3
%define PK_DATA 4
%define PK_DISCONNECT 5
%define PK_PUNCH 6
%define DENY_FULL 1
%define DENY_VERSION 2
%define DENY_NAME 3
%define DENY_CLOSED 4

%define RV_HOST 1
%define RV_ROOM 2
%define RV_JOIN 3
%define RV_PEER 4
%define RV_NOROOM 5
%define RV_RELAY 6
%define RVS_NONE 0                        ; NETEP.rv_state
%define RVS_PENDING 1
%define RVS_OK 2
%define RVS_FAIL 3

%define NJ_IDLE 0                         ; NETEP.join_state
%define NJ_RV 1
%define NJ_PUNCH 2
%define NJ_RELAY 3
%define NJ_CONNECT 4
%define NJ_CONNECTED 5
%define NJ_FAILED 6
%define NJE_RV_TIMEOUT 1                  ; NETEP.join_err
%define NJE_NOROOM 2
%define NJE_UNREACHABLE 3
%define NJE_DENY_FULL 4
%define NJE_DENY_VERSION 5
%define NJE_DENY_NAME 6
%define NJE_DENY_CLOSED 7
%define NJE_SOCKET 8

%define NE_CONNECT_REQ 1                  ; NETEVENT.kind
%define NE_ACCEPTED 2
%define NE_TIMEOUT 3
%define NE_DISCONNECTED 4

; message types (MT_*), dispatch index into net_handlers (NUM_MT entries)
%define MT_WORLDINFO 1
%define MT_PEER_JOIN 2
%define MT_PEER_LEAVE 3
%define MT_PLAYER_IMAGE 4
%define MT_PLAYER_FRESH 5
%define MT_READY 6
%define MT_PLAYER_SAVE 7
%define MT_HOST_CLOSING 8
%define MT_PSTATE 9
%define MT_PLAYERS 10
%define MT_CHAT 11
%define MT_SYS 12
%define MT_PVP 13
%define MT_DIED 14
%define MT_BLOB_PART 15                   ; transport-internal (net.asm)
%define MT_SAVE_ACK 16
%define MT_EVENT_STATE 17                 ; host -> guests, reliable: one EVHUD
%define MT_BLOCK 20
%define MT_COL_REQ 21
%define MT_COL_DATA 22
%define MT_COL_PRISTINE 23
%define MT_CONT_OPEN 24
%define MT_CONT_DATA 25
%define MT_CONT_PUT 26
%define MT_CONT_CLOSE 27
%define MT_CONT_GONE 28
%define MT_TNT_PRIME 29
%define MT_BOAT_PLACE 30
%define MT_BOAT_MOUNT 31
%define MT_BOAT_MOUNT_OK 32
%define MT_BOAT_DISMOUNT 33
%define MT_BOAT_BREAK 34
%define MT_BOAT_POSE 35
%define MT_PLANE_PLACE 36
%define MT_PLANE_BOARD 37
%define MT_PLANE_BOARD_OK 38
%define MT_PLANE_LEAVE 39
%define MT_SNAP_MOBS 40
%define MT_SNAP_DROPS 41
%define MT_SNAP_MISC 42
%define MT_HIT 43
%define MT_STATUS 44
%define MT_MOBFX 45
%define MT_KILL 46
%define MT_HURT 47
%define MT_PVP_HIT 48
%define MT_INTERACT 49
%define MT_PROJ 50
%define MT_PROJ_END 51
%define MT_SOUND 52
%define MT_FX 53
%define MT_EVENT 54
%define MT_STANDING 55
%define MT_FACTION_ADD 56
%define MT_QUEST_SYNC 57
%define MT_QUEST_ACCEPT 58
%define MT_QUEST_BUMP 59
%define MT_QUEST_COMPLETE 60
%define MT_QUEST_REWARD 61
%define MT_DROP_SPAWN 62
%define MT_GIVE 63
%define MT_PLANE_POSE 64
%define MT_PLANE_BREAK 65
%define MT_SNAP_PLANES 66
%define MT_SPELL 67
%define NUM_MT 68
%define SPM_BEAM 0                      ; SPELLMSG.kind: a Laser beam, drawn on the other peers

%define SYS_JOINED 1
%define SYS_LEFT 2
%define SYS_TIMEOUT 3
%define SYS_DIED 4
%define SYS_PVP 5
%define SYS_HOST_CLOSED 6
%define PS_GROUND 1                       ; PSTATE.flags
%define PS_FLY 2
%define PS_SNEAK 4
%define PS_SLEEP 8
%define PS_ASLEEP 16                      ; sleep_timer reached SLEEP_STEPS: ready to skip the night
%define PS_DEAD 32
%define PS_SWING 64
%define PS_GUARD 128
%define PS_HURT 256
%define PS_STEALTH 512
%define MFX_STUN 1
%define MFX_MARK 2
%define MFX_LAUNCH 3
%define HM_HIT 0                          ; MT_HURT.mode: player_take_hit
%define HM_DIRECT 1                       ;               survival_damage (explosions)
%define IA_FREE_CAPTIVE 1
%define IA_EVENT_ACCEPT 2
%define EV_DUNGEON_CLEARED 1
%define EV_BOSS_KILLED 2
%define EV_EVENT_OFFER 3                  ; events.asm; arg = kind | faction<<8
%define EV_EVENT_START 4                  ;   kind | faction<<8 | waves<<16
%define EV_EVENT_WAVE 5                   ;   kind | wave<<8 | waves<<16 | night<<24
%define EV_EVENT_WON 6                    ;   kind | faction<<8
%define EV_EVENT_LOST 7                   ;   kind | faction<<8 | reason<<16
%define EVK_NONE 0                        ; event kinds
%define EVK_CAMP 1                        ; temporary camp
%define EVK_SITE 2                        ; existing camp or village under threat
%define EVK_CARAVAN 3                     ; free caravan
%define EVK_ROAD 4                        ; road caravan
%define EVS_NONE 0                        ; event states
%define EVS_OFFERED 1
%define EVS_COUNTDOWN 2
%define EVS_WAVE 3
%define EVS_BREAK 4
%define EVS_TRAVEL 5
%define EVS_AMBUSH 6
%define EVS_CLEANUP 7
%define EVL_DIED 0                        ; loss reasons
%define EVL_ABANDONED 1
%define EVL_BLOCKED 2
%define EV_KEY_BASE 0x40000000            ; MOB.patrol of event mobs: BASE | serial<<2, | EV_KEY_ATTACK for attackers
%define EV_KEY_ATTACK 2
%define EHF_WAIT 1                        ; EVHUD.flags: the caravan waits for a player
%define FXN_EXPLOSION 0
%define FXN_BURST 1
%define PEER_FREE 0
%define PEER_JOINING 1
%define PEER_READY 2

%define HIT_REMOTE       4                ; mob_hit_player: the target is another peer's player
%define AF_GHOST         128              ; a mirrored projectile: no hits, no pickup, no explosion
%define COL_INDEX        8192             ; hashed column index (u16 slot+1, 0 = empty)

struc NADDR                               ; IPv4 endpoint, network byte order (as in sockaddr_in)
    .ip:   resd 1
    .port: resw 1
    .pad:  resw 1
endstruc                                  ; 8
struc NPOS                                ; absolute position on the wire: x = ax + fx/65536
    .ax: resd 1
    .az: resd 1
    .fx: resw 1
    .fz: resw 1
    .y:  resd 1                           ; float
endstruc                                  ; 16
struc PSTATE
    .slot:   resb 1
    .boat:   resb 1                       ; ridden boat slot + 1, 0 none
    .flags:  resw 1                       ; PS_*
    .pos:    resb NPOS_size
    .yaw:    resd 1
    .pitch:  resd 1
    .health: resw 1
    .max_health: resw 1
    .level:  resb 1
    .arch:   resb 1                       ; rpg_archetype
    .held:   resb 1                       ; held item id
    .seat:   resb 1                       ; seat + 1 while sitting in a plane (0 pilot ... 3 tail gunner), 0 otherwise
endstruc                                  ; 36
struc MOBREC
    .slot: resb 1
    .type: resb 1
    .faction: resb 1
    .role: resb 1
    .fclass: resb 1
    .fflags: resb 1
    .wid: resb 1
    .vis: resb 1                          ; 1 elite, 2 hurt, 4 burn, 8 poison, 16 chill, 32 frozen, 64 windup, 128 bar
    .pos: resb NPOS_size
    .yaw: resd 1
    .health: resd 1
    .max_health: resd 1
    .level: resw 1
    .stun: resb 1                         ; min(MOB.stun, 255)
    .peer: resb 1
    .mag: resd 1                          ; packed magnitudes the tint/plate read (MG_* in netmobs.asm)
endstruc                                  ; 44
; the EVHUD (events.asm) is the MT_EVENT_STATE payload: the host's one running event, as every client's HUD shows it
struc EVHUD
    .kind:    resb 1                      ; EVK_*
    .state:   resb 1                      ; EVS_*
    .wave:    resb 1                      ; current wave / ambush (1-based), 0 before the first
    .waves:   resb 1                      ; total waves / ambushes
    .faction: resb 1                      ; defended faction
    .left:    resb 1                      ; live attackers
    .protect: resb 1                      ; mob slot of the protected NPC, 255 none
    .flags:   resb 1                      ; EHF_WAIT
    .secs:    resw 1                      ; countdown / break seconds left (ceil(steps/60)), else 0
    .pad:     resw 1
    .ax:      resd 1                      ; absolute cell x: camp centre, or caravan destination
    .az:      resd 1
endstruc                                  ; 20
%if EVHUD_size != 20
%error "EVHUD is the MT_EVENT_STATE payload (20 bytes)"
%endif
struc DROPREC
    .slot: resb 1
    .id: resb 1
    .count: resb 1
    .rar: resb 1                          ; beam_rar
    .dmg: resw 1
    .pad: resw 1
    .pos: resb NPOS_size
endstruc                                  ; 24
struc BOATREC
    .slot: resb 1
    .rider: resb 1                        ; peer slot + 1, 0 none
    .pad: resw 1
    .pos: resb NPOS_size
    .yaw: resd 1
endstruc                                  ; 24
struc PLANEREC
    .slot: resb 1
    .air: resb 1                          ; 1 off the ground
    .occ: resb 4                          ; per seat: peer slot + 1, 0 free
    .pad: resw 1
    .pos: resb NPOS_size
    .yaw: resd 1
    .pitch: resd 1
    .roll: resd 1
    .speed: resd 1
    .vy: resd 1
endstruc                                  ; 44
struc TNTREC
    .fuse: resw 1
    .pad: resw 1
    .pos: resb NPOS_size
endstruc                                  ; 20
struc NETEVENT
    .kind: resb 1                         ; NE_*
    .slot: resb 1
    .reason: resb 1
    .relay: resb 1                        ; 1 when the connection runs through acrelay
    .addr: resb NADDR_size
    .nonce: resd 1
    .name: resb 17
    .pad: resb 3
endstruc                                  ; 36
struc PEER
    .state: resd 1                        ; PEER_*
    .name: resb 17
    .pad0: resb 3
    .ps: resb PSTATE_size                 ; last PSTATE received
    .body: resb BODY_size                 ; proxy in local coordinates (rendering, targeting, hit tests)
    .tx: resd 1                           ; interpolation targets, local floats
    .ty: resd 1
    .tz: resd 1
    .tyaw: resd 1
    .tpitch: resd 1
    .walk: resd 1                         ; float, degrees of walk-cycle phase
    .open_x: resd 1                       ; host: the container this peer has open (absolute), kind 0 = none
    .open_y: resd 1
    .open_z: resd 1
    .open_kind: resd 1
    .put_seq: resd 1                      ; host: last CONT_PUT seq applied from this peer
    .saved: resd 1                        ; host: a PLAYER_SAVE arrived since HOST_CLOSING
endstruc

; the WORLDINFO message a guest joins a world with (netsync.asm builds and sends it, game.asm's game_join reads it)
struc WINFO
    .seed:        resd 1
    .mode:        resd 1
    .time:        resd 1
    .name:        resb 33
    .pvp:         resb 1
    .your_slot:   resb 1
    .cheater:     resb 1
    .spawn_x:     resd 1
    .spawn_y:     resd 1
    .spawn_z:     resd 1
    .standing:    resw 8
    .champions:   resb 1
    .quest:       resb 1
    .quest_state: resb 1
    .boss_tier:   resb 1                   ; WORLDHDR.boss_tier
    .quest_progress: resw 1
    .bounty_n:    resw 1                   ; RPGSAVE.bounty_n: the guest rolls the same bounty
    .world_flags: resb 1                   ; WORLDHDR.world_flags
    .pad:         resb 3
endstruc
%if WINFO_size != 88
%error "WORLDINFO is 88 bytes"
%endif

%define SLEEP_STEPS      120              ; steps in bed until the morning (sleep.asm; PS_ASLEEP in netsync is the same threshold)
