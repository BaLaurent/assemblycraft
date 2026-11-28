; items.asm - inventory, crafting and tool rules.
; Slot refs map straight onto the INVENTORY struct: ref*4 + inv is a slot (0..35), grid cell
; (36..44), the craft result (45), the cursor stack (46, never clickable) or a worn armor
; piece (47..50). Refs 51..77 are the cells of the open furnace/chest (inv_container); refs
; 78..80 are the two ring cells and the amulet cell (INVENTORY.jewelry).
%include "common.inc"
default rel

global inv, inv_sel, craft_size, inv_container
global inv_clear, inv_set_creative_default, inv_add, inv_add_dmg, inv_room_for, inv_held
global inv_consume_held, inv_damage_held, inv_find_hotbar, inv_click
global inv_close_screen, craft_update, inv_count, inv_remove_one, inv_pay, armor_points
global item_break_time, item_harvest_drop, item_attack_damage
global recipes, recipes_end
global special_arrow_recipes, special_arrow_recipes_end
global special_bullet_recipes, special_bullet_recipes_end
global item_recipe_unlocked_special_arrow, item_recipe_unlocked_special_bullet
global recipe_unlocked_for, recipe_gate_count, recipe_gates
global recipe_uses, recipe_have, recipe_sets, recipe_fits, recipe_fill, inv_take_stack

extern item_max_stack, item_tool, item_tier, item_durability, item_attack, item_gear, game_mode
extern item_burn, item_smelt, item_armor_slot, item_armor_points
extern block_hardness, block_tool, block_harvest_level, block_drop
extern audio_play, drops_toss, gun_index
extern rpg_level, rpg_rank, intro_on_crafted

%define CURSOR_COUNT (INVENTORY.cursor + 1)
%define RESULT_COUNT (INVENTORY.result + 1)

section .rodata
align 4
f_pop:    dd 0.5
f_break:  dd 0.9
f_inf:    dd 1.0e30
f_speed:  dd 1.0, 2.0, 4.0, 6.0, 8.0, 12.0 ; dig speed by tool tier (0 = no matching tool)
tier_level: db 0, 1, 2, 3, 4, 1         ; harvest level reached by each tier
align 4
f_hand:   dd 1.5                        ; time factor when the drop is allowed
f_slow:   dd 5.0                        ; time factor when the tool is required but wrong

creative_default: db STONE, DIRT, GRASS, COBBLE, PLANKS, LOG, LEAVES, GLASS, BRICK

; recipe record: w, h, out id, out count, cells[9] (row-major in w x h, 0 = empty)
%macro TOOLS 5                          ; material, pickaxe, axe, shovel, sword
    db 3, 3, %2, 1, %1, %1, %1, 0, STICK, 0, 0, STICK, 0
    db 2, 3, %3, 1, %1, %1, %1, STICK, 0, STICK, 0, 0, 0
    db 2, 3, %3, 1, %1, %1, STICK, %1, STICK, 0, 0, 0, 0
    db 1, 3, %4, 1, %1, STICK, STICK, 0, 0, 0, 0, 0, 0
    db 1, 3, %5, 1, %1, %1, STICK, 0, 0, 0, 0, 0, 0
%endmacro
%macro ARMOR 5                          ; material, helmet, chestplate, leggings, boots
    db 3, 2, %2, 1, %1, %1, %1, %1, 0, %1, 0, 0, 0
    db 3, 3, %3, 1, %1, 0, %1, %1, %1, %1, %1, %1, %1
    db 3, 3, %4, 1, %1, %1, %1, %1, 0, %1, %1, 0, %1
    db 3, 2, %5, 1, %1, 0, %1, %1, 0, %1, 0, 0, 0
%endmacro
; records with the same output must be adjacent (the recipe book groups runs of them)
%macro STORAGE 2                        ; material, block: 3x3 to the block, 1x1 back to 9
    db 3, 3, %2, 1, %1, %1, %1, %1, %1, %1, %1, %1, %1
    db 1, 1, %1, 9, %2, 0, 0, 0, 0, 0, 0, 0, 0
%endmacro
%macro STAIRS 2                         ; material, stairs: two mirrored records
    db 3, 3, %2, 4, %1, 0, 0, %1, %1, 0, %1, %1, %1
    db 3, 3, %2, 4, 0, 0, %1, 0, %1, %1, %1, %1, %1
%endmacro

recipes:
    db 1, 1, PLANKS, 4, LOG, 0, 0, 0, 0, 0, 0, 0, 0
    db 1, 1, PLANKS, 4, PINE_LOG, 0, 0, 0, 0, 0, 0, 0, 0
    db 1, 1, PLANKS, 4, BIRCH_LOG, 0, 0, 0, 0, 0, 0, 0, 0
    db 1, 2, STICK, 4, PLANKS, PLANKS, 0, 0, 0, 0, 0, 0, 0
    db 2, 2, CRAFTING_TABLE, 1, PLANKS, PLANKS, PLANKS, PLANKS, 0, 0, 0, 0, 0
    TOOLS PLANKS, WOOD_PICKAXE, WOOD_AXE, WOOD_SHOVEL, WOOD_SWORD
    TOOLS COBBLE, STONE_PICKAXE, STONE_AXE, STONE_SHOVEL, STONE_SWORD
    db 3, 3, FURNACE, 1, COBBLE, COBBLE, COBBLE, COBBLE, 0, COBBLE, COBBLE, COBBLE, COBBLE
    db 3, 3, CHEST, 1, PLANKS, PLANKS, PLANKS, PLANKS, 0, PLANKS, PLANKS, PLANKS, PLANKS
    TOOLS IRON_INGOT, IRON_PICKAXE, IRON_AXE, IRON_SHOVEL, IRON_SWORD
    TOOLS GOLD_INGOT, GOLD_PICKAXE, GOLD_AXE, GOLD_SHOVEL, GOLD_SWORD
    TOOLS DIAMOND, DIAMOND_PICKAXE, DIAMOND_AXE, DIAMOND_SHOVEL, DIAMOND_SWORD
    db 3, 3, BOW, 1, 0, STICK, STRING, STICK, 0, STRING, 0, STICK, STRING
    db 3, 3, BOW, 1, STRING, STICK, 0, STRING, 0, STICK, STRING, STICK, 0
    db 1, 3, ARROW, 4, FLINT, STICK, FEATHER, 0, 0, 0, 0, 0, 0
    db 2, 2, FLINT_AND_STEEL, 1, IRON_INGOT, 0, 0, FLINT, 0, 0, 0, 0, 0
    db 2, 2, FLINT_AND_STEEL, 1, 0, IRON_INGOT, FLINT, 0, 0, 0, 0, 0, 0
    db 2, 1, FLINT_AND_STEEL, 1, IRON_INGOT, FLINT, 0, 0, 0, 0, 0, 0, 0
    db 3, 3, TNT, 1, GUNPOWDER, SAND, GUNPOWDER, SAND, GUNPOWDER, SAND, GUNPOWDER, SAND, GUNPOWDER
    ARMOR IRON_INGOT, IRON_HELMET, IRON_CHESTPLATE, IRON_LEGGINGS, IRON_BOOTS
    ARMOR GOLD_INGOT, GOLD_HELMET, GOLD_CHESTPLATE, GOLD_LEGGINGS, GOLD_BOOTS
    ARMOR DIAMOND, DIAMOND_HELMET, DIAMOND_CHESTPLATE, DIAMOND_LEGGINGS, DIAMOND_BOOTS
