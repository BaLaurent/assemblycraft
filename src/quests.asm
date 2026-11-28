; quests.asm - the quest chain every leader hands out, the bounties that follow it, and the traders'
; offers. The chain position lives in rpg_state (quest, quest_state, quest_progress) and is saved with
; the character. Once the chain is done (quest = NUM_QUESTS) the leaders offer bounties forever: quest
; NUM_QUESTS stands for the bounty bounty_info holds, rolled from bounty_tab by the world seed and
; RPGSAVE.bounty_n (bounty_roll), so the host and the guests roll the same one. Rewards are XP and
; coins, sometimes an item; what does not fit in the inventory is dropped at the player's feet. Each
; faction's trader sells from its own table (trade_open picks it): its first rows to everyone it deals
; with, its last ones (the specialty) only to the people of the faction's own path and to its allies
; (trade_locked); a gear item an offer sells (jewelry, weapons, armour) is rolled when it is bought: a
; magic-or-better piece of the tier of the player's level. A leader also sells the legendary weapons and
; jewels for the relic shards that bounties, champions and the Fallen King pay (relic_buy).
; In multiplayer the chain is the world's, one for everybody: the host owns the position (QUEST_SYNC tells the guests), a guest
; asks for accepting, counting and handing in, and a hand-in rewards every connected player (QUEST_REWARD).
%include "common.inc"
default rel

global quests_current, quests_progress, quests_accept, quests_can_complete, quests_complete
global bounty_roll, bounty_info, bounty_tab
global quests_pay, quests_advance, quests_reward, quests_settle, quests_bump, quests_refund
global quests_on_kill, quests_on_dungeon_cleared, quests_on_boss_killed
global boss_challenge_cost, boss_challenge_can, boss_challenge
global trade_offer, trade_can, trade_execute, trade_open, trade_locked
global trade_cur, trade_count, trade_title, trade_special, trade_fac
global relic_tab, relic_buy

extern rpg_state, rpg_add_xp, rpg_give_item, rpg_add_shards, rpg_archetype, hash32
extern inv_count, inv_pay, inv_remove_one, inv_add_dmg, drops_spawn, player, audio_play, hud_banner
extern item_gear, gear_roll, gear_make, gear_tier_for_level, rng_next
extern faction_tier, path_faction
extern net_role, net_out, net_quest_sync_out, net_give_out, world_header

section .rodata.str progbits alloc noexec nowrite align=1

section .rodata
align 4
f_vol_full: dd 1.0
f_vol_coin: dd 0.7
f_vol_roar: dd 0.6
f_drop_y:   dd 0.5                     ; a piece that does not fit falls this far above the feet
s_done:     db "Quest complete!", 0
s_challenge: db "The King answers your challenge", 0
s_bounty_done: db "Bounty complete!", 0
drop_only:  db 4, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 ; runes no grimoire node teaches (rune order)
%define DROP_ONLY_N  11
%define BOUNTY_SALT  960                ; hash32 salt of the bounty rolls

%macro QUEST 10                         ; type, target, count, xp, coins, item, item_n, title, line1, line2
section .rodata.str
%%t: db %8, 0
%%a: db %9, 0
%%b: db %10, 0
section .rodata
    dd %1, %2, %3, %4, %5, %6, %7, 0
    dq %%t, %%a, %%b
%endmacro

align 8
quest_tab:
    QUEST Q_KILL,  MOB_ZOMBIE,   6,  40,  6, 0,             0, "Zombie Trouble",        "The dead walk at night.",         "Slay 6 zombies."
    QUEST Q_BRING, IRON_INGOT,   8,  50, 10, 0,             0, "Iron for the Smithy",   "Our smith needs iron.",           "Bring 8 iron ingots."
    QUEST Q_KILL,  MOB_SKELETON, 5,  60,  8, HEALTH_POTION, 1, "Rattling Bones",        "Archers of bone haunt us.",       "Destroy 5 skeletons."
    QUEST Q_KILL,  MOB_CREEPER,  3,  70, 10, 0,             0, "Silent Hissers",        "Something hisses nearby.",        "Kill 3 creepers."
    QUEST Q_CLEAR, 0,            1, 150, 20, HEALTH_POTION, 2, "Into the Depths",       "Dungeons lie below us.",          "Clear one of them."
    QUEST Q_BRING, DIAMOND,      3, 120, 25, 0,             0, "Shining Treasure",      "Diamonds buy us steel.",          "Bring 3 diamonds."
    QUEST Q_ELITE, 0,            5, 200, 30, 0,             0, "Champions of Darkness", "Elite fiends guard the deep.",    "Slay 5 elite monsters."
    QUEST Q_BOSS,  0,            1, 500, 60, 0,             0, "The Fallen King",       "A dead king stirs in his crypt.", "End his reign."

