# Plane: craftable, third-person, multi-crew with unlimited Gatlings

## Context

AssemblyCraft (x86-64 NASM, `/run/media/octopusman/Games/Experiences/assemblycraft`, `src/*.asm`) gets an airplane: accelerate to take off, third-person piloting, up to 4 crew (1 pilot, 3 Gatling gunners with unlimited ammo), craftable from expensive components. Tree state at planning: HEAD `eef239d` (0.12.1), untracked `.asm-lsp.toml`, `.omp/`, `feature-requests.md` (leave them alone). Before starting: `git status` / `git log -3` (parallel agents may have moved HEAD). Plan delivers in 2 phases, each committed separately; `make` stays warning-free and `make test` green after every step. Facts below come from a read-only scout of the code (file:line are hints; re-read before editing).

## Fixed decisions

- New module `src/planes.asm` beside `src/boats.asm`; boats code is not modified except where a shared call site needs a sibling branch.
- Crew = other players in multiplayer only; solo = pilot alone. No fuel, bombs, seat switching, seaplane, NPC crew.
- Takeoff from any clear ground. Arcade flight. Soft landing OK; harsh landing or water = crash (plane destroyed, every occupant takes damage).
- 4 seats: 0 pilot, 1 left gunner, 2 right gunner, 3 tail gunner. First to board = pilot seat, then first free gunner seat.
- Gatling: ~10 shots/s, no ammo, no reload, cone-limited aim, mobs always, players only when `net_pvp`, never breaks blocks.
- View key: new rebindable binding "Vehicle view" default V, read only while seated; Ability 3 (V) read only when not seated. Pilot default third person, V = cockpit. Gunner default first person from turret, V = free third-person orbit (barrel follows reticle inside cone).
- Max planes `MAX_PLANES` = 4.

## Phase 0 — spec doc

1. Write `docs/superpowers/specs/2026-11-10-assemblycraft-plane-design.md` from this plan's Context, Fixed decisions, Flight model, Streaming and Multiplayer sections (verbatim facts, no new decisions) and commit it alone (`git add` that path only).

## Phase 1 — solo plane

### 1.0 Streaming measurement (do first; it fixes two constants)
Fly a placeholder body at 24 b/s over never-visited terrain using the skill `assemblycraft-gdb-live-driver` (teleport + freeze + dump), reading `world_column_ready` ahead of the heading each second. Record how many columns ahead are ready at the default `render_dist` 8. Set `PL_VMAX` (start 24.0 b/s) and `PL_LOOK_COLS` (start 4) from the result; if fewer than 3 columns are ready on average at 24 b/s, lower `PL_VMAX` until the lead is >= `PL_LOOK_COLS` - 1. Write the measured numbers into the spec's "As built" section.

### 1.1 Items and recipes
- Add 6 item ids after the current last item (`NUM_ITEMS` 231 in `common.inc`; ids 231..236, byte ids, 255 reserved): `PLANE_ENGINE`, `PLANE_WING`, `PLANE_FUSELAGE`, `PLANE_PROP`, `PLANE_TAIL`, `PLANE`; bump `NUM_ITEMS` to 237.
- Per item add one entry each in `item_names` (`itemdefs.asm` ~192), `item_icon` (~242), `item_max_stack` (~294): max stack 1 for `PLANE`, 16 for components. Icons: new 16x16 bitmaps+palettes in `texgen.asm` next to `icon_boat_bmp` (`BMP 225 ...`), new tile ids from the free range after `TILE_ICON_COMP` 362; reuse the BMP/palette macro pattern of the boat icon exactly.
- Recipes in `items.asm` (13-byte record: `w,h,result,count,9 cells`; pattern of the BOAT record ~line 134), all shaped 3x3 or smaller:
  - Engine: iron block centre, 4 iron ingots on the sides, gunpowder + coal top corners... (final grid chosen at implementation but MUST total the costs below).
  - Wing (count 1, need 2): 5 iron ingots + 4 wool.
  - Fuselage: 6 iron ingots + 3 glass.
  - Propeller: 3 iron ingots + 2 sticks.
  - Tail: 3 iron ingots + 3 wool + 1 stick.
  - Plane: engine + 2 wings + fuselage + propeller + tail in a 3x3 grid (6 distinct cells used).
  Total iron about 40 ingots. `recipebook.asm` picks recipes up automatically (cap 256 entries: verify the count stays below).