%define I IRON_INGOT
    db 2, 2, PISTOL, 1, I, I, 0, PLANKS, 0, 0, 0, 0, 0
    db 3, 3, MUSKET, 1, 0, 0, I, 0, I, FLINT_AND_STEEL, LOG, 0, 0
    db 3, 2, SHOTGUN, 1, I, I, I, 0, PLANKS, PLANKS, 0, 0, 0
    db 3, 3, KALASHNIKOV, 1, I, I, I, 0, DIAMOND, I, 0, PLANKS, I
    db 3, 3, ROCKET_LAUNCHER, 1, I, I, I, DIAMOND, 0, DIAMOND, I, I, I
    db 1, 2, PISTOL_ROUND, 8, I, GUNPOWDER, 0, 0, 0, 0, 0, 0, 0
    db 2, 1, MUSKET_BALL, 4, I, GUNPOWDER, 0, 0, 0, 0, 0, 0, 0
    db 1, 3, SHOTGUN_SHELL, 4, I, GUNPOWDER, FEATHER, 0, 0, 0, 0, 0, 0
    db 1, 3, RIFLE_ROUND, 16, I, GUNPOWDER, GUNPOWDER, 0, 0, 0, 0, 0, 0
    db 1, 3, ROCKET, 1, I, TNT, GUNPOWDER, 0, 0, 0, 0, 0, 0