; the bounties after the chain (bounty_roll picks one; xp and coins follow the level, every fifth one
; also pays a rune)
bounty_tab:
    QUEST Q_KILL,  MOB_ZOMBIE,   10, 0, 0, 0, 0, "Thin the Dead",     "The dead gather again.",      "Slay 10 zombies."
    QUEST Q_KILL,  MOB_SKELETON,  8, 0, 0, 0, 0, "Bone Collectors",   "Archers haunt the roads.",    "Destroy 8 skeletons."
    QUEST Q_KILL,  MOB_SPIDER,    8, 0, 0, 0, 0, "Web Cutters",       "Spiders nest too close.",     "Kill 8 spiders."
    QUEST Q_KILL,  MOB_CREEPER,   5, 0, 0, 0, 0, "Quiet the Hissers", "Something hisses again.",     "Kill 5 creepers."
    QUEST Q_ELITE, 0,             4, 0, 0, 0, 0, "Champion Hunt",     "Elite fiends lead the packs.", "Slay 4 elite monsters."
    QUEST Q_CLEAR, 0,             1, 0, 0, 0, 0, "Purge the Depths",  "Another dungeon festers.",    "Clear a dungeon."
    QUEST Q_BRING, IRON_INGOT,   12, 0, 0, 0, 0, "Iron Levy",         "Our forges run cold.",        "Bring 12 iron ingots."
    QUEST Q_BRING, DIAMOND,       2, 0, 0, 0, 0, "Bright Stones",     "We trade in diamonds.",       "Bring 2 diamonds."
%define BOUNTY_ROWS 8
; one trade table per faction: give, give_n, get, get_n rows between the two labels; from the _special label on,
; the specialty rows that only the faction's own path and its allies may buy
trade_villagers:
    dd GOLD_COIN, 6, HEALTH_POTION, 1
    dd GOLD_COIN, 6, MANA_POTION, 1
    dd GOLD_COIN, 4, ARROW, 16
    dd GOLD_COIN, 8, IRON_INGOT, 4
    dd GOLD_COIN, 25, DIAMOND, 1
    dd GOLD_COIN, 12, STAFF, 1
    dd ROTTEN_FLESH, 10, GOLD_COIN, 1
    dd DIAMOND, 1, GOLD_COIN, 15
    dd GOLD_COIN, 30, RING, 1
    dd GOLD_COIN, 30, AMULET, 1
trade_villagers_special:
    dd GOLD_COIN, 18, IRON_SWORD, 1
    dd GOLD_COIN, 55, DIAMOND_SWORD, 1
    dd GOLD_COIN, 30, IRON_LEGGINGS, 1
trade_villagers_end:
trade_bandits:
    dd GOLD_COIN, 12, IRON_DAGGER, 1
    dd GOLD_COIN, 20, BOW, 1
    dd GOLD_COIN, 4, ARROW, 16
    dd GOLD_COIN, 6, FLINT_AND_STEEL, 1
    dd GOLD_INGOT, 3, GOLD_COIN, 12
    dd GOLD_COIN, 8, HEALTH_POTION, 1
    dd GOLD_COIN, 40, RING, 1
trade_bandits_special:
    dd GOLD_COIN, 55, DIAMOND_DAGGER, 1
    dd GOLD_COIN, 20, IRON_BOOTS, 1
    dd GOLD_COIN, 18, HEALTH_POTION, 3
trade_bandits_end:
trade_cult:
    dd GOLD_COIN, 15, STAFF, 1
    dd GOLD_COIN, 6, MANA_POTION, 1
    dd ROTTEN_FLESH, 16, GOLD_COIN, 3
    dd GOLD_COIN, 40, AMULET, 1
    dd GOLD_COIN, 10, TNT, 2
trade_cult_special:
    dd GOLD_COIN, 45, RUNE_FIRST + RUNE_FROST, 1
    dd GOLD_COIN, 45, RUNE_FIRST + RUNE_SHOCK, 1
    dd GOLD_COIN, 45, RUNE_FIRST + RUNE_POISON, 1
    dd GOLD_COIN, 45, RUNE_FIRST + RUNE_DASH, 1
    dd GOLD_COIN, 15, MANA_POTION, 3
