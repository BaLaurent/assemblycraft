# Prepared spells: the Mage's bar slots (AssemblyCraft)

## Context
The runes replaced the Mage's four abilities, so its bar slots (Q/G/V/X, `frame_input.ability[]`) are empty. They now hold **prepared spells**, DnD style: a rune combination stored ahead of time, spent when cast.

## Rules
- **Per slot, not per archetype.** A bar slot that binds no ability holds a prepared spell; a slot that binds an ability keeps casting it. For a pure Mage that is every slot. The archetype is derived from rank spending and can flip, so it is not tested.
- **Prepare:** with runes held or armed, pressing the key of an **empty** slot stores the stack. Stored = the raw 16-bit rune stack `& rpg_runes()`. It costs no mana and fires nothing. If `spells_resolve` returns 0 for it, the slot stays empty and the dry-fire click plays. The armed set is cleared either way.
- **Fire:** the key of a **full** slot casts it, even with runes stacked. The stored mask is re-resolved against the current `rpg_runes()` at cast time, so a plan never goes stale. Mana is paid at the cast (`combat_pay`: Blood Magic and creative as usual). A successful cast empties the slot.
- **Failed cast** (mana short, Phase with no room, Dash with no horizontal look, or a rune locked by a respec): dry-fire, the slot keeps its spell.
- **No discard** other than casting.
- **Direct cast** (stack + Cast key) is unchanged.
- **Save:** `RPGEXT.prepared` = 4 x u16 (`resw 4`), carved from `.pad2` (`resb 74` becomes `resb 66`) at +182; the 256-byte assert stays. Old saves have zeros there, so they load with empty slots; no version bump. `ext_reset` zeroes it.

## Code shape
- `rpg.asm`: `rpg_prepared(edi slot) -> eax mask` (0 = empty or bad slot), `rpg_prepare_set(edi slot, esi mask)`.
- `spells.asm`:
  - the core of `spells_cast` becomes `spells_cast_stack(edi stack, rsi eye, rdx dir) -> eax`; `spells_cast(eye, dir)` keeps its signature and calls it with `held | armed`;
  - new `spells_slot(edi slot, rsi eye, rdx dir)` is the single place that chooses between preparing and firing.
- `game.asm`: in the ability loop, a press of a slot that binds no ability calls `spells_slot` instead of `abilities_use`. The plane-view V exception stays. No new bindings.
- `hud.asm`: `hud_abilities` draws a full slot as up to four 8 px rune icons in a 2x2 grid in rune order, red when the mana for the stored spell is short. Empty slots look as today. While runes are stacked and a slot is empty, the preview line adds "(an empty slot key prepares it)".

## Tests (`test_spells_prepare`, each assertion with a negative control)
- preparing stores the stack, takes no mana, fires nothing;
- a full slot fires, pays once, empties;
- a failed cast keeps the slot;
- a stack that resolves to nothing is rejected;
- slots survive save -> load; an old save loads empty;
- a press of a slot that binds an ability still reaches `abilities_use` (live check).

## Out of scope
Discard gesture, preparation cost or mana cap, an arrangement screen, a prepared-spells gate by archetype.