%undef I
    db 2, 2, STONE_BRICK, 4, STONE, STONE, STONE, STONE, 0, 0, 0, 0, 0
    db 1, 2, IRON_DAGGER, 1, IRON_INGOT, STICK, 0, 0, 0, 0, 0, 0, 0
    db 1, 2, DIAMOND_DAGGER, 1, DIAMOND, STICK, 0, 0, 0, 0, 0, 0, 0
    db 3, 3, STAFF, 1, 0, 0, GOLD_INGOT, 0, STICK, 0, STICK, 0, 0
    db 1, 2, HEALTH_POTION, 1, APPLE, GLASS, 0, 0, 0, 0, 0, 0, 0
    db 1, 2, MANA_POTION, 1, GOLD_INGOT, GLASS, 0, 0, 0, 0, 0, 0, 0
    db 2, 2, SANDSTONE, 1, SAND, SAND, SAND, SAND, 0, 0, 0, 0, 0
    db 2, 1, MOSSY_COBBLESTONE, 1, COBBLE, LEAVES, 0, 0, 0, 0, 0, 0, 0
    db 2, 1, MOSSY_STONE_BRICK, 1, STONE_BRICK, LEAVES, 0, 0, 0, 0, 0, 0, 0
    db 3, 3, BOOKSHELF, 1, PLANKS, PLANKS, PLANKS, STICK, STICK, STICK, PLANKS, PLANKS, PLANKS
    db 2, 2, WOOL, 1, STRING, STRING, STRING, STRING, 0, 0, 0, 0, 0
    STORAGE IRON_INGOT, IRON_BLOCK
    STORAGE GOLD_INGOT, GOLD_BLOCK
    STORAGE DIAMOND, DIAMOND_BLOCK
    STORAGE COAL, COAL_BLOCK
    db 3, 1, PLANK_SLAB, 6, PLANKS, PLANKS, PLANKS, 0, 0, 0, 0, 0, 0
    db 3, 1, COBBLE_SLAB, 6, COBBLE, COBBLE, COBBLE, 0, 0, 0, 0, 0, 0
    db 3, 1, STONE_BRICK_SLAB, 6, STONE_BRICK, STONE_BRICK, STONE_BRICK, 0, 0, 0, 0, 0, 0
    db 3, 1, BRICK_SLAB, 6, BRICK, BRICK, BRICK, 0, 0, 0, 0, 0, 0
    db 3, 1, SANDSTONE_SLAB, 6, SANDSTONE, SANDSTONE, SANDSTONE, 0, 0, 0, 0, 0, 0
    STAIRS PLANKS, PLANK_STAIRS
    STAIRS COBBLE, COBBLE_STAIRS
    STAIRS STONE_BRICK, STONE_BRICK_STAIRS
    STAIRS BRICK, BRICK_STAIRS
    STAIRS SANDSTONE, SANDSTONE_STAIRS
    db 2, 3, WOOD_DOOR, 3, PLANKS, PLANKS, PLANKS, PLANKS, PLANKS, PLANKS, 0, 0, 0
    db 2, 3, IRON_DOOR, 3, IRON_INGOT, IRON_INGOT, IRON_INGOT, IRON_INGOT, IRON_INGOT, IRON_INGOT, 0, 0, 0
    db 3, 2, TRAPDOOR, 2, PLANKS, PLANKS, PLANKS, PLANKS, PLANKS, PLANKS, 0, 0, 0
    db 3, 3, LADDER, 3, STICK, 0, STICK, STICK, STICK, STICK, STICK, 0, STICK
    db 1, 2, TORCH, 4, COAL, STICK, 0, 0, 0, 0, 0, 0, 0
    db 3, 2, FENCE, 3, PLANKS, STICK, PLANKS, PLANKS, STICK, PLANKS, 0, 0, 0
    db 3, 2, GLASS_PANE, 16, GLASS, GLASS, GLASS, GLASS, GLASS, GLASS, 0, 0, 0
    db 3, 3, IRON_HAMMER, 1, IRON_INGOT, IRON_INGOT, IRON_INGOT, IRON_INGOT, STICK, IRON_INGOT, 0, STICK, 0
    db 3, 3, DIAMOND_HAMMER, 1, DIAMOND, DIAMOND, DIAMOND, DIAMOND, STICK, DIAMOND, 0, STICK, 0
    db 3, 3, IRON_SPEAR, 1, 0, 0, IRON_INGOT, 0, STICK, 0, STICK, 0, 0
    db 3, 3, DIAMOND_SPEAR, 1, 0, 0, DIAMOND, 0, STICK, 0, STICK, 0, 0
    db 3, 2, BED, 1, WOOL, WOOL, WOOL, PLANKS, PLANKS, PLANKS, 0, 0, 0
    db 3, 2, BOAT, 1, PLANKS, 0, PLANKS, PLANKS, PLANKS, PLANKS, 0, 0, 0
    ; 0.10.4: two more guns and the four attachments (fitting one onto a gun is craft_fit's job)
%define I IRON_INGOT
    db 3, 2, REVOLVER, 1, I, I, GOLD_INGOT, 0, PLANKS, 0, 0, 0, 0
    db 3, 2, HUNTING_RIFLE, 1, I, I, I, PLANKS, PLANKS, GLASS_PANE, 0, 0, 0
    db 3, 1, SCOPE, 1, I, GLASS_PANE, I, 0, 0, 0, 0, 0, 0
    db 1, 3, EXTENDED_MAG, 1, I, GOLD_INGOT, I, 0, 0, 0, 0, 0, 0
    db 3, 1, RIFLED_BARREL, 1, I, I, DIAMOND, 0, 0, 0, 0, 0, 0
    db 3, 1, COMPENSATOR, 1, FLINT, I, FLINT, 0, 0, 0, 0, 0, 0
%undef I
    ; 0.13: the plane's five components and the plane itself (about 35 iron ingots in all)
%define I IRON_INGOT
    db 3, 3, PLANE_ENGINE, 1, GUNPOWDER, I, 0, I, IRON_BLOCK, I, 0, I, COAL
    db 3, 3, PLANE_WING, 1, I, I, I, I, WOOL, WOOL, I, WOOL, WOOL
    db 3, 3, PLANE_FUSELAGE, 1, I, I, I, GLASS, GLASS, GLASS, I, I, I
    db 3, 3, PLANE_PROP, 1, 0, I, 0, I, STICK, I, 0, STICK, 0
    db 3, 3, PLANE_TAIL, 1, WOOL, WOOL, WOOL, I, STICK, I, 0, I, 0
%undef I
    db 3, 3, PLANE, 1, 0, PLANE_PROP, 0, PLANE_WING, PLANE_ENGINE, PLANE_WING, 0, PLANE_FUSELAGE, PLANE_TAIL
; special ammo recipes: separate runs (same output as the base recipes) so the recipe book shows them as
; their own entries. They are gated by class and level (see recipe_unlocked).
special_arrow_recipes:
    db 3, 1, ARROW, 2, FLINT, STICK, GUNPOWDER, 0, 0, 0, 0, 0, 0
    db 3, 1, ARROW, 2, IRON_INGOT, STICK, FLINT, 0, 0, 0, 0, 0, 0
    db 3, 1, ARROW, 2, STICK, GUNPOWDER, COAL, 0, 0, 0, 0, 0, 0
special_arrow_recipes_end:
special_bullet_recipes:
    db 2, 1, PISTOL_ROUND, 4, GOLD_INGOT, GUNPOWDER, 0, 0, 0, 0, 0, 0, 0
    db 2, 1, PISTOL_ROUND, 4, IRON_INGOT, COAL, 0, 0, 0, 0, 0, 0, 0
    db 3, 1, PISTOL_ROUND, 4, IRON_INGOT, IRON_INGOT, GUNPOWDER, 0, 0, 0, 0, 0, 0
special_bullet_recipes_end:
recipes_end:

; recipe_gate_count / recipe_gates: per-recipe unlock gates for the special ammo recipes.
; Each entry is 24 bytes: start ptr, end ptr, min level, arch (0 = any), padding.
global recipe_gate_count, recipe_gates
recipe_gate_count: dd 6
recipe_gates:
    dq special_arrow_recipes + 0*RECIPE_SIZE, special_arrow_recipes + 1*RECIPE_SIZE
    db 5, ARCH_ARCHER
    times 6 db 0
    dq special_arrow_recipes + 1*RECIPE_SIZE, special_arrow_recipes + 2*RECIPE_SIZE
    db 10, ARCH_ARCHER
    times 6 db 0
    dq special_arrow_recipes + 2*RECIPE_SIZE, special_arrow_recipes + 3*RECIPE_SIZE
    db 15, ARCH_ARCHER
    times 6 db 0
    dq special_bullet_recipes + 0*RECIPE_SIZE, special_bullet_recipes + 1*RECIPE_SIZE
    db 5, ARCH_MARKSMAN
    times 6 db 0
    dq special_bullet_recipes + 1*RECIPE_SIZE, special_bullet_recipes + 2*RECIPE_SIZE
    db 10, ARCH_MARKSMAN
    times 6 db 0
    dq special_bullet_recipes + 2*RECIPE_SIZE, special_bullet_recipes + 3*RECIPE_SIZE
    db 15, ARCH_MARKSMAN
    times 6 db 0

section .data
align 4
inv_sel:    dd 0
craft_size: dd 2                        ; 2 = inventory grid, 3 = crafting table

section .bss
align 4
inv: resb INVENTORY_size
alignb 8
inv_container: resq 1                   ; CONTAINER* of the open furnace/chest, or 0

section .text

; inv_clear() - empties every slot, the grid, the result and the cursor
inv_clear:
    lea     rdi, [inv]
    mov     ecx, INVENTORY_size / 4
    xor     eax, eax
    rep     stosd
    ret

; inv_set_creative_default() - hotbar = the nine creative blocks, count 1
inv_set_creative_default:
    lea     rsi, [creative_default]
    lea     rdi, [inv]
    xor     ecx, ecx
.l:
    movzx   eax, byte [rsi + rcx]
    or      eax, 0x100                  ; count 1, dmg 0
    mov     [rdi + rcx*4], eax
    inc     ecx
    cmp     ecx, HOTBAR_SLOTS
    jb      .l
    ret

; add_cells(rdi base, esi ncells, edx id, ecx count, r8d dmg) -> eax leftover
; Fills the ncells stacks at base: merges into same-id undamaged stacks first (a damaged item
; never merges), then empty cells, each stack capped at item_max_stack.
add_cells:
    mov     eax, edx
    lea     r9, [item_max_stack]
    movzx   r10d, byte [r9 + rax]
    mov     eax, ecx                    ; eax = count still to place
    test    r10d, r10d
    jz      .done                       ; not an item: nothing fits
    mov     r9d, esi                    ; r9d = ncells
    test    r8d, r8d
    jnz     .pass2                      ; damaged tools never merge
    xor     r11d, r11d
.p1:
    cmp     r11d, r9d
    jae     .pass2
    test    eax, eax
    jz      .done
    lea     rsi, [rdi + r11*4]
    cmp     byte [rsi], dl
    jne     .p1n
    cmp     word [rsi + 2], 0
    jne     .p1n
    movzx   ecx, byte [rsi + 1]
    cmp     ecx, r10d
    jae     .p1n
    neg     ecx
    add     ecx, r10d                   ; room in this stack
    cmp     ecx, eax
    cmova   ecx, eax
    add     [rsi + 1], cl
    sub     eax, ecx
.p1n:
    inc     r11d
    jmp     .p1
.pass2:
    xor     r11d, r11d
.p2:
    cmp     r11d, r9d
    jae     .done
    test    eax, eax
    jz      .done
    lea     rsi, [rdi + r11*4]
    cmp     byte [rsi + 1], 0
    jne     .p2n
    mov     ecx, eax
    cmp     ecx, r10d
    cmova   ecx, r10d                   ; take = min(count, max)
    mov     [rsi], dl
    mov     [rsi + 1], cl
    mov     [rsi + 2], r8w
    sub     eax, ecx
.p2n:
    inc     r11d
    jmp     .p2
.done:
    ret

; inv_add(edi id, esi count) -> eax leftover that did not fit
inv_add:
    xor     edx, edx
; inv_add_dmg(edi id, esi count, edx dmg) -> eax leftover (damaged tools never merge)
inv_add_dmg:
    mov     ecx, esi                    ; add_cells(inv, 36, id, count, dmg)
    mov     r8d, edx
    mov     edx, edi
    lea     rdi, [inv]
    mov     esi, INV_SLOTS
    jmp     add_cells

; inv_room_for(edi id) -> eax how many of this item fit in the 36 slots
inv_room_for:
    mov     edi, edi
    lea     rax, [item_max_stack]
    movzx   r10d, byte [rax + rdi]
    xor     eax, eax
    test    r10d, r10d
    jz      .ret
    lea     rsi, [inv]
    xor     ecx, ecx
.l:
    cmp     byte [rsi + rcx*4 + 1], 0
    jne     .occ
    add     eax, r10d
    jmp     .n
.occ:
    cmp     byte [rsi + rcx*4], dil
    jne     .n
    cmp     word [rsi + rcx*4 + 2], 0
    jne     .n
    movzx   edx, byte [rsi + rcx*4 + 1]
    cmp     edx, r10d
    jae     .n
    add     eax, r10d
    sub     eax, edx
.n:
    inc     ecx
    cmp     ecx, INV_SLOTS
    jb      .l
.ret:
    ret

; rax = &inv.slots[inv_sel] (clobbers rcx)
%macro HELD_RAX 0
    mov     eax, [inv_sel]
    lea     rcx, [inv]
    lea     rax, [rcx + rax*4]
%endmacro

; inv_held() -> rax ITEMSTACK*
inv_held:
    HELD_RAX
    ret

; inv_consume_held(edi n)
inv_consume_held:
    HELD_RAX
    movzx   ecx, byte [rax + 1]
    cmp     ecx, edi
    ja      .sub
    mov     dword [rax], 0
    ret
.sub:
    sub     [rax + 1], dil
    ret

; inv_damage_held(edi amount) -> eax 1 if the held tool broke. Only items with a durability wear
; (tools, flint and steel); gear never does, so it returns 0 with the stack untouched.
inv_damage_held:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    HELD_RAX
    mov     rbx, rax
    movzx   ecx, byte [rbx]
    lea     rdx, [item_durability]
    movzx   edx, word [rdx + rcx*2]
    test    edx, edx
    jz      .no                         ; no durability: the item never wears
    movzx   eax, word [rbx + 2]
    add     eax, edi
    cmp     eax, edx
    jae     .break
    mov     [rbx + 2], ax
.no:
    xor     eax, eax
    jmp     .ret
.break:
    mov     dword [rbx], 0
    mov     edi, SND_TOOL_BREAK
    movss   xmm0, [f_break]
    call    audio_play
    mov     eax, 1
.ret:
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

; inv_find_hotbar(edi id) -> eax slot 0..8 or -1
inv_find_hotbar:
    lea     rsi, [inv]
    xor     ecx, ecx
.l:
    cmp     byte [rsi + rcx*4 + 1], 0
    je      .n
    cmp     byte [rsi + rcx*4], dil
    je      .found
.n:
    inc     ecx
    cmp     ecx, HOTBAR_SLOTS
    jb      .l
    mov     eax, -1
    ret
.found:
    mov     eax, ecx
    ret

; inv_count(edi id) -> eax total of that item over the 36 slots
inv_count:
    lea     rsi, [inv]
    xor     eax, eax
    xor     ecx, ecx
.l:
    cmp     byte [rsi + rcx*4], dil
    jne     .n
    movzx   edx, byte [rsi + rcx*4 + 1]
    add     eax, edx
.n:
    inc     ecx
    cmp     ecx, INV_SLOTS
    jb      .l
    ret

; inv_remove_one(edi id) -> eax 1 if one was taken from the first of the 36 slots holding it
inv_remove_one:
    lea     rsi, [inv]
    xor     ecx, ecx
.l:
    cmp     byte [rsi + rcx*4 + 1], 0
    je      .n
    cmp     byte [rsi + rcx*4], dil
    je      .found
.n:
    inc     ecx
    cmp     ecx, INV_SLOTS
    jb      .l
    xor     eax, eax
    ret
.found:
    dec     byte [rsi + rcx*4 + 1]
    jnz     .ok
    mov     dword [rsi + rcx*4], 0
.ok:
    mov     eax, 1
    ret

; inv_pay(edi id, esi n) -> eax 1 when the 36 slots hold n of that item: they are taken (the first stacks holding it
; give them up). 0, and nothing taken, when they hold fewer. The one way coins (and any price) leave the pack: a
; respec, the King's tribute, a trade, a reforge.
; ebx = the item, r12d = how many are left to take
inv_pay:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    mov     ebx, edi
    mov     r12d, esi
    call    inv_count                   ; (edi is still the item)
    cmp     eax, r12d
    jb      .no
    test    r12d, r12d
    jz      .yes
.take:
    mov     edi, ebx
    call    inv_remove_one
    dec     r12d
    jnz     .take
.yes:
    mov     eax, 1
    jmp     .ret
.no:
    xor     eax, eax
.ret:
    pop     r12
    pop     rbx
    pop     rbp
    ret

; inv_take_stack(edi id) -> eax the first of the 36 slots holding that item, taken whole (count
; and wear intact); the slot is emptied. 0 when the inventory holds none.
inv_take_stack:
    lea     rsi, [inv]
    xor     ecx, ecx
.l:
    cmp     byte [rsi + rcx*4 + 1], 0
    je      .n
    cmp     byte [rsi + rcx*4], dil
    je      .found
.n:
    inc     ecx
    cmp     ecx, INV_SLOTS
    jb      .l
    xor     eax, eax
    ret
.found:
    mov     eax, [rsi + rcx*4]
    mov     dword [rsi + rcx*4], 0
    ret

; armor_points() -> eax sum of item_armor_points over the worn pieces
armor_points:
    lea     rsi, [inv + INVENTORY.armor]
    lea     r8, [item_armor_points]
    xor     eax, eax
    xor     ecx, ecx
.l:
    cmp     byte [rsi + rcx*4 + 1], 0
    je      .n
    movzx   edx, byte [rsi + rcx*4]
    movzx   edx, byte [r8 + rdx]
    add     eax, edx
.n:
    inc     ecx
    cmp     ecx, 4
    jb      .l
    ret

; craft_update() - recomputes inv.result from the active craft_size x craft_size grid: the first
; recipe that matches, else craft_fit's attachment fitting, else nothing
craft_update:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    lea     r8, [inv]
    mov     r9d, [craft_size]
    mov     r10d, 9                     ; min row
    mov     r11d, -1                    ; max row
    mov     esi, 9                      ; min col
    mov     edi, -1                     ; max col
    xor     eax, eax
.r:
    xor     ecx, ecx
.c:
    lea     edx, [rax + rax*2]
    add     edx, ecx
    cmp     byte [r8 + INVENTORY.grid + rdx*4 + 1], 0
    je      .cn
    cmp     eax, r10d
    cmovl   r10d, eax
    cmp     eax, r11d
    cmovg   r11d, eax
    cmp     ecx, esi
    cmovl   esi, ecx
    cmp     ecx, edi
    cmovg   edi, ecx
.cn:
    inc     ecx
    cmp     ecx, r9d
    jb      .c
    inc     eax
    cmp     eax, r9d
    jb      .r
    cmp     r11d, -1
    je      .empty
    sub     edi, esi
    inc     edi                         ; w
    sub     r11d, r10d
    inc     r11d                        ; h
    lea     eax, [r10 + r10*2]
    add     eax, esi
    lea     r12, [r8 + rax*4 + INVENTORY.grid]  ; top-left of the bounding box
    lea     rbx, [recipes]
    lea     r9, [recipes_end]
.rec:
    cmp     rbx, r9
    jae     .attach
    movzx   eax, byte [rbx]
    cmp     eax, edi
    jne     .next
    movzx   eax, byte [rbx + 1]
    cmp     eax, r11d
    jne     .next
    lea     r14, [rbx + 4]
    mov     r13, r12
    xor     r15d, r15d
.row:
    xor     ecx, ecx
.col:
    xor     edx, edx
    cmp     byte [r13 + rcx*4 + 1], 0
    je      .g0
    movzx   edx, byte [r13 + rcx*4]
.g0:
    cmp     dl, [r14]
    jne     .next
    inc     r14
    inc     ecx
    cmp     ecx, edi
    jb      .col
    add     r13, 12                     ; next grid row (3 cells * 4 bytes)
    inc     r15d
    cmp     r15d, r11d
    jb      .row
    call    recipe_unlocked_for
    test    eax, eax
    jz      .next
    movzx   eax, byte [rbx + 2]
    movzx   edx, byte [rbx + 3]
    shl     edx, 8
    or      eax, edx
    mov     [r8 + INVENTORY.result], eax
    jmp     .ret
.next:
    add     rbx, RECIPE_SIZE
    jmp     .rec
.attach:                                ; no recipe: maybe an attachment onto a firearm
    sub     rsp, 8                      ; five pushes leave rsp 8 off
    call    craft_fit
    add     rsp, 8
    mov     [inv + INVENTORY.result], eax
    jmp     .ret
.empty:
    mov     dword [r8 + INVENTORY.result], 0
.ret:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; craft_fit() -> eax the result stack (id | count << 8 | dmg << 16) of fitting an attachment onto a
; firearm, 0 when nothing fits. The active craft_size x craft_size grid must hold exactly two stacks:
; a firearm (gun_index >= 0) and an attachment (SCOPE..COMPENSATOR) the firearm does not carry yet.
; The result is that firearm, count 1, with its dmg word | the attachment's bit (ATT_SCOPE << (id -
; SCOPE)): the rounds loaded stay. Taking it consumes both stacks like any recipe (craft_consume).
; r12, r13 = the two stacks (the attachment last), r14d = stacks seen, then the attachment's index
craft_fit:
    push    rbp
    mov     rbp, rsp
    push    r12
    push    r13
    push    r14
    sub     rsp, 8                      ; four pushes leave rsp 8 off
    lea     rsi, [inv + INVENTORY.grid]
    mov     r8d, [craft_size]
    xor     r12d, r12d
    xor     r13d, r13d
    xor     r14d, r14d
    xor     eax, eax                    ; row
