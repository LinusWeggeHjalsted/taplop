# taplop - TODO

File roles + the open-question → DESIGN → DONE lifecycle are in
AGENTS.md → Documentation. This file holds **active + near-term + deferred
tasks** and **open/undecided design questions** only. Settled design lives
in DESIGN.md; completed history lives in DONE.md.

## Goal

Finish the game. The core loop (hub → mission → level → return) runs
end-to-end natively and on web, and combat flow is working. The end goal is
the full game: level editor, replay viewer, all planned skills, full art,
full sound design, a web database for leaderboards and custom content, and
everything else that entails. A lot is still missing - but it's reachable.
Test by running `zig build run` and clicking through.

## NEXT UP (not ordered - pick what progresses)

- **No-op clicks still play the action sound (session reflection,
      accepted-for-now)** - the fired-actions sound choke point queues at
      the ACTION layer, but a consumption arm can no-op silently (the
      mid-level hub-click bug's remaining half: the click sound fired,
      nothing happened). Two-sided fix if it ever bites: either the
      no-op gates return before the sound, or sounds fire at the
      consumption layer for outcome-gated cases (the design note in
      types.zig's applyAction already names this class). Leaving it: the
      cases are rare + the fix touches the audio choke point.
- **Editor wheel regions silently consume no-op notches (session
      reflection, small UX paper cut)** - the level-tab strip and the
      palette-window wheel arms in the `handleAnytimeInput` scroll chain
      swallow the wheel even when their content does NOT overflow (no
      scroll possible, and no fallthrough to zoom either - a dead wheel
      over those strips; likely why the editor's horizontal scrolling
      went unnoticed: hovering the tab strip on a small mission eats
      notches). Fix shape: a region arm that cannot act should fall
      through to the next arm (zoom) instead of consuming - the chain's
      per-arm clamps make this a `if (can_scroll) act else fallthrough`
      tweak per arm.
- **Record-time legality trap: promote to release builds** - the trap
      (`recordEvent` runs `validatePlayerAction` on every recorded
      player action) is live in DEV builds only; the staged plan (DONE.md,
      "the record-time legality trap") is to promote after a
      false-positive-free dev stretch. If a dev session ever traps on a
      LEGAL flow, that's a validator gap to fix before promoting.
- **The tile-click confirm path records player_use_skill unvalidated
      (undo-mangle investigation residue, real but exonerated for the
      crash)**: `resolveSkillSlotAction` gates the slot click (bar +
      cooldown), but the tile-click confirm (`prepared_skill` + a
      highlighted tile) pushes `player_use_skill` with only a
      skill-definition lookup - a stale prepared skill could record a use
      replay would reject. The undo-mangle crash turned out to be the
      stranded `player_skip_move_to_skill` orchestrator instead (DONE.md,
      "handler-pushed orchestrator strands on the replay stack"); this
      gap is the same live/replay asymmetry class and wants the same
      `skillOnBarAndOffCooldown` helper wired in at the confirm site.
- **Mission-scan duplication (session-reflection rider, low priority)** -
      `listMissions` + `listOfficialMissions` (file_source.zig) are
      near-clones (the same mission.txt-parse-in-arena dance, different
      roots; each new metadata field grows both) and now each carries its
      own level-count derivation (the persistent folder scan vs the
      comptime embedded-map count). The campaign scans
      (`listCampaigns`/`listOfficialCampaigns`) joined the family with a
      deliberately ACCEPTED third copy (settled: the campaign probe is
      much simpler - one campaign.txt read, no counts - so forcing it
      through a mission-shaped helper would fit, not belong; revisit if a
      fourth scanner appears). A shared scan helper would freeze the rest.
      Not urgent - a line to keep it visible.
- **The embedded-dir file scan is hand-rolled in four places
      (punch-list session rider, same family as the mission-scan item
      above)** - PARTIALLY RESOLVED by the content-hash v2 session (DONE.md,
      "content hash v2"): the two FILE-walk sites (`copyDirFiles`,
      `rescanCampaignBackgroundStems`) now ride `FileSource.listDirFiles`
      (the two-tier union). The remaining two (`embeddedHubDirs`,
      `officialMissionDirPaths*`) are a DIFFERENT shape - file-anchored
      DIR scans (extract the dir containing `hub.txt`/`mission.txt`), not
      file listings; `embeddedMapKeys` is their shared seam, and forcing
      them through a file-listing helper would fit, not belong. Watch
      the comptime-materialization gotcha if they ever grow a shared
      helper (runtime slicing of the map keys is the reliable shape -
      AGENTS → Zig Gotchas).
- **Campaign editor remainder** - the editor + the in-game world map
  are BUILT (slices 1-5 + the 2c/2d world-map mirror + travel; the
  slice history in DONE.md; the design: DESIGN → Campaigns & the
  Campaign Editor). What remains: the in-game load DROP (the official
  campaign's validation replays now ship - one per mission), the
  new-game campaign picker + speedrun seed, and the campaign-editor UI
  file split - see Level
  Editor → campaign editor below.
- **Combat-log UI** - render ViewState.combat_log (top-bar coarse recent-icons
  view + full-screen detailed log). Projection is DONE (combat_log.zig); see
  "Combat Log" below.
- **World overlay stripe scopes batch-flush per tile (session reflection
  rider, unmeasured)** - each highlighted tile opens its own stripe scope
  (~2 batch flushes per tile; a 20-tile move range ≈ 40 flushes/frame).
  Almost certainly fine at this scale, but accepted-not-measured. If frame
  time ever shows it: restructure render()'s overlay loop into two passes
  (non-outline overlays, then ONE stripe scope for all outline draws).
- **Palette shortcut-number surfacing (polish)** - the editor 1-5
  tool/palette keybinds could show their shortcut numbers in the palette UI
  (fixed-tool labels "1 Select", group headers "Entities 3", or tooltips).
- **Replay viewer** - wire the .replay_viewer screen to STEP through a loaded
  log. The `--replay <path>` CLI flag (DONE - see DONE.md) loads a session
  log and reconstructs the session to its END state (resume mid-session);
  the in-game viewer is the stepping UI on top of the same machinery. See
  "Logging & Replay" below.
- **Input/camera leftovers** - tab-targeting (cycle highlighted tiles
  with Tab; reuse cursor resolution) + keyboard inspect binding (e.g.
  alt+Enter opens inspect on the tile-cursor entity; lands as a new
  `inspect_cursor` action - the applyAction arm + the AnytimeInput
  field + the consumption site are the whole wiring (the dispatch fires
  it automatically - DESIGN → Input → New keybind wiring sites) -
  consumed in `handleIdleInput` where the tile cursor is resolved;
  right-click is the only inspect path today). (Camera clamping + editor viewport framing
  DONE - DONE.md; design: DESIGN → Platform Seam → Camera clamping.)
- **Mouse-owns-the-frame arrow-drop (found during the rollover-input
  investigation, unmeasured)** - `resolveTileCursor` gives the mouse the
  WHOLE frame when `mouse_moved_this_tick` (any pointer position change,
  even 1 reference-pixel of jitter from a resting hand): an arrow edge on
  that frame is dropped, not deferred. Different signature from the
  rollover swallow (intermittent, either key - that one is DONE, see
  DONE.md "Arrow-key cursor rollover"); only worth touching if random
  eaten taps are ever observed with a hand resting on the mouse.
- **Cross-cutting polish** - 9-slice edge/center TILING (corners are
  aspect-true - DONE.md; `highlighted` edge outlines DONE), missing art
  (the `art_report.md` MISSING list - `scripts/art_report.sh` - is the
  self-updating shopping list), the color wheel's two REPEATED colors across gradients (artist to
  correct: `#c1cde8` - color_0 of both gradient 8 (330° spoke) and gradient 9
  (315°); `#d89656` - color_3 of both gradient 20 (150°) and gradient 21
  (135°); shipped as-sent until the corrected wheel arrives), and
  gear-tooltip comparison colors - full green/red placeholders, artist to
  pick softer shades (`ui.positive_color`/`ui.negative_color`, shared by
  tooltip comparisons, the inventory icon stat numbers, and combat
  damage/heal numbers), and scrollbar visuals - the fixed grays + plain
  solid-rect track/thumb are placeholder everywhere (the shared
  `scrollbar_*` constants in `element.zig` are the one retune site).
- **Larger systems (beyond MVP)** - NPC interaction/dialogue (see "NPC
  Interaction" below). Middle panels
  (inventory/gear/skills/inspect), options/settings/top bar, drag-drop, and
  the audio architecture are DONE (history in DONE.md); the full combat-log
  overlay is the Combat-log UI item above.
- **Online services** - web database for leaderboards + custom content
  hosting/sharing. Builds on the custom-mission VFS acquisition path; see
  "Content Loading / Custom Missions" + "Online Services" below.
KNOWN DEFERRED BUGS: (none currently.) When one appears, troubleshoot
via the session log (logging has landed).

## Playtest Feedback (friends' reports, post-GitHub-migration)

Six issues reported by friends playing the shipped builds. All six have
landed (DONE.md).

## Skill Logic

All 44 shipped skills done - the 25 original ports + the Tier A reworks
(crossbow / idol / spell, cantrips, enchantments; history in DONE.md). The
remaining designs (from the original Unity design doc) are triaged into
tiers; each new skill lands with AI priority + target selection + tests in
`src/skill_tests.zig`.

- **Playtest-dependent: swap/blink adjacent repositioning** - swap (and
  blink) can fire a pointless ADJACENT reposition; decide from playtest
  texture whether to gate (chebyshev > 1 on the chosen target) - adjacent
  swaps might be deliberate displacement. (Non-ending pool rating audit
  DONE - DONE.md.)
- [ ] **Tier B - small engine additions** (gap → the skills it unlocks):
  - effect-kind classification (enchantment vs curse) → cleanse,
        disenchant
  - momentum-gain transform hook (intercept-style) → mark of the snail,
        deacceleration, that which accelerates
  - movement hook (on_move in move_entity) → explosive stride. OPEN:
        voluntary moves only, or forced (knockback/retreat) too?
  - event context in on_* callbacks (defender / applied damage) → that
        which splinters, that which leeches
- [ ] **Tier C - design sessions before any code**:
  - per-instance effect data (caster reference, dynamic modifiers,
        cast-time snapshots; extends create_effect + the session-log
        schema) → mark of pain, glass form, mark of the wasp,
        weightlessness, temporal anchor
  - extra-turn mechanism (round builder consumes a counter) → time walk.
    OPEN: stacking; enemy-cast semantics.
- Wire weapon-type definitions (data) + the WeaponType enum (idol,
  crossbow - "wand" in the design doc was renamed staff) so the new
  weapons' skills are equippable/testable (separate from the code port).

## View Function Implementation

Phase 4 plumbing + tiles + entity base sprites DONE (history in DONE.md).
Reference notes that matter while working here (sprite/asset conventions):

- Entity + weapon assets share one 512×640 frame + pivot (0.5, 0.8)
  (normalized fraction; horizontal center, at the feet). Renderer aligns
  pivot → tile anchor; weapons register with no per-sprite offset. Source art
  is already at display resolution (512×640 single-pose, 256px/tile). Player
  bodies use weapons/<type>, enemies weapons/enemy_<type>; off-hand mirrored
  via flip_horizontal.
- Tiles: assets/world/tile.png (256×256; jagged edges overlap to outline the
  grid). Checkerboard tint per tile.
- Flag: static pole world/flag_pole.png (256×512 = 1×2, pivot 0.5/0.75) +
  animated banner world/flag.png overlaid (same frame/pivot). Same sprite
  for level-end and hub mission-start markers.
- Ground items: world/ground_items.png (256×256, centered pivot 0.5/0.5).

Open:

- Multi-frame one-shot anims: attack swings, death dissolves - same
  machinery as the landed one-shots (skill-icon pop, hit flash,
  damage/heal numbers - DONE.md; design: DESIGN → Animation), richer
  `AnimKind` per event. Per-sheet frame data (count, frame size) stays
  hardcoded per builder for now; per-sprite pixel dims live in
  `generated_sprite_metadata.zig` (DONE).

## UI Framework - Panel Builders

Layout infrastructure + buildBottomBar + buildMainMenu + buildTooltip +
buildSkillTooltip + 9-slice + bottom-bar tooltips DONE (history in DONE.md).
Open:

- buildTopBar: the combat-log summary (options + undo buttons DONE -
  DONE.md).
- buildSkillsPanel: sorting / grouping / search deferred (display slice +
  drag-to-bar DONE - DONE.md).
- buildFullCombatLog: scrollable detailed combat log (renders
  ViewState.combat_log; see Combat Log).
- **Settings screen** - settled design: DESIGN → UI Framework → Settings
  screen. Full-screen modal overlay (`isSurfaceOpen(.settings)`), reachable
  from the main-menu Settings button AND from a new "Settings" button in
  the options menu (level + hub; settings opens on top, Back returns to the
  options menu). Input bindings deferred. Slices 1-3 DONE (the overlay
  shell + options-menu wiring; the volume u32 0-100 migration,
  `settings_file_format_version` 2; toggles + choices + sliders with audio
  live-apply - history in DONE.md). Open:
  - **Settings numeric fields → text input:** wire freeform integer
        entry for `render_fps_cap` / `animation_fps` to the text-input
        widget (landed with the editor inspector - DESIGN → UI Framework →
        Text input widget); sliders currently cover them.
- Per-skill skill-tome icons: `skill_tome` items use one generic tome icon
  (item/skill/effect icons otherwise DERIVE from ids -
  `skillIconSpriteId` / `itemIconSpriteId` / `effectIconSpriteId` in
  emit.zig; no config field needed).
- Move UI sprite assets from Unity project - the remaining placeholder
  ids are the `art_report.md` MISSING list (`scripts/art_report.sh`).
- text_label hover bounds are a placeholder (boundsOf reports a font_size
  square, no measurement) - fine while no text label has a tooltip. Wire
  boundsOf for text_label to measureSpanWidth (the real font + FontMetrics
  have landed) if/when we want tooltips on text elements.
- Tooltip cross-axis clamp can still overlap the source in the degenerate
  case: `placeTooltip` (side-based, DONE - see DONE.md) picks the side with
  most clearance and aligns to the near corner, but on-screen clamping shifts
  the panel along the cross-axis; if the tooltip is larger than the available
  cross-axis space the clamp can pull it back over the source. Rare in
  practice (needs a tooltip taller/wider than the screen space on the cross
  axis); revisit if a large tooltip lands over its source.
- PLACEHOLDER ASSET: the original ui/panel.png was NOT a valid 9-slice source
  (a 176×176 rounded rect centered with a 104px transparent margin), so
  9-slicing collapsed it to thin lines. Regenerated procedurally as a proper
  edge-to-edge rounded panel. FLAGGED for the artist to produce a real 9-slice
  panel (border at the image edges, corner radius ≤ 128; a distinct opaque
  tooltip panel can be a separate sprite).

## Decoration Footprint

Settled + wired - see DESIGN → Decorations & Footprint (history in
DONE.md). Open:
- [ ] Editor custom-decoration acquisition (pick PNG → write to file source →
      resolve dims → `editor_add_decoration_type` event).
- Open wiring-time details (from AGENTS): overhang sort x; tall multi-y
  footprints if such art ships.

## Drag & Drop

Core lifecycle, click/drag disambiguation, inventory click intents,
multi-salvage - all DONE (DONE.md). Open:

- Cancel drag / snap item back when the pointer release is lost outside the
  game (focus loss, pointer leaves window) - currently a lost mouse-up leaves
  the drag latched to the cursor.

## NPC Interaction

- interact_with_npc: both consumers are WIRED (`gear_upgrader` → the
  gear-upgrading panel; `dream_guide` → the custom-missions middle
  panel, re-click closes - DESIGN → Custom Missions & Online Services
  → Browser); a future dialogue system would be its own consumer
  family.
- NPC dialogue system
- NPC types - SETTLED (see DESIGN → Campaigns & the Campaign Editor →
  File formats): `NpcType = { gear_upgrader, dream_guide }` - the whole
  cast for the foreseeable future; NPCs are `{ npc_type, position }`
  (NOT entities - the entity-ness is stale scaffolding, removed in
  campaign-editor slice 1), sprite derived from the type (the shipped
  assets/npcs/ files). `interact_with_npc` routes on the type; the
  upgrade vendor (see "Gear Upgrading" below) is its first real
  consumer, the dream guide is the dreams-browser entry.

## Gear Upgrading

Design SETTLED - see DESIGN → Gear Upgrading (the income model as the
audit's reference, the two anchors as tuning targets, the shared
doubling cost curve sliced per stat capacity - the "cheap first point"
slicing, c_1 = 2 + doubling, per-stat multipliers all 1000 pending
tuning, drops-as-pre-bought-rungs, the vendor panel + display
settles). The retired wealth-gap/frontier/α model was fully replaced
(DONE.md, "gear upgrading: the cost-curve rework"). Remaining:

- [ ] **The vendor panel shows no wallet readout** (surfaced by the
      material-number anims session): the upgrade view prices rungs
      (red when unaffordable) but the player's own material counts are
      only visible with the inventory panel ALSO open - shopping with just
      the vendor open means inferring the wallet from affordability. A
      wallet row (the `emitMaterialIcons` recipe, horizontal) in the
      upgrade view is the shape; lands as its own small slice.
- [ ] audit report script (the sound_report.sh pattern): demand curve per
      wallet vs W(m), per-stat-multiplier re-solve + emit, end-state
      residual - audits with zero boss drops today, re-audits when the
      drop table lands (UNBLOCKED; the script carries the income
      constants R = 27, b-line 3, campaign 66).
- [ ] tuning follow-ups: playtest the shipped curve (doubling, all
      multipliers 1) and adjust via the multipliers; re-measure R when
      enemy-gear richness or utility-skill density changes.

## Post-game Rewards & Cosmetics

Design SETTLED - see DESIGN → Post-game Rewards & Cosmetics (the
saturating overflow guard, central-hub decoration customization, weapon
skins incl. custom-mission-shipped art, the static tier pricing ladder).
LOW PRIORITY - the official campaign comes first; slices when it lands:

- [ ] skin registry + PlayerData unlock/selection fields + `weaponSprite`
      resolution + the default-sprite fallback + save round-trip.
- [ ] the item skin-id flag + pickup-unlock event + unique boss-weapon
      skins (official content) + the custom-mission flag path (art under
      `custom/<mission-dir>/<stem>`, resolvable from missions/ anytime).
- [ ] decoration placement overlay on PlayerData + the hub build mode
      (the editor's decoration planner reused, placement rules: never
      cover mission exits / NPC tiles / player start).
- [ ] the shops (decoration + skin, central hub) + the tier price
      ladder config.
- [ ] OPEN: build-mode entry - NPC flow vs button vs shop segue; decide
      at implementation.
- Note: the dreamguide NPC is WIRED as the custom-missions panel's
      entry (every hub authors one). The panel remainder is tracked
      above (Content Loading → dreams browser remainder).
- Note: the Gear Upgrading tail-price script stays blocked on the boss
      drop table; boss weapon skins ride the same content work.

## Level Editor

A custom-mission editor: mission + per-level tabs (quick swap to edit each
level) + a mission-shared palette of enemies / decorations / ground items.
Architecture is SETTLED - see DESIGN → Architecture → Level Editor for the
`Editor` type, the event family, the Option-2 framing + minimal exit guard,
the replay/cache story, AND the full UI layout + active-tool model +
`Selectable`-union selection model (tabs + viewport + bottom-bar palette +
left inspector; no dialogs; Test/Validate top-right; Upload deferred).
Most of it is implemented (DESIGN's Level Editor section has the
Implemented paragraph; the landed-slice history is in DONE.md). Remaining
work:

- **OPEN (playtest-watch) - a selection move that crosses a marker
      DELETES the crossing thing.** An entity/item/tile whose move target
      is the '!' / '=' cell plans empty and is removed by the move
      (documented, intended - DESIGN → Level Editor → the commit chain's
      per-entry re-planning). But dragging a large marquee selection ACROSS
      a marker silently eats its members - a UX trap. POSTURE SETTLED: when it bites, SURFACE the loss in the drag
      preview (a "will be deleted" cue - the view already draws the
      translated outlines) rather than vetoing the move - the
      warn-over-reject posture. The marker-on-marker case stays vetoed
      (planning.editorSelectionMoveVetoed); this is the non-marker
      members' case.
- **Campaign editor (hub editing inside) - BUILT through slice 5: the
  campaign view, hub editor drill-in, mission-editor hand-off, campaign
  save/export/import, and file-level validation (the slice history in
  DONE.md; the design - incl. the slice-2 identity model: uuids
  everywhere, scan loading, rename-in-place, the viewing model - in
  DESIGN → Campaigns & the Campaign Editor, esp. Content identity /
  Uuid→dir resolution / The editor save model / Campaign switching /
  Edge geometry / The map surface).** TWO editors, not three (see DESIGN → Campaigns & the
  Campaign Editor for the full model): the mission editor (built) + the
  campaign editor - the campaign view (background, freely-placed
  draggable hubs, rendered mission edges, dangling ends tolerated);
  click a hub → the hub editor drill-in (tile/decoration/spawn reuse,
  exit + NPC tools, no entity tooling, no player.txt, no playtest); click
  an edge → the mission editor hand-off. The in-game world map is the
  READ-side mirror of the same view (discovery + travel semantics
  settled in DESIGN). All previously-open questions are SETTLED: the
  Editor-state split, mint-on-fork, the campaign editor surface, the
  hub editor surface, and the mission editor's campaign context (see
  DESIGN → Campaigns & the Campaign Editor). (The hub-rename question
  DISSOLVED - rename is free under uuid references: see DESIGN →
  The editor save model.)
  Future surfaces riding this work: the pre-mission briefing overlay
  (leaderboards, clone info + medal - before ANY mission start, map
  edge / exit tile / re-run alike); fog-of-war hiding as a possible
  refinement of the dim-undiscovered mirror; the new-game campaign
  picker + speedrun seed (all-hubs-discovered start option,
  runtime-derived - see DESIGN → Campaign switching).
  Artist dependency: the official campaign's real world-map background -
  the campaign-in-progress currently ships NONE (no map.png in its
  dir); drop a real or placeholder PNG at the campaign dir's root (the
  ui/panel.png precedent; bare stem + any size, center-anchored).
  Slices (rough, re-cut at implementation):
  - [ ] 2. Runtime, the remainder (the identity model, viewing model,
        and the world-map mirror + travel landed - DONE.md, slices
        2a-2d): the new-game campaign picker + the speedrun seed
        (all-hubs-discovered start option, runtime-derived - see DESIGN
        → Campaign switching) - main-menu work, rides the same machinery.
  - future (post-slice-3 polish): multi-select + multi-reposition of
        hubs on the campaign map (single-select in v1); drag-the-tip
        re-angling of self-loop/dangling stubs (the inspector direction
        field is the v1 path).
  - [ ] The campaign load DROP (the official campaign's validation
        replays now SHIP - the Polpat swap carries one per mission - so
        the prerequisite is content-complete): any
        validation finding refuses the IN-GAME campaign load (the
        findings popup + stay on the current screen) - the same
        standard the Validate button certifies (DESIGN → The campaign
        editor surface → Validation); the editor's open keeps loading
        broken campaigns (it is the fixer).
  - **The campaign editor's UI files mirror the mission editor's
        structure** (session-reflection note): the two editors are
        parallel systems - keep the FILES parallel where sensible.
        src/campaign_editor/{handlers,io,load}.zig already mirror
        src/editor/{handlers,mission_io}.zig; the gap is the UI:
        src/ui/campaign_editor.zig carries the map view + BOTH pickers
        + the inspector + the metadata sidebar + the palette + ~950
        lines of tests (~1,950 total - the editor_inspector drift
        pattern; see the split note in Tech Debt). Split along the
        mission editor's seams: the tool palette → an editor_shell
        sibling, the inspector + metadata sidebar → an
        editor_inspector sibling, the centered pickers → an
        editor_pickers sibling (campaign_geometry stays shared with
        the world map - the one data-model-two-renderers file). Do it
        as its own session, not a rider on feature work.