trade_cult_end:
trade_beastfolk:
    dd GOLD_COIN, 3, COOKED_PORKCHOP, 4
    dd GOLD_COIN, 25, IRON_HAMMER, 1
    dd GOLD_COIN, 18, IRON_SPEAR, 1
    dd PORKCHOP, 6, GOLD_COIN, 2
    dd FEATHER, 8, ARROW, 8
    dd GOLD_COIN, 30, IRON_HELMET, 1
trade_beastfolk_special:
    dd GOLD_COIN, 18, BOW, 1
    dd GOLD_COIN, 6, ARROW, 32
    dd GOLD_COIN, 55, DIAMOND_SPEAR, 1
trade_beastfolk_end:
trade_stonekin:
    dd GOLD_COIN, 20, IRON_PICKAXE, 1
    dd DIAMOND, 1, GOLD_COIN, 18
    dd IRON_INGOT, 4, GOLD_COIN, 6
    dd GOLD_COIN, 35, IRON_CHESTPLATE, 1
    dd GOLD_COIN, 60, DIAMOND_PICKAXE, 1
    dd GOLD_COIN, 12, TORCH, 16
    dd GOLD_COIN, 25, DIAMOND, 1
trade_stonekin_special:
    dd GOLD_COIN, 6, PISTOL_ROUND, 16
    dd GOLD_COIN, 8, RIFLE_ROUND, 16
    dd GOLD_COIN, 6, SHOTGUN_SHELL, 8
    dd GOLD_COIN, 5, GUNPOWDER, 8
    dd GOLD_COIN, 30, SCOPE, 1
trade_stonekin_end:

%macro TRADEROW 2                       ; table label stem, trader title
section .rodata.str
%%t: db %2, 0
section .rodata
    dq trade_%1, (trade_%1_end - trade_%1) / TRADEOFFER_size, %%t, (trade_%1_special - trade_%1) / TRADEOFFER_size
%endmacro

align 8
trade_index:                            ; per FAC_*, 32 bytes each: table, row count, title, the first specialty row
    TRADEROW villagers, "Merchant"
    TRADEROW bandits, "Bandit Trader"
    TRADEROW cult, "Cult Trader"
    TRADEROW beastfolk, "Beastkin Trader"
    TRADEROW stonekin, "Stonekin Trader"

; the relics a leader sells for relic shards: the four legendary weapons for 12, the four legendary jewels for 8
relic_tab:
    dd ARCHMAGE_STAFF, 12
    dd SHADOW_FANG, 12
    dd KINGS_BLADE, 12
    dd CELESTIAL_BOW, 12
    dd PHOENIX_RING, 8
    dd STORM_BAND, 8
    dd EMBER_AMULET, 8
    dd VIPER_AMULET, 8
relic_tab_end:
%if (relic_tab_end - relic_tab) != NUM_RELICS * RELIC_size
%error "relic_tab has NUM_RELICS rows"
%endif

section .data
align 8
trade_cur:   dq trade_villagers         ; the TRADEOFFER table the trade screen is showing
trade_title: dq s_merchant              ; its title
trade_count: dd (trade_villagers_end - trade_villagers) / TRADEOFFER_size       ; its row count
trade_special: dd (trade_villagers_special - trade_villagers) / TRADEOFFER_size ; the first of its specialty rows
trade_fac:   dd FAC_VILLAGERS           ; whose table it is

section .rodata.str
s_merchant: db "Merchant", 0

section .bss
align 8
bounty_info: resb QUESTINFO_size        ; the bounty on offer once the chain is done (bounty_roll)

section .text

; ---- quests ------------------------------------------------------------------

; quest_info(edi quest) -> rax QUESTINFO* of quest number `quest`: the chain's table row, the bounty on
; offer for NUM_QUESTS and beyond. Leaf.
quest_info:
    lea     rax, [bounty_info]
    cmp     edi, NUM_QUESTS
    jae     .ret
    imul    eax, edi, QUESTINFO_size
    lea     rcx, [quest_tab]
    add     rax, rcx
.ret:
    ret

; quests_current() -> rax QUESTINFO* of the quest the leaders offer: the chain's, then a bounty
quests_current:
    movzx   edi, byte [rpg_state + RPGSAVE.quest]
    jmp     quest_info