.row:
    xor     ecx, ecx                    ; column
.col:
    lea     edx, [rax + rax*2]
    add     edx, ecx
    lea     rdx, [rsi + rdx*4]          ; this cell of the 3-wide grid
    cmp     byte [rdx + 1], 0
    je      .next
    inc     r14d
    cmp     r14d, 1
    jne     .second
    mov     r12, rdx
    jmp     .next
.second:
    mov     r13, rdx
.next:
    inc     ecx
    cmp     ecx, r8d
    jb      .col
    inc     eax
    cmp     eax, r8d
    jb      .row
    cmp     r14d, 2
    jne     .none                       ; a lone stack, none, or three or more
    movzx   eax, byte [r13]             ; the second stack is the attachment, else the first must be
    sub     eax, SCOPE
    cmp     eax, COMPENSATOR - SCOPE
    jbe     .have_att
    xchg    r12, r13
    movzx   eax, byte [r13]
    sub     eax, SCOPE
    cmp     eax, COMPENSATOR - SCOPE
    ja      .none
.have_att:
    mov     r14d, eax                   ; the attachment: 0 .. COMPENSATOR - SCOPE
    movzx   edi, byte [r12]
    call    gun_index
    test    eax, eax
    js      .none                       ; the other stack is no firearm
    mov     ecx, r14d
    mov     edx, ATT_SCOPE
    shl     edx, cl                     ; the attachment's bit
    movzx   eax, word [r12 + 2]
    test    eax, edx
    jnz     .none                       ; this one is fitted already
    or      eax, edx
    shl     eax, 16                     ; dmg
    movzx   ecx, byte [r12]
    or      eax, ecx                    ; id
    or      eax, 0x100                  ; count 1
    jmp     .out