- **Revalidate Mission follow-ups** (the button itself is DONE - DONE.md;
  design: DESIGN → Custom Missions & Online Services → Validation replay →
  Revalidate): consider promoting it from the options menu to the top bar
  next to Test/Validate; the success message currently rides the error
  popup - a real notification/toast surface would be the proper home.
- Editor autosave: nice-to-have, not need-to-have (explicit save for now).

- **Editor browser polish** (the browser itself - kind tabs + New
  button, two list tabs, scan-on-open, web zip import, main-menu entry
  - is DONE - DONE.md; design: DESIGN → Level
  Editor → The editor browser): columns (author / level count / timestamp
  formatting), keyboard navigation; rides the load-save browser's polish
  slice when the UI design settles.

## Logging & Replay

Session log read/write/reconstruct + combat-log projection DONE (see AGENTS
→ Logging & Replay; history in DONE.md). Remaining:

- **The reconstruction cache has a second call context (map-acting
      validation, session reflection)**: `readCampaignIdentity`
      (state.zig, the cross-campaign map-acting legality read) reads +
      caches at `current_event_index` itself, because validation runs
      BEFORE the event is seeded and `readReconstructionFile`'s contract
      (`current_event_index - 1`) assumes dispatch-time calls. It works
      (commented at the site) but is a silent-breakage seam: a future
      refactor of either context breaks replay consistency with no
      compile error - just a replay mismatch, the expensive-to-diagnose
      class. Cleaner shape: an explicit pre-seed variant of the read
      (e.g. `readReconstructionFileForValidation`) that owns the index
      convention, so the two contexts can't drift. Not urgent.