; bounty_roll(): bounty_info becomes bounty number RPGSAVE.bounty_n of this world: the bounty_tab row
; h % 8, h = hash32(bounty_n, 0, BOUNTY_SALT) (the world seed is mixed in: the host and the guests
; roll the same), paying 60 + 12 x level XP and 12 + level coins; every fifth bounty (bounty_n % 5 =
; 4) also pays a rune no grimoire node teaches, drop_only[(h >> 8) % 11]
; ebx = h
bounty_roll:
    push    rbx
    movzx   edi, word [rpg_state + RPGSAVE.bounty_n]
    xor     esi, esi
    mov     edx, BOUNTY_SALT
    call    hash32
    mov     ebx, eax
    and     eax, BOUNTY_ROWS - 1
    imul    eax, eax, QUESTINFO_size
    lea     rsi, [bounty_tab]
    add     rsi, rax
    lea     rdi, [bounty_info]
    mov     ecx, QUESTINFO_size / 8
    rep     movsq
    movzx   eax, byte [rpg_state + RPGSAVE.level]
    imul    ecx, eax, 12
    add     ecx, 60
    mov     [bounty_info + QUESTINFO.xp], ecx
    add     eax, 12
    mov     [bounty_info + QUESTINFO.coins], eax
    movzx   eax, word [rpg_state + RPGSAVE.bounty_n]
    xor     edx, edx
    mov     ecx, 5
    div     ecx
    cmp     edx, 4
    jne     .ret
    mov     eax, ebx
    shr     eax, 8
    xor     edx, edx
    mov     ecx, DROP_ONLY_N
    div     ecx
    lea     rcx, [drop_only]
    movzx   eax, byte [rcx + rdx]
    add     eax, RUNE_FIRST
    mov     [bounty_info + QUESTINFO.item], eax
    mov     dword [bounty_info + QUESTINFO.item_count], 1
.ret:
    pop     rbx
    ret