.none:
    xor     eax, eax
.out:
    add     rsp, 8
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    ret

; craft_consume() - the result is taken: it counts toward the first steps (intro_on_crafted), then 1
; is removed from every non-empty active grid cell, then craft_update
craft_consume:
    push    rbp
    mov     rbp, rsp
    movzx   edi, byte [inv + INVENTORY.result]
    call    intro_on_crafted
    lea     rsi, [inv]
    mov     r8d, [craft_size]
    xor     eax, eax
.r:
    xor     ecx, ecx
.c:
    lea     edx, [rax + rax*2]
    add     edx, ecx
    lea     rdx, [rsi + rdx*4 + INVENTORY.grid]
    cmp     byte [rdx + 1], 0
    je      .n
    dec     byte [rdx + 1]
    jnz     .n
    mov     dword [rdx], 0
.n:
    inc     ecx
    cmp     ecx, r8d
    jb      .c
    inc     eax
    cmp     eax, r8d
    jb      .r
    call    craft_update
    pop     rbp
    ret

; return_stack(rdi ITEMSTACK*) - adds the stack to the inventory, tosses what does not fit
; in front of the player, clears it
return_stack:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     rbx, rdi
    cmp     byte [rbx + 1], 0
    je      .z
    movzx   edi, byte [rbx]
    movzx   esi, byte [rbx + 1]
    movzx   edx, word [rbx + 2]
    call    inv_add_dmg
    test    eax, eax
    jz      .z
    movzx   edi, byte [rbx]
    mov     esi, eax
    movzx   edx, word [rbx + 2]
    call    drops_toss
.z:
    mov     dword [rbx], 0
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

; inv_close_screen() - grid and cursor items go back to the inventory; no container stays open
inv_close_screen:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    lea     rbx, [inv + INVENTORY.grid]
    xor     r12d, r12d
.l:
    lea     rdi, [rbx + r12*4]
    call    return_stack
    inc     r12d
    cmp     r12d, 9
    jb      .l
    lea     rdi, [inv + INVENTORY.cursor]
    call    return_stack
    mov     qword [inv_container], 0
    mov     dword [craft_size], 2
    call    craft_update
    pop     r12
    pop     rbx
    pop     rbp
    ret

; ---- recipe book support ------------------------------------------------------------------
; A recipe record is w, h, out id, out count, cells[9] (row-major in w x h, 0 = empty).

; recipe_uses(rdi rec, esi id) -> eax how many cells of the recipe hold that ingredient
recipe_uses:
    xor     eax, eax
    xor     ecx, ecx
.l:
    cmp     [rdi + 4 + rcx], sil
    jne     .n
    inc     eax
.n:
    inc     ecx
    cmp     ecx, 9
    jb      .l
    ret

; recipe_have(edi id) -> eax how many of that item the 36 slots and the 9 grid cells hold
recipe_have:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    movzx   r12d, dil
    call    inv_count
    mov     ebx, eax
    lea     rsi, [inv + INVENTORY.grid]
    xor     ecx, ecx
.l:
    cmp     byte [rsi + rcx*4], r12b
    jne     .n
    movzx   edx, byte [rsi + rcx*4 + 1]
    add     ebx, edx
.n:
    inc     ecx
    cmp     ecx, 9
    jb      .l
    mov     eax, ebx
    pop     r12
    pop     rbx
    pop     rbp
    ret

; recipe_fits(rdi rec) -> eax 1 if the recipe fits the active grid: w <= craft_size and
; h <= craft_size
recipe_fits:
    mov     eax, [craft_size]
    movzx   ecx, byte [rdi]
    cmp     ecx, eax
    ja      .no
    movzx   ecx, byte [rdi + 1]
    cmp     ecx, eax
    ja      .no
    mov     eax, 1
    ret
.no:
    xor     eax, eax
    ret

; recipe_sets(rdi rec) -> eax how many times the recipe can be made from the 36 slots plus the
; current grid: for each distinct ingredient floor(held / cells using it), the smallest of those,
; capped by the smallest item_max_stack among the ingredients (that is what one grid cell holds).
; 0 when any ingredient is missing. The grid size is not looked at (recipe_fits does that).
recipe_sets:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 8                      ; [rsp] = uses of the ingredient at hand
    mov     rbx, rdi
    mov     r13d, 0xFFFF                ; smallest held / uses
    mov     r14d, 255                   ; smallest max stack; 255 = no ingredient seen yet
    xor     r12d, r12d                  ; cell
.cell:
    movzx   r15d, byte [rbx + 4 + r12]
    test    r15d, r15d
    jz      .next
    xor     ecx, ecx
.dup:                                   ; only the first cell holding an ingredient counts it
    cmp     ecx, r12d
    jae     .new
    cmp     [rbx + 4 + rcx], r15b
    je      .next
    inc     ecx
    jmp     .dup
.new:
    mov     rdi, rbx
    mov     esi, r15d
    call    recipe_uses
    mov     [rsp], eax
    mov     edi, r15d
    call    recipe_have
    xor     edx, edx
    div     dword [rsp]
    cmp     eax, r13d
    cmovb   r13d, eax
    lea     rax, [item_max_stack]
    movzx   eax, byte [rax + r15]
    cmp     eax, r14d
    cmovb   r14d, eax