- **Session-log bundles do not capture custom-art DIMS reads** (found
      during campaign-editor slice 1c - the custom-asset path unify): the
      PNG-header read that resolves a `Decoration.pixel_dims` goes through
      `file_source.readFile`, not `readReconstructionFile`, so its bytes
      are not in the bundle's `content/`. No crash + no event-verification
      impact (dims only ride EDITOR events, which carry them in-band);
      the effect is state-fidelity drift on an art-less machine (dims fall
      back to 256x256) - invisible today (the replay viewer renders magenta
      at the fallback size, visually consistent), but it breaks the
      bundle's exact-reproduction promise the day a state-strict consumer
      lands (server validation is the obvious one). Fix when needed: route
      the dims read through `readReconstructionFile` so art bytes become
      reconstruction reads and bundles capture them automatically.

- Pre-release replay-compat policy: handler changes that push new child
  events (e.g. the `damage`-event split, effect pacing) break strict
  verification of OLD session logs / validation replays - re-record rather
  than migrate until release; afterwards file_format_version gates it.
- Replay-viewer screen: wire .replay_viewer to STEP through a loaded log via
  reconstructFromEventLog/restoreTo at successive targets. Steps = the
  combat-log filter (derived, not idle_points). Needs the projection (DONE) +
  replay-viewer UI.