; quests_progress() -> eax how far the current quest is: Q_BRING counts the items in the
; inventory (at most the quest's count), the others the saved counter
quests_progress:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    call    quests_current
    mov     rbx, rax
    xor     eax, eax
    test    rbx, rbx
    jz      .ret
    cmp     dword [rbx + QUESTINFO.type], Q_BRING
    je      .bring
    movzx   eax, word [rpg_state + RPGSAVE.quest_progress]
    jmp     .ret
.bring:
    mov     edi, [rbx + QUESTINFO.target]
    call    inv_count
    mov     ecx, [rbx + QUESTINFO.count]
    cmp     eax, ecx
    cmova   eax, ecx
.ret:
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

; quests_accept() -> eax 1 when the current quest was just accepted (counting starts from 0). On a guest the host is asked
; (QUEST_ACCEPT) and 1 means the request went out; the host's QUEST_SYNC brings the answer.
quests_accept:
    push    rbp
    mov     rbp, rsp
    call    quests_current
    test    rax, rax
    jz      .no
    cmp     byte [rpg_state + RPGSAVE.quest_state], 0
    jne     .no
    cmp     byte [net_role], NET_ROLE_GUEST
    je      .ask
    mov     byte [rpg_state + RPGSAVE.quest_state], 1
    mov     word [rpg_state + RPGSAVE.quest_progress], 0
    cmp     byte [net_role], NET_ROLE_HOST
    jne     .yes
    call    net_quest_sync_out
.yes:
    mov     eax, 1
    pop     rbp
    ret
.ask:
    movzx   edi, byte [rpg_state + RPGSAVE.quest]
    mov     esi, MT_QUEST_ACCEPT
    call    quest_send
    pop     rbp
    ret
.no:
    xor     eax, eax
    pop     rbp
    ret

; quests_can_complete() -> eax 1 when the quest is accepted and its goal is reached
quests_can_complete:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    call    quests_current
    mov     rbx, rax
    xor     eax, eax
    test    rbx, rbx
    jz      .ret
    cmp     byte [rpg_state + RPGSAVE.quest_state], 1
    jne     .ret
    call    quests_progress
    cmp     eax, [rbx + QUESTINFO.count]
    setae   al
    movzx   eax, al
.ret:
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

; quests_complete() -> eax 1 when the quest was handed in: Q_BRING takes its items (quests_pay), then the chain moves on and
; XP, coins and the item are paid, sound and banner (quests_settle). On a guest the host decides: the items are taken here,
; QUEST_COMPLETE goes out and the quest shows as handed in (quest_state 2) until the host's QUEST_SYNC answers; the reward,
; for every player this one included, and the new position come back from the host.
quests_complete:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    movzx   ebx, byte [rpg_state + RPGSAVE.quest] ; the quest being handed in
    call    quests_pay
    test    eax, eax
    jz      .ret
    cmp     byte [net_role], NET_ROLE_GUEST
    je      .guest
    mov     edi, ebx
    call    quests_settle
    mov     eax, 1
    jmp     .ret
.guest:
    mov     edi, ebx
    mov     esi, MT_QUEST_COMPLETE
    call    quest_send
    mov     byte [rpg_state + RPGSAVE.quest_state], 2 ; no second hand-in while the host has not answered
    mov     eax, 1
.ret:
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

; quests_pay() -> eax 1 when the quest on offer can be handed in (accepted, goal reached): a Q_BRING quest's items are taken
; from the inventory. 0, and nothing taken, otherwise.
quests_pay:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    call    quests_can_complete
    test    eax, eax
    jz      .ret
    call    quests_current
    mov     rbx, rax
    cmp     dword [rbx + QUESTINFO.type], Q_BRING
    jne     .paid
    mov     r12d, [rbx + QUESTINFO.count]
.take:
    mov     edi, [rbx + QUESTINFO.target]
    call    inv_remove_one
    dec     r12d
    jnz     .take
.paid:
    mov     eax, 1
.ret:
    pop     r12
    pop     rbx
    pop     rbp
    ret

; quests_advance() -> eax 1 when the chain moved on: the quest on offer was accepted; a chain quest
; gives way to the next (the last one to the bounties), a bounty counts as done (RPGSAVE.bounty_n + 1;
; quests_settle rolls the next). The next is not accepted yet and has no progress. 0 otherwise.
quests_advance:
    cmp     byte [rpg_state + RPGSAVE.quest_state], 1
    jne     .no
    cmp     byte [rpg_state + RPGSAVE.quest], NUM_QUESTS
    jae     .bounty
    inc     byte [rpg_state + RPGSAVE.quest]
    jmp     .moved
.bounty:
    SAT_INC_W [rpg_state + RPGSAVE.bounty_n]
.moved:
    mov     byte [rpg_state + RPGSAVE.quest_state], 0
    mov     word [rpg_state + RPGSAVE.quest_progress], 0
    mov     eax, 1
    ret
.no:
    xor     eax, eax
    ret

; quests_refund(edi slot, esi quest): the host did not take guest `slot`'s hand-in of quest number `quest` (a stale one: somebody
; else was first; or the quest was not accepted): a Q_BRING quest's items, which that guest took from his inventory before
; asking (quests_pay), go back to him (GIVE), so a second simultaneous hand-in loses nothing. A quest that takes no items, or
; a number beyond the bounties: nothing.
quests_refund:
    cmp     esi, NUM_QUESTS
    ja      .none
    push    rdi
    mov     edi, esi
    call    quest_info
    pop     rdi
    cmp     dword [rax + QUESTINFO.type], Q_BRING
    jne     .none
    mov     esi, [rax + QUESTINFO.target]
    mov     edx, [rax + QUESTINFO.count]
    xor     ecx, ecx
    jmp     net_give_out                ; (edi = the slot is in place)
.none:
    ret

; quests_reward(edi quest): the pay of quest number `quest`: XP, coins and the item reward (what does not fit drops at the
; feet), the quest sound and the "Quest complete!" banner; a bounty (NUM_QUESTS) also pays a shard and says "Bounty
; complete!". Nothing for a number beyond that.
quests_reward:
    cmp     edi, NUM_QUESTS
    jbe     .go
    ret
.go:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    mov     r12d, edi
    call    quest_info
    mov     rbx, rax
    mov     edi, [rbx + QUESTINFO.xp]
    call    rpg_add_xp
    mov     esi, [rbx + QUESTINFO.coins]
    test    esi, esi
    jz      .no_coins
    mov     edi, GOLD_COIN
    call    rpg_give_item
.no_coins:
    mov     edi, [rbx + QUESTINFO.item]
    test    edi, edi
    jz      .done
    mov     esi, [rbx + QUESTINFO.item_count]
    call    rpg_give_item
.done:
    mov     edi, SND_QUEST
    movss   xmm0, [f_vol_full]
    call    audio_play
    lea     rdi, [s_done]
    cmp     r12d, NUM_QUESTS
    jb      .banner
    mov     edi, 1                      ; a shard for a bounty
    call    rpg_add_shards
    lea     rdi, [s_bounty_done]