.next:
    inc     r12d
    cmp     r12d, 9
    jb      .cell
    xor     eax, eax
    cmp     r14d, 255
    je      .ret                        ; no ingredient at all: nothing to make
    mov     eax, r13d
    cmp     eax, r14d
    cmova   eax, r14d
.ret:
    add     rsp, 8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; recipe_fill(rdi rec, esi max_sets) -> eax sets placed
; Lays the recipe out in the grid, top-left aligned, with as many sets as the inventory holds (at
; most max_sets): the grid first goes back to the inventory, then every ingredient cell {id, n}
; is taken from slots 0..35 in order (an ingredient that does not stack moves its slot's stack as
; it is, wear kept). craft_update then fills the result. 0, and nothing touched, when the
; recipe does not fit the grid or something is missing.
recipe_fill:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 8                      ; [rsp] ingredient, [rsp + 4] items taken
    mov     rbx, rdi
    mov     r12d, esi                   ; max_sets
    call    recipe_fits
    test    eax, eax
    jz      .none
    mov     rdi, rbx
    call    recipe_sets
    test    eax, eax
    jz      .none
    lea     r13, [inv + INVENTORY.grid]
    xor     r14d, r14d
.back:                                  ; the grid goes back to the inventory first
    lea     rdi, [r13 + r14*4]
    call    return_stack
    inc     r14d
    cmp     r14d, 9
    jb      .back
    mov     rdi, rbx
    call    recipe_sets                 ; now from the inventory alone
    cmp     eax, r12d
    cmova   eax, r12d
    mov     r12d, eax                   ; n
    test    eax, eax
    jz      .done
    xor     r14d, r14d                  ; row
.row:
    xor     r15d, r15d                  ; column
.col:
    movzx   eax, byte [rbx]             ; w
    imul    eax, r14d
    add     eax, r15d
    movzx   edi, byte [rbx + 4 + rax]   ; the recipe cell
    test    edi, edi
    jz      .skip
    lea     rcx, [item_max_stack]
    cmp     byte [rcx + rdi], 1
    ja      .many
    call    inv_take_stack              ; does not stack: the slot's stack as it is
    jmp     .store
.many:
    mov     [rsp], edi
    mov     dword [rsp + 4], 0
.take:
    mov     edi, [rsp]
    call    inv_remove_one
    inc     dword [rsp + 4]
    mov     eax, [rsp + 4]
    cmp     eax, r12d
    jb      .take
    mov     eax, r12d
    shl     eax, 8
    or      eax, [rsp]                  ; {id, n, 0}
.store:
    lea     ecx, [r14 + r14*2]
    add     ecx, r15d                   ; grid cell 3 * row + column
    mov     [r13 + rcx*4], eax
.skip:
    inc     r15d
    movzx   eax, byte [rbx]
    cmp     r15d, eax
    jb      .col
    inc     r14d
    movzx   eax, byte [rbx + 1]
    cmp     r14d, eax
    jb      .row
.done:
    call    craft_update
    mov     eax, r12d
    jmp     .out
.none:
    xor     eax, eax
.out:
    add     rsp, 8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; inv_click(edi slotref, esi button 0 left/1 right, edx shift) -> eax 1 if anything changed
; Refs: 0..35 slots, 36..44 grid, 45 craft result, 46 none (the cursor), 47..50 armor,
; 51..77 cells of the open container (inv_container), 78..80 jewelry (ring, ring, amulet).
; Shift-clicking armor, a ring or an amulet from the inventory fills its worn cell only on the survival
; inventory screen (craft_size 2, survival, no container): no other screen draws those cells.
inv_click:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 8
    mov     r13d, edi                   ; ref
    mov     r14d, esi                   ; button
    mov     r15d, edx                   ; shift
    lea     r12, [inv]
    cmp     r13d, SLOTREF_RESULT
    je      .result
    ja      .high
    lea     rbx, [r12 + r13*4]          ; slot or grid cell: inv + ref*4
    jmp     .have
.high:
    cmp     r13d, SLOTREF_ARMOR
    jb      .none                       ; 46: the cursor is never clickable
    cmp     r13d, SLOTREF_CONTAINER
    jb      .armor_cell
    cmp     r13d, SLOTREF_CONTAINER + 26
    ja      .jewelry
    mov     rax, [inv_container]
    test    rax, rax
    jz      .none
    lea     ecx, [r13 - SLOTREF_CONTAINER]
    cmp     byte [rax + CONTAINER.kind], CONT_FURNACE
    jne     .cont_cell
    cmp     ecx, 2
    ja      .none                       ; a furnace has three cells
.cont_cell:
    lea     rbx, [rax + CONTAINER.slots + rcx*4]
    jmp     .have
.jewelry:
    lea     eax, [r13 - SLOTREF_JEWELRY]
    cmp     eax, 2
    ja      .none                       ; past the amulet cell
    lea     rbx, [r12 + INVENTORY.jewelry + rax*4]
    jmp     .have
.armor_cell:
    lea     rbx, [r12 + r13*4]          ; the armor row follows the cursor: inv + ref*4
.have:
    test    r15d, r15d
    jnz     .shift
    cmp     r13d, SLOTREF_ARMOR
    jb      .plain
    cmp     r13d, SLOTREF_CONTAINER
    jb      .armor_rule
    cmp     r13d, SLOTREF_JEWELRY
    jae     .jewel_rule
    mov     rax, [inv_container]
    cmp     byte [rax + CONTAINER.kind], CONT_FURNACE
    jne     .plain
    cmp     r13d, SLOTREF_CONTAINER + 2
    je      .output_rule
    cmp     r13d, SLOTREF_CONTAINER + 1
    jne     .plain
    cmp     byte [r12 + CURSOR_COUNT], 0
    je      .plain
    movzx   ecx, byte [r12 + INVENTORY.cursor]
    lea     rdx, [item_burn]
    cmp     word [rdx + rcx*2], 0
    je      .none                       ; fuel cell: only fuel goes in
.plain:
    test    r14d, r14d
    jnz     .right

    ; left click: take / put / merge / swap
    cmp     byte [r12 + CURSOR_COUNT], 0
    jne     .l_cur
    cmp     byte [rbx + 1], 0
    je      .none
    mov     eax, [rbx]
    mov     [r12 + INVENTORY.cursor], eax
    mov     dword [rbx], 0
    jmp     .changed
.l_cur:
    cmp     byte [rbx + 1], 0
    jne     .l_both
    mov     eax, [r12 + INVENTORY.cursor]
    mov     [rbx], eax
    mov     dword [r12 + INVENTORY.cursor], 0
    jmp     .changed
.l_both:
    mov     eax, [rbx]
    mov     ecx, [r12 + INVENTORY.cursor]
    cmp     al, cl
    jne     .swap
    test    eax, 0xFFFF0000
    jnz     .swap
    test    ecx, 0xFFFF0000
    jnz     .swap
    movzx   edx, al
    lea     rsi, [item_max_stack]
    movzx   edx, byte [rsi + rdx]       ; max
    cmp     edx, 1
    jbe     .swap
    movzx   esi, byte [rbx + 1]
    cmp     edx, esi
    jbe     .none                       ; stack already full
    sub     edx, esi                    ; room
    movzx   ecx, byte [r12 + CURSOR_COUNT]
    cmp     ecx, edx
    cmova   ecx, edx                    ; n = min(cursor, room)
    add     [rbx + 1], cl
    sub     [r12 + CURSOR_COUNT], cl
    jnz     .changed
    mov     dword [r12 + INVENTORY.cursor], 0
    jmp     .changed

    ; right click: split / place one / add one / swap