- Exhaustive comptime round-trip test for the session-log writer/reader:
  inline-for over every Event category/variant, synthesize a payload (0 /
  false / first enum / "" / empty slice / null optional / recurse structs),
  write → parseConfigFile → loadEventLog → expectEqualDeep. Self-maintaining
  (new events covered automatically). Structural drift is already prevented
  by comptime + @compileError else-arms; this guards VALUE fidelity + the
  field-presence contract (writer emits every field; reader requires every
  non-optional field). CONCRETE CASE (the ui-surface session): "comptime-
  generic" has SEAMS you only discover by instantiating - optionals were
  handled at the struct-field layer (writeEventField/parseEventFieldValue)
  but NOT at the union-variant layer (appendEventScalar/parseScalarTokens),
  so the first event with an optional union-variant payload
  (`EditorPickerTarget.entity_layer: ?u32`) hit a compile error in generic
  code nobody thought they were touching; the representative-shapes test
  only covers what a human thought to add. The exhaustive variant walk
  catches the whole class for free.
- Combat reconstruction test: extend the runToIdle harness to enter
  a shipped mission's level (derived, never pinned) and script a few combat actions with ADAPTIVE
  targeting (read enemy position from live state), then serialize → load →
  reconstruct → expectEqualDeep. Self-referential (no golden values). Guards
  handler PURITY (state,event)→state, not AI determinism. NOTE: runToIdle
  clearing `waiting` becomes load-bearing here (enemy turns inject waits;
  replayTo clears waiting, so forward play must too, or the deep-equal
  spuriously fails).

## Combat Log (projection DONE; rendering TODO)

- Collapsed icon-based recent-history view in the top bar (coarse tier,
  last N) - buildTopBar. Maps ViewState.combat_log events to display strings
  with names from current_state.
- Expandable full-screen detailed combat log (buildFullCombatLog overlay;
  coarse + fine interleaved chronologically). Same projection drives it.

## Platform Layer (raylib)

Native + web builds DONE (history in DONE.md; seam in DESIGN → Platform Seam).
Open:

- **Render-resolution live swap - runtime confirmation open** (browser +
  native; the platform-seam compiles-≠-runs rule). The setting itself is
  DONE (DONE.md; design: DESIGN → Platform Seam → Render target
  resolution).
- **Web audio: the AudioWorklet structural fix - DEFERRED to the web
  hosting milestone.** The ScriptProcessorNode queue banking (the web
  audio onset-delay diagnosis) is capped by the landed watchdog + the
  1024-frame period (see DESIGN → Platform Seam → Web audio onset
  latency; history in DONE.md). The structural fix - miniaudio's
  AudioWorklet path (mixing on the browser's audio thread, load blocks
  become silent underruns instead of banked queue) - lands as its own
  session WITH the hosting work: `MA_ENABLE_AUDIO_WORKLETS` via raylib's
  `-Dconfig`, `-sAUDIO_WORKLET=1 -sWASM_WORKERS=1 -sASYNCIFY` (whole-program
  instrumentation: bigger + slower wasm), and SharedArrayBuffer → COOP/COEP
  cross-origin-isolation headers required from every host that serves
  the game (emrun verified; itch/GitHub Pages `_headers`; the fallback when
  a host can't send them = today's ScriptProcessorNode + watchdog path).