.banner:
    mov     esi, RGBA(255, 215, 60, 255)
    call    hud_banner
    pop     r12
    pop     rbx
    pop     rbp
    ret

; quests_settle(edi quest): the chain's quest number `quest` is done (the host or offline): the chain moves on; on the host
; the guests are rewarded (QUEST_REWARD), then this player is (quests_reward); a finished bounty is followed by the next
; (bounty_roll, after the rewards: they pay the one handed in); on the host the guests then learn the new position
; (QUEST_SYNC).
quests_settle:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     ebx, edi
    call    quests_advance
    cmp     byte [net_role], NET_ROLE_HOST
    jne     .reward
    mov     edi, ebx
    mov     esi, MT_QUEST_REWARD
    call    quest_send                  ; net_out: to every guest
.reward:
    mov     edi, ebx
    call    quests_reward
    cmp     ebx, NUM_QUESTS
    jb      .sync
    call    bounty_roll
.sync:
    cmp     byte [net_role], NET_ROLE_HOST
    jne     .ret
    call    net_quest_sync_out
.ret:
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

; ---- the King's rematch --------------------------------------------------------------------------

; boss_challenge_cost() -> eax the coins a leader asks to call the Fallen King back: 50 per tier. Leaf.
boss_challenge_cost:
    movzx   eax, byte [world_header + WORLDHDR.boss_tier]
    imul    eax, eax, 50
    ret