- Names (English like the rest of the item table): "Engine", "Wing", "Fuselage", "Propeller", "Tail", "Airplane".
- Test: extend the existing recipe selftest (find with `grep -n recipe src/test_*.asm`) with: crafting grid for each component yields the item, and plane grid yields `PLANE`.

### 1.2 Entity, physics (`src/planes.asm`)
- `PLANEENT` struct in `common.inc` beside `BOATENT`: `.body` (BODY, y = bottom, yaw = heading), `.pitch`, `.roll`, `.speed`, `.throttle`, `.used`, `.occ[4]` (peer slot + 1 per seat; 0 = free; local player = host slot semantics identical to `boat_rider`), `.vy`. `MAX_PLANES` 4 in `common.inc`.
- Entry points, same names/shape as boats: `planes_clear`, `planes_place(eye*, dir*)`, `planes_step(INPUT*, mouse_dx, mouse_dy)`, `planes_raycast`, `planes_board(idx)`, `planes_leave`, `planes_break`, `planes_save`, `planes_load`, `planes_shift`, `planes_render`. Globals `plane_riding` (index+1, 0 none), `plane_seat` (0..3).
- Flight constants (all `dd` in the file's constant block like boats): `PL_VMAX` 24.0 (from 1.0), `PL_TAKEOFF` 12.0, `PL_STALL` 9.0, `PL_ACC` 6.0 b/s^2, `PL_DRAG`, `PL_TURN_RATE` 60 deg/s, `PL_PITCH_MAX` +-35 deg, `PL_CEILING` 240.0, crash limits `PL_CRASH_VY` -9.0 b/s, `PL_CRASH_PITCH` -25 deg, `PL_CRASH_SPEED` 14.0.
- Ground: nose level, rolls with throttle, collision box 3.0 x 1.2 x 3.0 (own box; do not reuse the boat 1.2x0.5 box). Airborne when speed >= `PL_TAKEOFF` and pitch > 0 and mouse pitch up. Below `PL_STALL` airborne: lift 0, nose drops 40 deg/s, `vy -= 20 dt`. Lift otherwise cancels gravity proportionally to pitch.
- Landing: on ground contact compute vy, pitch, speed; any of them beyond the crash limits, or the cell under is water, calls `plane_crash` = remove entity, damage each occupant (`PL_CRASH_DMG` 12 HP via the existing player damage function used by fall damage: find it with `grep -n fall src/game.asm src/survival.asm`), explosion fx = none (keep simple), drops the 6 components? No: drops nothing.
- Collision uses `move_axis` per axis like `boats_step`; columns that are not ready are treated as AIR for the plane (override of the `shapes.asm` solid rule via a flag at the call site), loaded blocks collide normally.
- Streaming governor: each step sample `PL_LOOK_COLS` columns along the heading (`world_column_ready`); if any is not ready, `vmax_eff` falls by 4 b/s^2 toward `PL_STALL + 3.0` (never below); otherwise it recovers by 2 b/s^2 up to `PL_VMAX`. HUD hint string `"Terrain loading"` while reduced. If the column under the plane is not ready the plane freezes (as `boats_step` does at boats.asm:422).
- Pilotless planes (leave, disconnect, load): throttle 0, glide by the same rules, crash rules apply.
- Leave: sneak key (`INPUT.down`) only when grounded and `speed < 1.0`; else ignored. On leave the player is placed 0.6 above the plane like `boats_dismount`.
- Hook the plane into the same game.asm sites as the boat (re-read each before editing): right-click mount/place (~2141-2160: add a `PLANE` held-item branch with `planes_place` and `inv_consume_held`, plus mounting on `planes_raycast` hit), left-click break (~1870-1892), `sim_step` riding branch (~2565-2614: while `plane_riding`, replace `body_step` by `planes_step` and force sprint 0), non-ridden planes stepped host/offline (~2711-2715), `planes_clear` wherever `boats_clear` is called (game.asm:305, 390, 795, app.asm:570), `planes_load`/`planes_save` next to boats (game.asm:392, 437), `planes_shift` in `game_shift_origin` SHIFT_CALL list (~1000), dismount triggers next to `boats_dismount` (respawn game.asm:825, teleport 901, `sleep.asm:281`), `planes_render` after `boats_render` (render.asm:1291).
- Save: store in the free WORLDHDR bytes `.pad_a` (@606..944, 338 B): `PLANESAVE{x,y,z,yaw}` x 4 = 64 B at a new named field `.planes` plus `.plane_count`; update the layout asserts in `common.inc` (~1440-1445) and keep the magic `ACRAFT06` (the field was padding, old saves read count 0 which is valid). `planes_load` validates like `boats_load` (finite, |x|,|z| < 65536, y in 0..255).
- Rendering: `render_box` composition under `glTranslatef` + `glRotatef(-yaw,0,1,0)` + `glRotatef(pitch,1,0,0)` + `glRotatef(roll,0,0,1)` (only those GL calls exist; no new GL wrapper needed): fuselage box, 2 wing boxes, tail fin + stabiliser, propeller box spinning with throttle, using existing tiles (iron block tile, wool, glass), lit through `light_bind_at` / `meshable` like `boats_render`.

### 1.3 Third-person camera and V
- In `draw_frame` (`app.asm` ~1030-1044) when `plane_riding` and view mode is third person: build a scratch BODY copy of `player` placed behind the plane along -forward at distance 7.0, height +2.5, eye clamped by `raycast` (src/raycast.asm) so it never enters a solid block, with `y` adjusted so `y + f_eye` (1.62) equals the target; pass it to `render_world` instead of `&player`. Interaction raycasts and crosshair keep using the real eye (`player_eye`).
- While in third person skip `hand_render` (app.asm ~1086) and draw the pilot with the existing remote-avatar path (`peerrender.asm` `mob_parts_draw` with `folk_tables[FAC_VILLAGERS]`, extract the draw into a helper reused by `peers_render`) so the camera sees the pilot at the seat.
- New binding `BIND_VEHICLE_VIEW` in `common.inc` (~848-866, `NUM_BINDINGS` 18 -> 19), default key V in `settings.asm` defaults image (~12-17), `SETENT "key_vehicle_view"` row (~49-66), label in `options.asm` (`s_b_*` + `bind_labels`, ~72-86), edge in `input.asm` next to the ability edges (~415-419). Fix every loop count tied to the binding count (options.asm ~351, 398, 493; settings.asm ~93) and `test_settings.asm` expectations. Gate: `BIND_ABILITY3` edge ignored when `plane_riding != 0`, `BIND_VEHICLE_VIEW` edge ignored when not.
- Test: `test_planes_view`: with V pressed seated the view mode flips; on foot V fires Ability 3 and leaves the view mode unchanged.

### 1.4 Selftests (`src/test_planes.asm`, wired in `selftest.asm`: `extern`, `TEST`, `TESTNAME`, like `test_boats` in test_physics.asm:700)
Deterministic stepping of `planes_step` with synthetic INPUT: (a) full throttle on flat ground reaches `PL_TAKEOFF` after N steps and pitch-up leaves the ground; (b) below `PL_STALL` airborne the plane loses height; (c) landing at vy -2 survives, vy -12 crashes, landing on water crashes; (d) governor: with the column ahead marked not ready speed decays to >= `PL_STALL + 3` and never below; (e) save/load round trip equals; (f) `planes_load` rejects NaN and out-of-range; (g) recipes. Expected after phase 1: previous count (284) + new tests, 0 failed.

### 1.5 Phase 1 live check
Skill `assemblycraft-gdb-live-driver` in omabox: craft/give the plane via the debug menu (F12 x3), place on flat ground, take off, fly 60 s, land softly (survives), then dive into the ground (destroyed). Screenshot the third-person view and the V toggle. Commit phase 1.

## Phase 2 — crew in multiplayer

### 2.1 Seats and boarding
- Net messages (6 free ids: 18, 19, 36-39; if more than 6 are needed raise `NUM_MT` and the check at netsync.asm ~285): `MT_PLANE_PLACE`, `MT_PLANE_BOARD {slot, seat_req}`, `MT_PLANE_BOARD_OK {slot, seat, ok}`, `MT_PLANE_LEAVE`, `MT_PLANE_POSE`, `MT_PLANE_BREAK`. Senders `net_plane_*_out` and handlers `nw_on_plane_*` modelled one-to-one on `net_boat_*_out` / `nw_on_boat_*` (networld.asm ~2463-2830) and the handler table (netsync.asm ~223-284). Host assigns the seat (pilot first, then first free gunner); double board of one seat is rejected (model on `test_net_boat_double_mount`, test_networld.asm:1757).
- Pose: the pilot's machine steps the plane and sends `PLANE_POSE` every 3 steps (20 Hz) via `net_plane_tick` called beside `net_boat_tick` (netsync.asm ~1678); host skips stepping a plane with a pilot, validates like `boat_pose_apply`.
- Snapshots: `PLANEREC` (slot, occupants[4], NPOS, yaw, pitch, roll, speed) in SNAP_MISC after the boat records (netmobs.asm ~1473-1566, 1938 guest side); keep `nm_buf` (1104 B) / `NET_MSG_MAX` (1100) within limits (4 planes x ~36 B); guest copies extrapolate along heading using speed in `nm_guest_step`; `nm_shift` shifts them.
- `PSTATE`: use the spare `.pad` byte for the seat (netsync.asm ~1342 sanitiser: seat 0..3, only when `PSTATE.boat`-like plane index valid); gunners and pilot are drawn at their seat positions by `peers_render`.
- Peer leave/host close free the plane's occupancy (netsync.asm ~2269, 2481 sibling code). If the pilot leaves in flight, the host takes simulation of the now pilotless plane (glide).
- Host keeps columns loaded `MP_SIM_R + 2` around a plane's pilot (stream.asm host-radius code, `common.inc` ~1632) so gunner shots and mobs work.

### 2.2 Gatling
- Gunner seat input (in `sim_step`, `plane_seat >= 1`): the player stays seated, mouse aims within a cone of +-70 deg yaw / +-40 deg pitch around the seat's side vector (seat 1 = left, 2 = right, 3 = rear), clamped; the real eye is the seat's turret position. Held fire button spawns, every 6 steps (10 shots/s), `arrows_spawn(x,y,z, vx,vy,vz, OWNER_PLAYER, dmg, pickup=0, PROJ_BULLET, AF_ATTACK)` with muzzle `eye + dir*0.3`, speed 110 b/s, spread 1.5 deg, `dmg` = `PL_GATLING_DMG` 3, lifetime capped to 1.5 s (add a short lifetime for these bullets only via the existing flags/age field; find it in `arrows.asm` ~141-262) so 96 `MAX_ARROWS` slots are not exhausted; plays `SND_PISTOL` (gun audio has no loop; no new sound). Ghost twins for peers come automatically from `arrows_spawn` (arrows.asm ~176-183): no net message for firing. Mob damage uses existing `SRC_GUN` path; PvP only when `net_pvp` (existing path).
- Gunner views: first person from turret (camera = real eye) default; V toggles free third-person orbit camera around the plane (reuse 1.3 scratch-camera code, mouse still aims the barrel through the reticle ray, clamped to cone).
- HUD: crosshair as is; no ammo display for gunners.
- Tests (`test_planes.asm` / `test_networld.asm`): seat assignment order (pilot, 1, 2, 3, fifth boarder rejected), cone clamp of an out-of-cone aim, fire cadence = 1 bullet per 6 steps with unchanged inventory, `PLANEREC` encode/decode round trip, pose validation rejects NaN/teleport > 64 blocks.

### 2.3 Phase 2 live check
Skill `assemblycraft-multiplayer-omabox-verify`: host + guest in omabox, guest boards as gunner, host flies, guest fires at a zombie from the turret and kills it; a second guest takes seat 2; crash kills no one outside the plane; host disconnect/leave in flight glides. Commit phase 2.

## Critical files & anchors
- `src/boats.asm` (whole file): template for every `planes_*` function.
- `src/game.asm` ~1775, 1870, 2141, 2565, 2711, 305/390/437/795/1000: all vehicle hook sites.
- `src/networld.asm` ~2463-2830 + `src/netsync.asm` ~223-284, 1678 + `src/netmobs.asm` ~1473-1566: net sibling code.
- `src/app.asm` ~1030-1086 + `src/render.asm` ~1066-1291: camera and render.
- `src/common.inc` ~126, 214, 498, 848-866, 1381, 1387-1445, 1632, 1711: ids, structs, bindings, save layout, net ids.

## Verification
- `make` shows no warnings; `make test` ends `0 failed` with the new tests (run in repo root).
- Windows: `make windows` still builds (no new GL function is used) and the Wine selftest passes (see skill `assemblycraft-windows-build`).
- Live checks 1.5 and 2.3 as above; both must be observed (screenshots/log), not assumed.

## Assumptions & contingencies
- Assumption: ~40 iron ingots total is the "very expensive" cost; adjust only the recipe grids if the user wants another price.
- If the measurement in 1.0 shows fewer than 2 columns ready ahead even at 16 b/s, set `PL_VMAX` 16.0 and keep the governor.
- If more than 6 net messages are needed, raise `NUM_MT` rather than multiplexing.
- If `PSTATE` pad byte is not free (check size assert), add a byte and update the PSTATE size assert and sanitiser.
- If recipe count would exceed recipebook `MAX_ENTRIES` 256, raise it to 320.