- **The audio-lead watchdog drops its wrapper when miniaudio recreates
      the ScriptProcessorNode (found live, driving the visibility-pause
      fix)** - the boot-time wrap IS in place (flag observed true while
      the context was still autoplay-suspended), but after the first user
      gesture (the autoplay resume path) the flag is GONE: miniaudio
      appears to tear down + recreate the node on resume, discarding the
      wrapper + flag with the old one. That is the documented degradation
      class (DESIGN → Platform Seam → Web audio onset latency: "a raylib
      upgrade that reshapes the layout makes the watchdog find nothing
      and quietly no-op") happening without any raylib upgrade - possibly
      triggered by the emsdk HEAD re-download (the zig-pkg live
      dependency, fetched fresh this session). Consequence: after the
      first click the watchdog guards nothing until the next boot. Fix
      shape: re-run the install from a hook that follows the recreation
      (the same runtime-property-swap trick watching for a fresh node, or
      a cheap re-install on visibility-resume), verified against the
      onset probe (the original diagnosis instrumentation) before
      trusting it.
- **Web frame-time dips during rapid turn steps - MEASURE + optimize
  (perf polish).** Observed: release web dips below 60fps (~45) while
  holding space through turn steps (each auto-fired skip = a full turn
  drain + view rebuild + render in one frame). Not yet known: how much of
  the frame is drain vs `view()` vs render (a devtools Performance
  capture or the show_fps overlay while reproducing), and whether native
  release shows the same dips. The audio watchdog caps the damage this
  causes to sound; the dips themselves are a smoothness item.
- **macOS native port** - cross-build + persistent dir + .app bundle landed
  (history in DONE.md; persistent-dir design in DESIGN → File System & IO →
  Persistent path; build workflow in AGENTS → Build & Test). REMAINING:
  - [ ] **Runtime validation on real hardware** (friend's Apple Silicon
        machine; compile ≠ run, the web-build lesson). Checklist: app
        launches from Finder; main menu renders with readable SDF text (the
        outline shader on a core-profile GL context - mac tops out at
        deprecated OpenGL 4.1); retina/high-DPI window: letterbox + pointer
        mapping stay in sync (reference-space input math vs pixel
        framebuffer); audio device opens + sfx/music play; a save round-trip
        into `~/Library/Application Support/taplop/` (spaces in the path!);
        crash-dump write works; `--data-dir` flag + `$TAPLOP_DATA` override
        still work.
  - **CI candidate** - post-GitHub-migration, GitHub Actions macOS runners
        (free for public repos) give build + runtime validation without
        owning a Mac; web runtime probing in CI via node (the headless
        technique). Solves this checklist's cadence problem structurally.
  - [ ] **Window sizing / high-DPI on mac.** The diag shows window
        1920×1080 points with a 1920×1080 framebuffer - 1:1, i.e. raylib
        runs WITHOUT high-dpi (no retina upscaling - blurry on retina
        screens), and 1920×1080 points likely EXCEEDS the friend's laptop
        screen at default scaling. Follow-up: window opens sized to the
        monitor (raylib `getMonitorWidth`-bounded, not fixed half-reference),
        + consider FLAG_WINDOW_HIGHDPI (retina rendering; the letterbox /
        pointer math operates in reference points either way - verify
        GetRenderWidth vs GetScreenWidth through pollInput's transform).
  - [ ] App icon (needs art - an .icns can be generated from a square PNG;
        macOS shows the generic icon until then).
  - [ ] Deferred to the demo/distribution milestone: codesigning +
        notarization (needs an Apple Developer ID), universal binary
        (x86_64 + aarch64 via lipo), Homebrew/cask.
- **Windows port** - the cross-build + wine smoke are DONE (DONE.md,
  "windows port: the cross-build + the wine smoke"); supported floor
  Windows 10+, 64-bit (7 SP1 likely-runs but unstated). REMAINING:
  - [ ] **Runtime validation on real hardware** (the friend's Win10
        machine; compile ≠ run, the mac lesson). Checklist: exe launches
        from Explorer (a console window opens alongside - console
        subsystem, expected); main menu renders with readable SDF text
        (the outline shader on the Windows GL driver); window resize:
        letterbox + pointer mapping stay in sync; audio device opens +
        sfx/music play; a save round-trip into `%LOCALAPPDATA%\taplop`
        (plain Explorer-visible path); crash-dump write works;
        `--data-dir` flag + `$TAPLOP_DATA` override still work; the
        console channel piped (`taplop.exe < cmds.txt` - commands work,
        prompts silent) and via a real console (interactive).
  - **Distribution-time decisions (deferred to the demo milestone):**
        the console-vs-GUI subsystem choice (console today - a terminal
        window opens on double-click; the GUI subsystem would need the
        console channel to AttachConsole on demand), an .exe icon, and a
        `release.sh` windows arm (builds after mac in the `all` order).
- 9-slice REFINEMENT: corners now render SQUARE 1:1 on any panel size
  (fixed - see DONE.md); remaining gap is edges + center STRETCHED, not
  tiled. Spec wants tiling - only matters once patterned panel art ships
  (current ui/panel.png is a flat fill).
- Bold/italic rendering - `drawTextLabel` ignores bold/italic (only the
  regular face is loaded); honoring TextLabel bold/italic + color needs
  separate faces. (TTF + metrics DONE - DONE.md.)
- Missing art: the `art_report.md` MISSING section (`scripts/art_report.sh`)
  is the live audit - a missing sprite draws magenta until real assets land;
  the redo-button icon_undo aliasing is a manual note inside the report.
- Web Phase 4: asset downscaling for web download budget (the Memory & Budget
  → Asset memory levers matter more for web than native); emrun polish.
  (The WebGL1/WebGL2 build option is DONE - the web build is WebGL2-only;
  see DESIGN → Platform Seam → WebGL 2.)
- **Web storage unverified edges** (ride the next browser pass): the
      hostile/garbage-zip abort (popup, nothing written) + a
      refresh-residue check (IndexedDB stays empty).
- **Load-save browser polish** (the browser itself is DONE - DONE.md;
  design: DESIGN → File System & IO → Load-save browser): columns (player
  name / hub / timestamp formatting), richer row visuals, keyboard
  navigation - lands when the UI design settles.

## Audio

Architecture DONE - see DESIGN → Audio (layered cues + layered music + the
file-formats bullet). The engine side is FULLY WIRED for the layered sound
design - every family follows the `_base` / `_layer` naming (the roles are
deliberately neutral: which half is percussive vs ambient is a per-file
authoring choice): skill cues (type base + `sfx/skills/<skill_id>_layer`),
button cues (base pair + `sfx/buttons/<action>_layer`, effect-site queued),
item-action cues (`item_base` + `sfx/items/<stem>_layer` for
equip/salvage/learn), the music intensity stack (`ambient_layer_1..N`, one
per active enemy, probed generically), and all missing one-shots (heal, stun,
knockback, retreat, death, collision, level_complete, aggro). **Everything
missing is a pure ASSET DROP** - the sound designer prioritizes on his own;
`.wav` or `.ogg`, persistent-dir shadowing works mid-session for layers
(miss-not-cached). **NO FALLBACKS: a missing sound is silence**, so the
status is always honest - `scripts/sound_report.sh` regenerates
`sound_report.md` (plus `sound_report.json`, a machine-readable mirror of
the same walk for the sound designer's Max/MSP tooling), the complete per-path inventory with statuses (shipped /
shadowed / MISSING) resolved against both the assets tree and the
persistent dir. That report IS the shopping list - don't hand-maintain a
second one here.

Open:

- **Assets themselves** - the summary (see the report for exact paths):
  6 bases (`weapon_base`, `spell_base` exist as reworked pre-layering
  placeholders; `cantrip_base`/`enchantment_base`/`curse_base`/`item_base`
  missing), the button base pair (`button_base_down`/`button_base_up` -
  renamed from the click placeholders), 44 skill layers
  (`sfx/skills/<id>_layer`), button layers (`sfx/buttons/<action>_layer` -
  optional per action), 4 item layers (`sfx/items/equip_layer`,
  `salvage_layer`, `learn_skill_layer`, `upgrade_layer`), the music stem set (re-export
  `ambient` as the base of a sample-aligned stem set + as many
  `ambient_layer_N` as he writes), and the new one-shots (heal/stun/
  knockback/retreat/death/collision/level_complete/aggro). Current files are
  placeholders to re-author.
- **Music authoring constraint** - identical-length, sample-aligned loop
  stems (one DAW session); a mismatch is dev-diag-warned at load.
- Deliberately unwired (feedback-noise class - a layer file for these
  won't play until a site is added, by design; they do NOT appear in the
  report, which prints the same note): zoom + cursor keys (the wheel/mouse
  paths carry no sound; keys shouldn't be noisier), error-scroll ticks,
  `dump_event_log` + `skip_level` (dev tools), `confirm` (the simulated
  tile click plays the move/skill sounds).
- Web autoplay policy: browsers may block audio until a user gesture. The
  stream no-ops until then by design; verify it resumes after the first click
  on the web build.
- **Cue-wiring test coverage** - the sound queue sites live in
  headless-testable handlers, but little asserts what lands on
  `pending_sounds` (the `.change_setting` double-play shipped for months
  because only ears could catch it - the fired-actions choke point fixed
  it + pinned it headless; see DONE.md, input dispatch convergence slice
  2). Remaining: extend the harness (`test_harness.zig`) to drive a
  trigger and assert the drained cues (skill cast = type base + skill
  layer; skip = action layer; equip/salvage/learn = item cues) - pins
  the base-at-the-seam / layer-at-the-effect-site ownership rules for
  the event-level cue sites too.
- Tune volumes / mix against real assets (layer volumes are placeholders).
- Per-sfx cooldown in `playSounds` if multi-hit overlap (N `attack` events
  in one frame → N damage sounds) sounds bad. Trigger sites stay clean; the
  throttle is backend-only.
- **Later extensions (settled direction, not scheduled):** per-screen base
  tracks (menu/hub/level ambience); per-enemy-TYPE music stems (the current
  stack is intensity-only); a medal-stinger layer per medal type
  (author/gold/silver/bronze) for the mission-complete medal row (the
  row itself landed - see DONE.md); player-vs-enemy sound variants (move/hit/death) if the
  designer wants them (trivial at the queue sites).

## Memory / Budget

Settled decisions + reasoning in DESIGN.md → Memory & Budget. Open work:

- Tune caps + wasm budget from real measurements: add peak-usage reporting
  via DebugAllocator (debug builds; release uses c_allocator), then set the
  true caps + safety ceiling from actual numbers instead of the current
  estimates (max_entities=256, max_tiles~10k, ceiling ~256-512 MB). Levels
  are drivable end-to-end now - this is unblocked, just unscheduled.
- Confirm whether source sprites are animation sheets before downscaling
  (affects how far we can shrink - see DESIGN → Memory & Budget → Asset
  memory, lever 1).

## Content Loading / Custom Missions

DESIGN SETTLED - see DESIGN → Custom Missions & Online Services (dreams,
browser, content identity/hash, balance bounds, auth/server). This section
kept for active task pointers; prose moved to AGENTS.

File layer DONE (embedded map + persistent dir + FileSource; see DESIGN →
File System & IO). The VFS layer (layer 1 of the read order) is the only
piece still outstanding - it lands with custom-mission support. Forward-
looking:

- Core principle: SEPARATE acquiring a mission from reading it. Acquisition
  (upload dialog / directory scan / online fetch) is one-time, possibly
  interactive or async. Reading mission files during gameplay AND replay
  must be synchronous, silent, repeatable.
- Acquisition impls (into the VFS layer of FileSource):
  - zip upload (browser dialog): extract to in-memory VFS (path→bytes)
  - custom directory: Dir-backed at a chosen path
  - online database: fetch by immutable id/url → cache into in-memory VFS
    (see Online Services)
- Replay-safety falls out for free: dialog/fetch happens in an acquisition
  step (idle input), never in an event handler. The recorded event is
  start_mission referencing an already-resident source, so replay re-reads
  silently and never re-fires the dialog (same pattern as load_save's picker).
- Caching: acquire once, cache raw bytes; future reads (replay re-loads,
  retry, renderer asset loads) hit the cache. Real win is avoiding expensive
  re-acquisition (network re-fetch / zip re-decompress), not re-parse. Cache
  is session-scoped - a fresh session re-acquires unless persisted.
- Async wrinkle: online fetch / zip read is async on web. Acquisition must
  fully populate the source ("loading mission...") before emitting
  start_mission.

- **Dreams browser remainder (the middle panel + its start flow are
  BUILT - DESIGN → Custom Missions & Online Services → Browser):** the
  full-screen overlay surface (world-map entry at any time + the
  main-menu save-pick) and the online/import tabs (both surfaces
  together, synchronized).
- **Content hash v2 - artifact scope (design settled - DESIGN → Custom
  Missions & Online Services → Content identity):** slices 1 + 2 DONE
  (DONE.md, "content hash v2 - the artifact-scope extension"). Remaining:
  3. The mission version hash + campaign version hash land with the
     server seam (no local consumer yet - dead code until upload exists).

## Online Services

Web database for leaderboards + custom content hosting/sharing. Builds on
the custom-mission online-acquisition path (Content Loading above). Not yet
designed:

- Leaderboards: what's scored (mission completion time? score? both?),
  scoring source (event_history-derived vs server-validated), anti-cheat
  considerations (server-side replay validation ties into the advisory
  game_version / future content-hash work). The client-side player-action
  legality gate is DONE - `validatePlayerAction` (state.zig) rejects
  impossible moves / unequipped or on-cooldown skills / invalid targets at
  the replay-seam; see DESIGN → Determinism & Tiebreaking → Replay
  PLAYER-ACTION LEGALITY validation. Server-side validation reuses this.
  Settled (see DESIGN → Custom Missions & Online Services → Auth & the
  server seam): the server ALWAYS revalidates by replaying the submitted
  validation replay + deriving turns itself, and TAS is valid by design
  (turn-based → any legal log is human-possible).
  - **OPEN - game-version upload policy (decide at the server-seam
    session):** all-versions support (player-friendly; the author lean)
    vs. latest-only (force update). All-versions means retaining a
    revalidator build per game version - replays only verify against
    the EXACT logic that recorded them (verifyReplayMatch), so every
    balance change forks verification semantics; latest-only keeps the
    server to ONE build and comparable boards, and is near-free on web
    (update = page reload) but strands native installs + mid-run patch
    shipping. Adjacent decisions riding along: boards keyed by
    (mission_uuid, content_hash) so content edits re-key the board; and
    keep-and-stamp vs wipe existing entries on balance patches.
- Custom content hosting: upload/download of missions (+ replays?),
  content-addressing (hash) for reproducibility, moderation, metadata.
- Auth/identity model (if any).
- Server component: out of scope for the single-file exe - a separate
  backend. The game client only needs a thin HTTP fetch/submit seam.

## Tech Debt / Refactoring

Done items in DONE.md. Open:
- **`zig build emrun` auto-opens a 404** (found during the padded-outline
      web smoke): build.zig's emrunStep is handed
      `zig-out/taplop.html` but the emcc step installs the html at
      `zig-out/web/taplop.html` - the served page at emrun's opened URL
      is "File not found", and the working URL is manually
      `http://localhost:6931/web/taplop.html`. The fix is the path in
      the emrunStep call (point it at `web/taplop.html`); also note a
      leftover emrun.py from an earlier run holds the port (the next
      emrun dies on "Address already in use" - kill the old server
      first).
- **Release-web is a verification blind spot (session reflection,
      found as the mint-collision bug)**: nothing in the pipeline ever
      exercises a ReleaseFast web build - tests are headless native,
      drives are Debug native/web - and the deployed Pages artifact was
      the only release-web binary in existence, silently carrying a
      deterministic save-corrupting bug (identical uuids minted inside
      one save; DONE.md, "the addressing split" slices' diagnosis). The
      fix wants to be a mechanism, not a habit: a post-build console
      smoke riding `scripts/pages.sh` (or a sibling script run before
      the deploy) - the save/reopen path is pre-GL, so even the
      headless `node zig-out/web/taplop.js` route (AGENTS -> Running
      the Game) could cover it cheaply.
- **A semantic click verb for the console channel (session
      reflection)**: drives address buttons by raw coordinates from
      `report ui`, and the native and web menu layouts differ by one
      button (web's Export Game shifts every y) - a carried-over
      coordinate misfires, and the one-command-per-frame read-ahead
      makes the failure confusing rather than loud (cost several
      debugging rounds this session; hit AGAIN in the material-number
      session - a carried native New Game coordinate silently missed on
      web, one wasted drive round - the motivation is now empirical
      twice). A `click_action <name>` (or reported-index) verb resolved
      against the interactive surfaces kills the class; the AGENTS rule
      ("fresh report, then click") is the manual half, this is the
      mechanism.
- **A `scripts/drive.sh` that rebuilds before driving (session
      reflection, the documented trap's second recorded instance)**: the
      AGENTS "rebuild before driving" warning is prose, and prose did
      not stop the material-number session from driving a STALE exe
      after test-only edits (the drive "verified" code the binary did
      not contain; one wasted debugging round on anims that "never
      queue"). The `test.sh` pattern applied to drives: a wrapper that
      runs `zig build` then pipes the script into the exe (with the
      scratch-dir + timeout rules baked in), making the habit
      structural. Bonus: it can assert the exe mtime is newer than the
      newest src change, catching the class outright.
- **A minimal-campaign fixture helper for campaign tests (session
      reflection)**: campaign-editor tests keep re-learning the same
      fixture shapes - seed the campaign at its CANONICAL dir name or
      the root tidy relocates the whole tree mid-test; hub fixtures
      need the proven-loadable `.!` layout or the hub loads NAMELESS
      (both cost a debugging round-trip this session; the shapes are
      recorded in the dir-tidy DONE entry). One
      test_harness.seedMinimalCampaignAt (bare name - not yet landed)
      (campaign.txt + one
      hub + one mission, the shapes the loaders accept) would make
      future campaign tests fixture-blind.
- **A hand-placed mirror has no visibility (low priority, session
      reflection)**: it silently overrides official content with zero
      feedback anywhere - no browser annotation, no diagnostics record.
      Consistent with "the mirror is a hand-made thing", but a player
      who installed one (or forgot they did) gets no signal; a
      campaign-browser note or a diagnostics line is the cheap version.
- **Custom sprite-id prefix vs plain content paths (deferred question,
      flagged in review of the world-map background fix).** The `custom/`
      segment is the id-space discriminator between the two resolution
      rules (shipped `assets/{id}.png` vs content-addressed
      `custom/<content-path>/<stem>`), while the FILE layout is already
      plain (`missions/`, `campaigns/` directly in the persistent dir -
      no `custom/` directory anywhere). Question worth a look someday:
      could ids just BE the content paths, resolution trying the content
      tiers before `assets/`? The marker exists because the texture
      cache keys ids globally with no context, so ids must be
      unambiguous; dropping it needs a collision story (a shipped
      `assets/missions/...` id would shadow custom content) + a
      migration for saved mission files that bake `custom/` stems
      (normalizedCustomStem + the editor save path are the rewrite
      machinery). Defer until the VFS / online-acquisition seam or the
      campaign editor save path is open anyway.
- **Generated ui.zig facade (the session-reflection catch).** The facade
      is a ~200-line HAND-maintained re-export list (grew ~7 more manual
      lines in the material-number + horizontal-scroll sessions, each a
      compile-then-facade round trip) duplicating every ui/
      file's pub surface - exactly the "hand-maintained duplicate of
      machine-derivable facts" AGENTS' own rule warns about. The compiler
      catches both drift directions loudly (missing re-export breaks the
      consumer; stale one breaks the facade), so it's self-checking, not
      dangerous - but generation (the generated_test_root.zig pattern: a
      build.zig step scanning src/ui/*.zig pub declarations and writing
      the facade) would make the lie structurally impossible. Decide the
      generation mechanism when touched next (comptime `usingnamespace`
      re-export vs build-time generated file - the latter matches the
      established pattern; usingnamespace is discouraged upstream).
- **handler_tests_editor call-shape boilerplate (polish).** The file is
  the tree's biggest (8.8k lines) and every test hand-writes the same
  `input_handlers.handleAnytimeInput(&history, .{ .options_action = X },
  payload, .{ .x = 0, .y = 0 }, &.{})` call - 181 of them (plus the same
  call shape's siblings in the other handler_tests files). A one-line
  harness helper (the `runToIdle`/`pushAndRunSub` pattern applied to the
  anytime-call shape - e.g. `pressEditorButton(&history, action, payload)`)
  collapses the boilerplate and makes the next signature change one-site
  instead of a ~200-site ripple (the ButtonPayload argument change swept
  five files). Fold into the next real touch of the editor tests rather
  than a standalone churn commit.
- **New-skill handler-level integration coverage is thin.** The Tier A
      skills are contract-tested at the pure-fn level (useSkill/aiOptions
      asserted directly) and the verbs have handler coverage, but only
      adrenaline_surge got real processEvent-drain tests. When a new
      skill's composition is novel (shockwave's attack+knockback fan,
      drain's lifesteal), one runToIdle test through the real handler is
      the model - adrenaline's are the template.
- **Frame-level player actions - keep the exception list closed.** Exactly
  one exists (the text-field keyboard resolution; see DESIGN → Architecture
  → "Frame-level player actions" for the contract it breaks + the
  obligations it carries). If a SECOND once-per-frame action ever lands,
  extract a shared push-and-record helper (push + drain +
  maybeRecordIdlePoint) so the idle-point step can't be forgotten - and
  treat any new frame-level action with suspicion: it must PROVE it can't
  run inside update().

- **`WorldOverlayDrawable` variant consistency.** `floating_icon` uses a
  named `FloatingIconDrawable` type; `floating_text` is an inline anonymous
  struct. Pure consistency nit - extract a `FloatingTextDrawable` named
  type if a second text-overlay consumer lands or if the union grows.

- **`RenderContext` backend-derived-value fields are ad hoc.** Two
  precedents now thread a backend-derived value into the pure/raylib-free
  `view()`: `font_metrics` (a value struct) and `sprite_bounds` (a
  frame-arena `StringHashMap`). Different shapes, both fine on their own.
  If a third backend-derived value lands, the `RenderContext` struct starts
  reading like a grab bag - consider a small "backend-provided context"
  sub-struct or a named bundle instead of another top-level field. No
  action now; flag for the next time one is added.
- Consistent slot-index bounds checking: utility-skill handlers guard
  slot_index < utility_skill_count, but equip_item/unequip_item/learn_skill/
  salvage_item index inventory.slots[...] directly (panic on out-of-range).
  Pick one convention (guard everywhere, or trust the source everywhere),
  keeping in mind events can also originate from save/replay data.
- **Handler test coverage - the "boring" primitives gap.** The four
  tiers are DONE (DONE.md; harness `src/test_harness.zig`; tiers in
  `src/handler_tests_gear/_combat/_ai/_turnflow.zig`). Most of the named
  primitives have since gained drain tests (`swap_positions`, `retreat`,
  `swap_hands`, the combat verbs), but sibling-drift bugs live where
  coverage lags (see DESIGN → Architecture → "Prefer
  composing"; `swap_positions` had no test when it was rewritten to compose
  `move_entity`). `pushAndRunSub` makes adding them cheap; the per-variant
  convention (every new event variant lands with ≥1 drain test - DESIGN →
  Testing → Tiers) applies going forward, and the coverage-matrix idea is
  REJECTED (DESIGN → Testing → Rejected).
- **Optional: split `editor_inspector`'s field emitters** into
  `editor_inspector_fields.zig` (4,649 lines, ~1,700 of them tests).
- **Duplicated rendering recipes in `buildEntityInspectPanel`.** The skill-
  button visual (frame + icon + cooldown overlay + empty-diamond marker)
  and the gear-slot visual (slot frame + item icon + tooltip) are inlined
  in the inspect panel instead of reusing `emitSkillButton` /
  `buildGearPanel`'s `emitGearSlot`, because those are hardcoded to the
  player entity + carry `Action`/`SlotRef` (interactive). The inspect panel
  is read-only. If the skill-button or gear-slot visuals change, both sites
  need updating. Refactor to a shared core taking an entity + a read-only
  flag - deferred (a deliberate cleanup slice, not urgent).
- Snapshot/checkpoint ring buffers are a clean FIFO (slot = ring_index %
  size = oldest), but discardFutureTimeline nulls ahead-of-branch slots,
  leaving holes the marching ring_index won't preferentially reuse - so
  after an undo-branch we may briefly hold fewer live snapshots than
  capacity (occasional extra replay on a far undo). Harmless, never wrong.
  Deliberately left as-is: the quick "prefer a null slot" fix breaks the
  FIFO/oldest-eviction property; doing it properly means explicit victim
  selection (evict smallest event_index / a monotonic insertion counter,
  preferring nulls) in takeSnapshot + setCheckpoint. Revisit only if undo
  latency is felt once a real clock + big levels exist, and size the rings
  from real measurements then (see Memory / Budget).
- **UNDECIDED:** the ~26 `current.level.?` force-unwraps in level/sub-level
  handlers. Currently safe by invariant (those events only run in a level;
  event stack cleared on screen transition), so they act as fail-fast
  assertions. Leaving as-is for now; options if revisited: (A) keep, (B) one
  guard at dispatch that returns (risks hiding bugs), (C) a levelPtr() helper
  with a descriptive @panic. See DESIGN → Architecture note.
- **DONE.md's unbounded growth** - past ~17k lines and every session adds
  entries. Might want a divided history format someday (per-year or
  per-milestone files with a top-level index). Not urgent - revisit
  whenever the file's size starts hurting navigation.

- **writers.zig + session-log OOM paths (config-layer OOM convention
      remainder).** writers.zig propagates OOM harmlessly today
      (build-buffer-then-write, nothing partial hits disk);
      session_log/session_log_bundle OOM is caught by the best-effort
      dump paths. Both ride the same convention decision eventually
      (DESIGN → Error Handling → OOM never propagates as a config-layer
      error).
- **`view()` call-site ripple (options struct - the init half is DONE).**
  `GameStateHistory.init` took its options struct with the upgrade model
  (the 19 call sites converted; new history-resident config fields default
  in `InitOptions` from now on - see DONE.md, "gear upgrading slice 1").
  The remaining half: ~12 `view()` test callers hand-write the same
  boilerplate render context - an options struct so the default is `.{}`.
  The handler-tests call-shape item above is the same family for
  `handleAnytimeInput`.
- **`AnytimeInput.options_action` rename (meaning drift).** The umbrella
  field now carries every overlay-surface action (settings, tips, the
  editor picker clicks), not just the options menu - the name lags the
  design. Rename to `overlay_action`/`ui_action` in a session that has
  input.zig open anyway (wide but mechanical: the field, every routing
  arm, the handler reads).
- **`validateFileFormatVersion` exact-match discard noise.** The eight
  exact-format sites read `_ = try validateFileFormatVersion(..., v, v)`.
  A void wrapper (`validateExactFileFormatVersion`) would read as intent;
  revisit when a second ranged format lands or the file is open anyway.

- **`FileSource.init(io, undefined)`'s persistent-dir footgun
      (reflection punch list).** Several existing tests pass `undefined`
      as the persistent dir; it works until a test touches the persistent
      tier (listDirFiles, any persistent scan), then it's an opaque
      `BADF` syscall panic with no hint at the cause. Fix shape: an
      `embeddedOnly(io)` constructor (or an assert at the persistent-tier
      seams that the dir is real) + migrating the `undefined` call sites.
      Small; next session that touches file_source tests.
- **Should `dump` paths accept `.?` optional-unwrap notation
      (reflection question, low priority).** The dump walker already
      auto-unwraps optionals when steps remain (`history.current_state.hub`
      works with no `.?`), but the path CHARSET rejects `?` - a driver who
      tries the natural Zig spelling gets "dump path may contain only
      letters, digits..." with no hint that plain descent works. Either
      accept + ignore `.?` as a no-op step, or extend the console's
      `help` to say optionals auto-descend. Cosmetic; note it here so the
      next console-drive session doesn't rediscover it.

## Repo Hosting

- **Migrate to GitLab (author preference, undecided timing - "at some
      point"; until it happens the GitHub Pages deploy stays the live
      one).** What carries over untouched vs what needs a decision:
      - CARRIES OVER: the in-game repo link - `computeRepoUrl` in
        build.zig derives it from the `origin` remote at build time (SSH
        form normalized to https, `.git` stripped), so a retargeted
        origin follows with zero code edits (the sr.ht -> GitHub
        precedent). The web-build subpath is equivalent on gitlab.com
        (`https://<user>.gitlab.io/taplop/` - the relative-asset-refs
        safety already verified for the /taplop/ subpath carries over;
        re-check the URL shape for a self-hosted instance). The move
        itself is a push to the new remote, not a re-import - history
        carries.
      - THE OPEN QUESTION (playable web hosting): GitLab Pages does
        NOT serve a branch tip - it publishes via a CI job named
        `pages` that emits a `public/` artifact. The gh-pages
        orphan-branch + force-push model (`scripts/pages.sh`)
        therefore needs one of: (a) a minimal CI `pages` job that
        copies the branch's three files into `public/` (keeps the
        script + branch shape and the local-build model - no
        toolchain needed on the runner), or (b) the script uploading
        the artifact via GitLab's Pages deploy API instead of a
        branch (verify availability + shape on the target instance
        when it happens). Decide at migration time.
      - Same-pass doc sweep: README (play link, the GitHub Pages
        notes), AGENTS (the Pages deploy section).