.right:
    cmp     byte [r12 + CURSOR_COUNT], 0
    jne     .r_cur
    cmp     byte [rbx + 1], 0
    je      .none
    movzx   ecx, byte [rbx + 1]
    lea     eax, [rcx + 1]
    shr     eax, 1                      ; cursor takes ceil(n/2)
    mov     edx, [rbx]
    mov     [r12 + INVENTORY.cursor], edx
    mov     [r12 + CURSOR_COUNT], al
    sub     ecx, eax
    jnz     .r_keep
    mov     dword [rbx], 0
    jmp     .changed
.r_keep:
    mov     [rbx + 1], cl
    jmp     .changed
.r_cur:
    cmp     byte [rbx + 1], 0
    jne     .r_both
    mov     eax, [r12 + INVENTORY.cursor]
    mov     [rbx], eax
    mov     byte [rbx + 1], 1
    dec     byte [r12 + CURSOR_COUNT]
    jnz     .changed
    mov     dword [r12 + INVENTORY.cursor], 0
    jmp     .changed
.r_both:
    mov     eax, [rbx]
    mov     ecx, [r12 + INVENTORY.cursor]
    cmp     al, cl
    jne     .swap
    test    eax, 0xFFFF0000
    jnz     .swap
    test    ecx, 0xFFFF0000
    jnz     .swap
    movzx   edx, al
    lea     rsi, [item_max_stack]
    movzx   edx, byte [rsi + rdx]
    movzx   esi, byte [rbx + 1]
    cmp     esi, edx
    jae     .swap
    inc     byte [rbx + 1]
    dec     byte [r12 + CURSOR_COUNT]
    jnz     .changed
    mov     dword [r12 + INVENTORY.cursor], 0
    jmp     .changed
.swap:
    mov     eax, [rbx]
    mov     ecx, [r12 + INVENTORY.cursor]
    mov     [rbx], ecx
    mov     [r12 + INVENTORY.cursor], eax
    jmp     .changed

    ; armor cell, either button: only the matching piece goes in; the cursor and the cell swap
.armor_rule:
    cmp     byte [r12 + CURSOR_COUNT], 0
    je      .a_take
    movzx   ecx, byte [r12 + INVENTORY.cursor]
    lea     rdx, [item_armor_slot]
    movzx   ecx, byte [rdx + rcx]
    lea     eax, [r13 - (SLOTREF_ARMOR - 1)] ; this cell's armor slot number, 1..4
    cmp     ecx, eax
    jne     .none                       ; wrong piece for this cell
    jmp     .swap
.a_take:
    cmp     byte [rbx + 1], 0
    je      .none
    jmp     .swap

    ; jewelry cell, either button: rings fit the two ring cells, the amulet its own; the cursor
    ; and the cell swap
.jewel_rule:
    cmp     byte [r12 + CURSOR_COUNT], 0
    je      .j_take
    movzx   ecx, byte [r12 + INVENTORY.cursor]
    lea     rdx, [item_gear]
    movzx   ecx, byte [rdx + rcx]
    mov     eax, GK_RING
    cmp     r13d, SLOTREF_JEWELRY + 2
    jne     .j_kind
    mov     eax, GK_AMULET
.j_kind:
    cmp     ecx, eax
    jne     .none                       ; wrong piece for this cell
    jmp     .swap
.j_take:
    cmp     byte [rbx + 1], 0
    je      .none
    jmp     .swap

    ; furnace output cell, either button: take-only, the whole stack
.output_rule:
    cmp     byte [rbx + 1], 0
    je      .none
    cmp     byte [r12 + CURSOR_COUNT], 0
    jne     .o_merge
    mov     eax, [rbx]
    mov     [r12 + INVENTORY.cursor], eax
    mov     dword [rbx], 0
    jmp     .changed
.o_merge:
    mov     eax, [rbx]
    mov     ecx, [r12 + INVENTORY.cursor]
    cmp     al, cl
    jne     .none
    test    eax, 0xFFFF0000
    jnz     .none
    test    ecx, 0xFFFF0000
    jnz     .none
    movzx   edx, al
    lea     rsi, [item_max_stack]
    movzx   edx, byte [rsi + rdx]
    movzx   esi, byte [r12 + CURSOR_COUNT]
    movzx   eax, byte [rbx + 1]
    add     esi, eax
    cmp     esi, edx
    ja      .none                       ; the cursor stack would overflow
    mov     [r12 + CURSOR_COUNT], sil
    mov     dword [rbx], 0
    jmp     .changed

    ; shift click: move the stack to the other side. add_cells wants rdi base, esi ncells,
    ; edx id, ecx count, r8d dmg
.shift:
    cmp     byte [rbx + 1], 0
    je      .none
    movzx   edx, byte [rbx]
    movzx   ecx, byte [rbx + 1]
    movzx   r8d, word [rbx + 2]
    mov     rdi, r12                    ; grid, armor and container cells -> inventory [0, 36)
    mov     esi, INV_SLOTS
    cmp     r13d, SLOTREF_GRID
    jae     .sh_go
    mov     rax, [inv_container]        ; an inventory slot with a container open
    test    rax, rax
    jz      .sh_nocont
    lea     rdi, [rax + CONTAINER.slots]
    mov     esi, 27
    cmp     byte [rax + CONTAINER.kind], CONT_FURNACE
    jne     .sh_go                      ; chest: any cell
    mov     esi, 1
    lea     r9, [item_smelt]
    cmp     byte [r9 + rdx], 0
    jne     .sh_go                      ; smeltable -> input cell
    lea     r9, [item_burn]
    cmp     word [r9 + rdx*2], 0
    je      .sh_hm                      ; neither: the plain hotbar <-> main move
    add     rdi, 4                      ; fuel -> fuel cell
    jmp     .sh_go
.sh_nocont:
    cmp     dword [craft_size], 2       ; only the survival inventory screen shows the armor and
    jne     .sh_hm                      ; jewelry cells: not the crafting table, not the creative palette
    cmp     dword [game_mode], MODE_SURVIVAL
    jne     .sh_hm
    lea     r9, [item_armor_slot]       ; armor goes to its free cell first
    movzx   eax, byte [r9 + rdx]
    test    eax, eax
    jz      .sh_jewel
    lea     r9, [r12 + INVENTORY.armor + rax*4 - 4]
    jmp     .sh_cell
.sh_jewel:                              ; a ring goes to the first free ring cell, an amulet to its own
    lea     r9, [item_gear]
    movzx   eax, byte [r9 + rdx]
    lea     r9, [r12 + INVENTORY.jewelry]
    cmp     eax, GK_RING
    jne     .sh_amulet
    cmp     byte [r9 + 1], 0
    je      .sh_cell
    add     r9, 4                       ; the second ring cell
    jmp     .sh_cell
.sh_amulet:
    cmp     eax, GK_AMULET
    jne     .sh_hm
    add     r9, 8                       ; the amulet cell
.sh_cell:
    cmp     byte [r9 + 1], 0
    jne     .sh_hm                      ; that cell is taken
    mov     eax, [rbx]
    mov     [r9], eax
    mov     dword [rbx], 0
    jmp     .changed
.sh_hm:
    lea     rdi, [r12 + HOTBAR_SLOTS*4] ; hotbar -> main [9, 36)
    mov     esi, INV_SLOTS - HOTBAR_SLOTS
    cmp     r13d, HOTBAR_SLOTS
    jb      .sh_go
    mov     rdi, r12                    ; main -> hotbar [0, 9)
    mov     esi, HOTBAR_SLOTS
.sh_go:
    call    add_cells
    movzx   ecx, byte [rbx + 1]
    cmp     eax, ecx
    je      .none                       ; nothing moved
    test    eax, eax
    jnz     .sh_left
    mov     dword [rbx], 0
    jmp     .changed
.sh_left:
    mov     [rbx + 1], al
    jmp     .changed

    ; craft result