; boss_challenge_can() -> eax 1 when the tribute can be paid: the chain is done, the King has fallen at least
; once, his tribute is not paid yet, this is not a guest (the host's world decides) and the pack holds the coins
boss_challenge_can:
    sub     rsp, 8
    xor     eax, eax
    cmp     byte [rpg_state + RPGSAVE.quest], NUM_QUESTS
    jb      .ret
    cmp     byte [world_header + WORLDHDR.boss_tier], 1
    jb      .ret
    test    byte [world_header + WORLDHDR.world_flags], WF_BOSS_ARMED
    jnz     .ret
    cmp     byte [net_role], NET_ROLE_GUEST
    je      .ret
    mov     edi, GOLD_COIN
    call    inv_count
    mov     ecx, eax
    call    boss_challenge_cost
    cmp     ecx, eax
    setae   al
    movzx   eax, al
.ret:
    add     rsp, 8
    ret

; boss_challenge() -> eax 1 when the tribute was paid: the coins go (inv_pay), the crypts wake the King again
; (WF_BOSS_ARMED), a roar and a banner; a host tells the guests (QUEST_SYNC). 0, nothing changed, when it
; cannot be paid (boss_challenge_can).
boss_challenge:
    sub     rsp, 8
    call    boss_challenge_can
    test    eax, eax
    jz      .ret
    call    boss_challenge_cost
    mov     esi, eax
    mov     edi, GOLD_COIN
    call    inv_pay
    test    eax, eax
    jz      .ret
    or      byte [world_header + WORLDHDR.world_flags], WF_BOSS_ARMED
    mov     edi, SND_BOSS_ROAR
    movss   xmm0, [f_vol_roar]
    call    audio_play
    lea     rdi, [s_challenge]
    mov     esi, RGBA(255, 80, 60, 255)
    call    hud_banner
    call    net_quest_sync_out          ; (only the host sends)
    mov     eax, 1
.ret:
    add     rsp, 8
    ret

; quest_send(edi arg, esi type) -> eax 1 when queued: a one-byte reliable message (net_out: the host's go to every guest, a
; guest's to the host)
quest_send:
    sub     rsp, 24
    mov     [rsp], dil
    mov     edi, esi
    mov     rsi, rsp
    mov     edx, 1
    mov     ecx, 1
    call    net_out
    add     rsp, 24
    ret

; quests_bump(edi type): +1 progress when the quest on offer is accepted, of that type and not done yet. The host or offline
; counts it (the host tells the guests: QUEST_SYNC); a guest asks the host (QUEST_BUMP), who checks it all again.
quests_bump:
    cmp     byte [net_role], NET_ROLE_GUEST
    jne     .count
    mov     esi, MT_QUEST_BUMP
    jmp     quest_send
.count:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    mov     ebx, edi
    call    quests_current
    test    rax, rax
    jz      .ret
    cmp     byte [rpg_state + RPGSAVE.quest_state], 1
    jne     .ret
    cmp     [rax + QUESTINFO.type], ebx
    jne     .ret
    movzx   ecx, word [rpg_state + RPGSAVE.quest_progress]
    cmp     ecx, [rax + QUESTINFO.count]
    jae     .ret
    inc     word [rpg_state + RPGSAVE.quest_progress]
    cmp     byte [net_role], NET_ROLE_HOST
    jne     .ret
    call    net_quest_sync_out
.ret:
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

; quests_on_kill(edi type, esi elite): a mob died to the player. Counts for a Q_KILL quest
; whose target is that mob type and for a Q_ELITE quest when the mob was elite.
quests_on_kill:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    mov     ebx, edi
    mov     r12d, esi
    call    quests_current
    test    rax, rax
    jz      .ret
    mov     edi, [rax + QUESTINFO.type]        ; what bump has to match
    cmp     edi, Q_KILL
    je      .kill
    cmp     edi, Q_ELITE
    jne     .ret
    test    r12d, r12d
    jz      .ret                        ; not an elite
    jmp     .count
.kill:
    cmp     [rax + QUESTINFO.target], ebx
    jne     .ret                        ; another kind of mob
.count:
    call    quests_bump
.ret:
    pop     r12
    pop     rbx
    pop     rbp
    ret

; quests_on_dungeon_cleared(): counts for a Q_CLEAR quest
quests_on_dungeon_cleared:
    mov     edi, Q_CLEAR
    jmp     quests_bump

; quests_on_boss_killed(): counts for a Q_BOSS quest
quests_on_boss_killed:
    mov     edi, Q_BOSS
    jmp     quests_bump

; ---- trades ----------------------------------------------------------------------

; trade_open(edi faction): the trader of that faction is the one the trade screen shows from now
; on: sets trade_cur, trade_count, trade_title, trade_special and trade_fac
trade_open:
    mov     [trade_fac], edi
    lea     rcx, [trade_index]
    shl     edi, 5                      ; 32-byte records
    add     rcx, rdi
    mov     rax, [rcx]
    mov     [trade_cur], rax
    mov     rax, [rcx + 8]
    mov     [trade_count], eax
    mov     rax, [rcx + 16]
    mov     [trade_title], rax
    mov     rax, [rcx + 24]
    mov     [trade_special], eax
    ret

; trade_offer(edi i) -> rax TRADEOFFER* {give, give_n, get, get_n} of the open table, 0 for
; i >= trade_count
trade_offer:
    xor     eax, eax
    cmp     edi, [trade_count]
    jae     .ret
    mov     eax, edi
    shl     rax, 4                      ; TRADEOFFER_size
    add     rax, [trade_cur]
.ret:
    ret

; trade_locked(edi i) -> eax 1 when offer i is one of the open table's specialty rows (from trade_special on) and
; the player has not earned it: it sells to the people of the trader's own faction's path (rpg_archetype, with
; path_faction[archetype] = the trader's faction) and to its allies (faction_tier = TIER_ALLIED), to nobody else
; ebx = the answer
trade_locked:
    push    rbp
    mov     rbp, rsp
    push    rbx
    sub     rsp, 8
    xor     ebx, ebx
    cmp     edi, [trade_special]
    jb      .ret                        ; an ordinary row
    call    rpg_archetype
    test    eax, eax
    jz      .standing                   ; no path yet
    lea     rcx, [path_faction]
    movzx   eax, byte [rcx + rax]
    cmp     eax, [trade_fac]
    je      .ret                        ; this faction's own path
.standing:
    mov     edi, [trade_fac]
    call    faction_tier
    cmp     eax, TIER_ALLIED
    jae     .ret                        ; its allies
    mov     ebx, 1
.ret:
    mov     eax, ebx
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret

; trade_can(edi i) -> eax 1 when offer i is not locked (trade_locked) and the inventory holds its price
; ebx = the offer, r12d = i
trade_can:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    mov     r12d, edi
    call    trade_offer
    mov     rbx, rax
    xor     eax, eax
    test    rbx, rbx
    jz      .ret
    mov     edi, r12d
    call    trade_locked
    test    eax, eax
    jnz     .locked
    mov     edi, [rbx + TRADEOFFER.give]
    call    inv_count
    cmp     eax, [rbx + TRADEOFFER.give_n]
    setae   al
    movzx   eax, al
    jmp     .ret
.locked:
    xor     eax, eax
.ret:
    pop     r12
    pop     rbx
    pop     rbp
    ret

; give_gear(edi id, esi dmg): one gear piece with that roll goes into the pack; with no room it falls at the player's
; feet
; ebx = the item, r12d = its dmg word
give_gear:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    mov     ebx, edi
    mov     r12d, esi
    mov     edx, esi
    mov     esi, 1
    call    inv_add_dmg
    test    eax, eax
    jz      .ret
    mov     esi, eax                    ; no room: it falls at the player's feet
    mov     edi, ebx
    mov     edx, r12d
    movss   xmm0, [player + BODY.x]
    movss   xmm1, [player + BODY.y]
    addss   xmm1, [f_drop_y]
    movss   xmm2, [player + BODY.z]
    call    drops_spawn
.ret:
    pop     r12
    pop     rbx
    pop     rbp
    ret

; trade_execute(edi i) -> eax 1 when the trade was made: the price is taken (inv_pay), the goods are
; added (what does not fit is dropped at the player), coin sound. 0, nothing changed, when trade_can says no
; (a locked row, a price the pack does not hold). A gear item (item_gear != 0) is rolled piece by piece: its dmg
; word is gear_roll(item, gear_tier_for_level(level), LOOT_SHOP).
; ebx = the offer, r12d = i, then the pieces left to give
trade_execute:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    mov     r12d, edi
    call    trade_can
    test    eax, eax
    jz      .ret
    mov     edi, r12d
    call    trade_offer
    mov     rbx, rax
    mov     edi, [rbx + TRADEOFFER.give]
    mov     esi, [rbx + TRADEOFFER.give_n]
    call    inv_pay                     ; trade_can saw the price in the pack
    mov     edi, [rbx + TRADEOFFER.get]
    lea     rax, [item_gear]
    cmp     byte [rax + rdi], 0
    jne     .gear
    mov     esi, [rbx + TRADEOFFER.get_n]
    call    rpg_give_item
    jmp     .paid
.gear:
    mov     r12d, [rbx + TRADEOFFER.get_n]
.piece:
    movzx   edi, byte [rpg_state + RPGSAVE.level]
    call    gear_tier_for_level
    mov     edi, [rbx + TRADEOFFER.get]
    mov     esi, eax
    mov     edx, LOOT_SHOP
    call    gear_roll
    mov     edi, [rbx + TRADEOFFER.get]
    mov     esi, eax
    call    give_gear
    dec     r12d
    jnz     .piece
.paid:
    mov     edi, SND_COIN
    movss   xmm0, [f_vol_coin]
    call    audio_play
    mov     eax, 1
.ret:
    pop     r12
    pop     rbx
    pop     rbp
    ret

; relic_buy(edi id) -> eax 1 when the shards paid for that relic (relic_tab): the price comes off RPGSAVE.shards and a
; legendary of that kind is made as legendary_drop makes one (RAR_RARE bits, the tier of the player's level, a random
; seed) and goes into the pack (what does not fit falls at the player's feet), with the legendary sound. 0, nothing
; changed, for an item that is no relic or too few shards.
; ebx = the item, r12d = its price, then the tier
relic_buy:
    push    rbp
    mov     rbp, rsp
    push    rbx
    push    r12
    mov     ebx, edi
    lea     rcx, [relic_tab]
    xor     edx, edx
.find:
    cmp     [rcx + RELIC.id], ebx
    je      .found
    add     rcx, RELIC_size
    inc     edx
    cmp     edx, NUM_RELICS
    jb      .find
    jmp     .no
.found:
    mov     r12d, [rcx + RELIC.cost]
    movzx   eax, word [rpg_state + RPGSAVE.shards]
    cmp     eax, r12d
    jb      .no
    sub     eax, r12d
    mov     [rpg_state + RPGSAVE.shards], ax
    movzx   edi, byte [rpg_state + RPGSAVE.level]
    call    gear_tier_for_level
    mov     r12d, eax
    call    rng_next
    xor     edx, edx
    mov     ecx, 1023
    div     ecx
    lea     ecx, [rdx + 1]              ; the seed, 1..1023
    mov     edi, ebx
    mov     esi, r12d
    mov     edx, RAR_RARE
    call    gear_make
    mov     edi, ebx
    mov     esi, eax
    call    give_gear
    mov     edi, SND_LEGENDARY
    movss   xmm0, [f_vol_full]
    call    audio_play
    mov     eax, 1
    jmp     .ret
.no:
    xor     eax, eax
.ret:
    pop     r12
    pop     rbx
    pop     rbp
    ret