.result:
    cmp     byte [r12 + RESULT_COUNT], 0
    je      .none
    test    r15d, r15d
    jnz     .res_shift
    cmp     byte [r12 + CURSOR_COUNT], 0
    jne     .res_cur
    mov     eax, [r12 + INVENTORY.result]
    mov     [r12 + INVENTORY.cursor], eax
    jmp     .crafted
.res_cur:
    mov     eax, [r12 + INVENTORY.result]
    mov     ecx, [r12 + INVENTORY.cursor]
    cmp     al, cl
    jne     .none
    test    ecx, 0xFFFF0000
    jnz     .none
    movzx   edx, al
    lea     rsi, [item_max_stack]
    movzx   edx, byte [rsi + rdx]
    movzx   esi, byte [r12 + CURSOR_COUNT]
    movzx   eax, byte [r12 + RESULT_COUNT]
    add     esi, eax
    cmp     esi, edx
    ja      .none
    mov     [r12 + CURSOR_COUNT], sil
    jmp     .crafted
.res_shift:
    xor     r14d, r14d                  ; crafted at least once
.rs_loop:
    cmp     byte [r12 + RESULT_COUNT], 0
    je      .rs_done
    movzx   edi, byte [r12 + INVENTORY.result]
    call    inv_room_for
    movzx   ecx, byte [r12 + RESULT_COUNT]
    cmp     eax, ecx
    jb      .rs_done
    mov     rdi, r12                    ; add_cells(inv, 36, result id, count, result dmg)
    mov     esi, INV_SLOTS
    movzx   edx, byte [r12 + INVENTORY.result]
    movzx   ecx, byte [r12 + RESULT_COUNT]
    movzx   r8d, word [r12 + INVENTORY.result + 2]
    call    add_cells
    call    craft_consume
    mov     r14d, 1
    jmp     .rs_loop
.rs_done:
    test    r14d, r14d
    jz      .none
    jmp     .pop
.crafted:
    call    craft_consume
.pop:
    mov     edi, SND_CRAFT
    movss   xmm0, [f_pop]
    call    audio_play
    mov     eax, 1
    jmp     .out
.changed:
    lea     eax, [r13 - SLOTREF_GRID]
    cmp     eax, 8
    ja      .one
    call    craft_update                ; a grid cell changed
.one:
    mov     eax, 1
    jmp     .out
.none:
    xor     eax, eax
.out:
    add     rsp, 8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret

; harvest_info(edi block, esi held) -> eax 1 if the drop is allowed,
; edx = tier of the held tool when it matches the block's tool kind, else 0
harvest_info:
    lea     rax, [block_tool]
    movzx   eax, byte [rax + rdi]
    lea     rcx, [item_tool]
    movzx   ecx, byte [rcx + rsi]
    xor     edx, edx
    xor     r8d, r8d
    test    eax, eax
    jz      .nomatch
    cmp     eax, ecx
    jne     .nomatch
    lea     rcx, [item_tier]
    movzx   edx, byte [rcx + rsi]
    mov     r8d, 1
.nomatch:
    lea     rcx, [block_harvest_level]
    movzx   ecx, byte [rcx + rdi]
    mov     eax, 1
    test    ecx, ecx
    jz      .ret                        ; can = level == 0 || (match && tier_level >= level)
    xor     eax, eax
    test    r8d, r8d
    jz      .ret
    lea     r9, [tier_level]
    cmp     [r9 + rdx], cl
    setae   al
.ret:
    ret

; item_break_time(edi block, esi held_id) -> xmm0 seconds (1e30 = unbreakable)
item_break_time:
    push    rbp
    mov     rbp, rsp
    mov     edi, edi
    mov     esi, esi
    lea     rax, [block_hardness]
    movss   xmm1, [rax + rdi*4]
    xorps   xmm2, xmm2
    comiss  xmm1, xmm2
    jb      .unbreakable
    call    harvest_info                ; keeps xmm1
    lea     rcx, [f_speed]
    movss   xmm0, [rcx + rdx*4]         ; speed
    movss   xmm2, [f_hand]
    test    eax, eax
    jnz     .calc
    movss   xmm2, [f_slow]
.calc:
    mulss   xmm1, xmm2
    divss   xmm1, xmm0
    movaps  xmm0, xmm1
    pop     rbp
    ret
.unbreakable:
    movss   xmm0, [f_inf]
    pop     rbp
    ret

; item_harvest_drop(edi block, esi held_id) -> eax item id dropped, 0 for none
item_harvest_drop:
    push    rbp
    mov     rbp, rsp
    mov     edi, edi
    mov     esi, esi
    call    harvest_info
    test    eax, eax
    jz      .ret
    lea     rcx, [block_drop]
    movzx   eax, byte [rcx + rdi]
.ret:
    pop     rbp
    ret

; item_attack_damage(edi id) -> eax damage (1 bare-handed)
item_attack_damage:
    mov     edi, edi
    mov     eax, 1
    test    edi, edi
    jz      .ret
    cmp     edi, NUM_ITEMS
    jae     .ret
    lea     rax, [item_attack]
    movzx   eax, byte [rax + rdi]
.ret:
    ret

; item_recipe_unlocked_special_arrow(edi item) -> eax 1 if the Archer path is ranked and level >= 5
item_recipe_unlocked_special_arrow:
    push    rbp
    mov     rbp, rsp
    push    rbx
    mov     ebx, edi
    call    rpg_level
    cmp     eax, 5
    jb      .no
    mov     edi, ARCH_ARCHER - 1
    call    rpg_rank
    test    eax, eax
    jz      .no
    mov     eax, 1
    jmp     .ret
.no:
    xor     eax, eax
.ret:
    pop     rbx
    pop     rbp
    ret

; item_recipe_unlocked_special_bullet(edi item) -> eax 1 if the Marksman path is ranked and level >= 5
item_recipe_unlocked_special_bullet:
    push    rbp
    mov     rbp, rsp
    push    rbx
    mov     ebx, edi
    call    rpg_level
    cmp     eax, 5
    jb      .no
    mov     edi, ARCH_MARKSMAN - 1
    call    rpg_rank
    test    eax, eax
    jz      .no
    mov     eax, 1
    jmp     .ret
.no:
    xor     eax, eax
.ret:
    pop     rbx
    pop     rbp
    ret

; item_recipe_unlocked(edi item) -> eax 1 (main-table recipes are always craftable)
item_recipe_unlocked:
    mov     eax, 1
    ret

; recipe_unlocked_for(rbx rec) -> eax 1 if the recipe is craftable under current RPG state
recipe_unlocked_for:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    push    r13
    push    r14
    mov     r13, rbx                    ; rec
    cmp     dword [game_mode], MODE_CREATIVE
    je      .yes                        ; creative unlocks every recipe
    call    rpg_level
    mov     r12d, eax                   ; current level
    lea     r14, [recipe_gates]
    mov     ecx, [recipe_gate_count]
.loop:
    test    ecx, ecx
    jz      .yes
    mov     rax, [r14]
    cmp     r13, rax
    jb      .next
    mov     rax, [r14 + 8]
    cmp     r13, rax
    jae     .next
    ; gated: check level
    movzx   edx, byte [r14 + 16]
    test    edx, edx
    jz      .arch
    cmp     r12d, edx
    jb      .no
.arch:
    movzx   edx, byte [r14 + 17]
    test    edx, edx
    jz      .yes
    mov     edi, edx
    dec     edi
    call    rpg_rank
    test    eax, eax
    jz      .no
    jmp     .yes
.next:
    add     r14, 24
    dec     ecx
    jmp     .loop
.yes:
    mov     eax, 1
    jmp     .ret
.no:
    xor     eax, eax
.ret:
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret
