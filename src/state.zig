//! Core game state + the undo/redo/replay timeline. `GameState` is the
//! live, undoable world (current screen, level/hub, entities, player data).
//! `GameStateHistory` wraps it with the append-only `event_history`, the
//! snapshot/checkpoint rings, the reconstruction cache, and `SessionState`
//! (transient view/input state off the undo timeline, plus the debounced
//! settings persistence - `PendingWrite`/`markSettingsDirty`). All undo/redo/
//! replay flows through `recordEvent`/`replayTo`/`restoreTo`/`reconstructFromEventLog`.
//! See DESIGN → Replay & Side Effects, Architecture (Allocator model), Input
//! (Debounced writes).

const std = @import("std");
const utility_skills = @import("utility_skills.zig");
const types = @import("types.zig");
const events = @import("events.zig");
const deep_copy = @import("deep_copy.zig");
const input = @import("input.zig");
const ui = @import("ui.zig");
const file_source_mod = @import("file_source.zig");
const writers = @import("writers.zig");
const loaders = @import("loaders.zig");
const parser = @import("parser.zig");
const upgrade = @import("upgrade.zig");
const build_info = @import("build_info");

const FileSource = file_source_mod.FileSource;

const deepCopy = deep_copy.deepCopy;
const deepEqual = deep_copy.deepEqual;
const firstDiffField = deep_copy.firstDiffField;

/// Stagger gap for number anims, session-relative microseconds: a
/// same-entity multi-hit in one drain (damage/heal - e.g. Bash's
/// attack+collision) or a same-kind multi-salvage (material numbers)
/// spaces its numbers this far apart so they don't overlap. 0.125s.
/// Read by `stampPendingAnims`. See DESIGN → Animation.
const number_stagger_gap_microseconds: u64 = 125_000;

/// Stagger gap for the item-icon pickup anims - double the numbers'
/// (playtest tuning: a multi-item pickup's icon stream reads rushed at
/// 0.125s). The single item queue spaces consecutive pickups this far
/// apart. Read by `stampPendingAnims`. See DESIGN → Animation.
const item_icon_stagger_gap_microseconds: u64 = 250_000;

/// The fan pattern for consecutive anims in a stagger queue: each rides
/// a distinct ray so a stream reads as separate lanes instead of one
/// column. The FIRST entry is 0 (the canonical direction - a lone anim
/// never bends), then the pattern cycles. Applied by `stampPendingAnims`
/// (the lane is the LIVE member count - see `stampAnimQueue`); the view
/// rotates the anim's travel unit vector by the stamped offset. See
/// DESIGN → Animation.
const anim_fan_pattern_degrees = [_]i32{ 0, 15, -15 };

/// Whether `member_kind` belongs to the same stagger queue as
/// `queue_kind`: damage/heal share ONE queue per entity (a mixed stream
/// on one entity staggers + fans together), material numbers queue per
/// kind, item icons all share the single inventory-button queue.
/// Non-staggered kinds queue nowhere.
fn sameAnimQueue(member_kind: types.AnimKind, queue_kind: types.AnimKind) bool {
    return switch (queue_kind) {
        // Damage + heal payload structs are distinct anonymous types,
        // so the member arms can't share one capture prong.
        .damage_number => |queue_info| switch (member_kind) {
            .damage_number => |member_info| member_info.entity_index == queue_info.entity_index,
            .heal_number => |member_info| member_info.entity_index == queue_info.entity_index,
            else => false,
        },
        .heal_number => |queue_info| switch (member_kind) {
            .damage_number => |member_info| member_info.entity_index == queue_info.entity_index,
            .heal_number => |member_info| member_info.entity_index == queue_info.entity_index,
            else => false,
        },
        .material_number => |queue_info| switch (member_kind) {
            .material_number => |member_info| member_info.kind_index == queue_info.kind_index,
            else => false,
        },
        .item_icon => member_kind == .item_icon,
        else => false,
    };
}

/// Stamp one stagger queue, DERIVED from the active list (the anims
/// themselves are the queue's source of truth - no rolling bookkeeping
/// to desync on undo, expiry, or the material purge): the new anim
/// spaces one gap past the latest LIVE same-queue member, and takes its
/// fan lane by the live member count. LIVE = would render now - the
/// triggering event in the projected history (`event_index <
/// current_event_index`: undone members release their slot) AND
/// `end_clock > animation_clock` (elapsed members release theirs;
/// not-yet-started staggered members still count - they are about to
/// show). See DESIGN → Animation.
fn stampAnimQueue(
    active_anims: []const types.ActiveAnim,
    queue_kind: types.AnimKind,
    animation_clock: u64,
    stagger_gap_microseconds: u64,
    current_event_index: u32,
) struct { start_clock: u64, fan_offset_degrees: i32 } {
    var last_start: u64 = 0;
    var live_count: u32 = 0;
    for (active_anims) |member| {
        if (!sameAnimQueue(member.kind, queue_kind)) continue;
        if (member.event_index >= current_event_index) continue;
        if (member.end_clock <= animation_clock) continue;
        last_start = @max(last_start, member.start_clock);
        live_count += 1;
    }
    const start_clock: u64 = if (last_start == 0)
        animation_clock
    else
        @max(animation_clock, last_start + stagger_gap_microseconds);
    const fan_offset_degrees: i32 =
        anim_fan_pattern_degrees[live_count % anim_fan_pattern_degrees.len];
    return .{ .start_clock = start_clock, .fan_offset_degrees = fan_offset_degrees };
}

// Validation of player-action legality during replay (see `validatePlayerAction`).
// `lookups` is pulled in lazily through the event_handlers → skills chain at
// call sites, but importing it here keeps the replay-seam dependency explicit.
const functions = @import("functions.zig");
const lookups = @import("generated_lookups.zig");

const Event = events.Event;
const UiState = ui.UiState;
const Settings = types.Settings;
const WeaponType = types.WeaponType;
const WeaponTypeDefinition = types.WeaponTypeDefinition;

const weapon_type_count = @typeInfo(WeaponType).@"enum".field_names.len;
const PlayerData = types.PlayerData;
const Camera = types.Camera;
const ColorThemeDefinitions = types.ColorThemeDefinitions;
const SalvageDefinitions = types.SalvageDefinitions;
const Editor = types.Editor;
const ReplayViewer = types.ReplayViewer;
const Campaign = types.Campaign;
const Mission = types.Mission;
const Level = types.Level;
const Hub = types.Hub;

pub const Screen = enum {
    main_menu,
    hub,
    level,
    editor,
    campaign_editor,
    hub_editor,
    replay_viewer,

    const Scope = struct {
        campaign: bool = false,
        mission: bool = false,
        level: bool = false,
        hub: bool = false,
        editor: bool = false,
        campaign_editor: bool = false,
        hub_editor: bool = false,
        replay_viewer: bool = false,
    };

    /// Which optional GameState fields are in scope for this screen.
    /// The campaign editor's scope is itself alone (no playtest - DESIGN
    /// → Campaigns & the Campaign Editor → The editor-state split); the
    /// MISSION editor's scope carries campaign_editor so the slice-5
    /// mission hand-off keeps the campaign graph alive across the
    /// screen transition.
    fn scope(self: Screen) Scope {
        return switch (self) {
            .main_menu => .{},
            .hub => .{ .campaign = true, .hub = true },
            // editor: playtest/validation runs (the only .level
            // transitions with an editor session live) return to the
            // editor with its payload intact. campaign_editor: the same
            // reasoning for runs launched from the campaign drill-in's
            // mission editor - the authored graph survives the run's
            // level screens, so the hand-off's save target + world-map
            // return work after the run. Every other route into .level
            // comes from screens whose scope already dropped the
            // campaign, so nothing leaks.
            .level => .{ .campaign = true, .mission = true, .level = true, .editor = true, .campaign_editor = true },
            .editor => .{ .editor = true, .campaign_editor = true },
            .campaign_editor => .{ .campaign_editor = true },
            // The hub editor drill-in: the campaign graph stays alive
            // (edits write through into CampaignEditor.hubs by handle),
            // the drill-in state is screen-local (the scope rule clears
            // it on every transition away - the return to the campaign
            // map included). DESIGN → Campaigns & the Campaign Editor →
            // The editor-state split.
            .hub_editor => .{ .campaign_editor = true, .hub_editor = true },
            .replay_viewer => .{ .replay_viewer = true },
        };
    }
};

// Transient real-time pacing state, set when a `wait` event is processed and
// drained by update() as frames elapse. Purely cosmetic: never affects
// gameplay outcomes and is nulled out during replay reconstruction. Stored in
// microseconds to avoid truncation drift when accumulating small frame deltas.
pub const WaitState = struct {
    remaining_microseconds: u64,
    /// The event-stack depth when this wait was pushed. While the wait drains,
    /// the live loop processes anytime-interjected events (e.g. swap_weapons)
    /// down to this depth so they're handled immediately instead of sitting
    /// on the stack until the wait elapses. Set by the `wait` handler to the
    /// post-pop stack length (the remaining enemy-turn events). Replay never
    /// reads it - replay streams events straight through and clears
    /// `waiting` after - so it's harmless dead data in any snapshot that
    /// catches a mid-wait state (and idle points are stack-empty, so a wait
    /// implies no snapshot is taken at that moment anyway).
    baseline_stack_depth: usize = 0,
};

// Transient view/input state. Deliberately NOT part of the undoable GameState:
// it never affects gameplay outcomes and is not reconstructed by event replay.
// Lives on GameStateHistory alongside settings. This is classes 2-4 of the
// UI state classification (view affordances, scrolls, gesture lifecycles -
// see DESIGN → UI Framework → UI state classification); the class-1 SEMANTIC
// SURFACE state lives on GameState (`ui_surfaces`, event-driven). These
// classes reset wholesale on screen/world change in the live loop (see
// gameLoop), not by an event.
//
// `tile_cursor` is the tile currently under the logical cursor (mouse or
// arrow-key driven). It lives here, not on GameState, because it is transient
// input state: auto_target_at_cursor reads it in the input path
// (handleIdleInput), and the resulting player_use_skill event is what replay
// reproduces - the cursor value at prepare-time is never needed for
// reconstruction. See DESIGN → Replay & Side Effects (SessionState rule).
/// The session-scoped record of an editor save: the mission's resolved
/// uuid + the persistent-dir path it landed in. Owned by
/// `SessionState.editor_saved_mission` (backing-owned strings, freed +
/// replaced on each save). See DESIGN → Level Editor → Mission identity.
pub const EditorSavedMission = struct {
    uuid: []const u8,
    dir_path: []const u8,
};

/// One mission-local `.png` scanned for the editor sprite picker's Mission
/// tab (owned by `SessionState.editor_mission_sprites`). `pixel_dims` is
/// the PNG's IHDR dims, resolved at scan time so `view()` stays
/// file-free; (0, 0) when the file isn't a readable PNG (the cell
/// aspect-fit degrades to the full cell - `scaleToFit`'s fallback).
pub const MissionSprite = struct {
    file_name: []const u8,
    /// The content-addressed mission-local id (`custom/missions/<dir>/<stem>`)
    /// - the sprite picker's pick payload + the id the edited type
    /// stores on commit. MINTED AT SCAN TIME (backing_allocator, freed
    /// with the list) so every consumer references session-owned bytes:
    /// the pick payload that rides `PlayerInput.clicked_payload`
    /// borrows this slice, and a same-frame borrow of session-lifetime
    /// bytes is safe indefinitely (the per-frame view mint it replaced
    /// died at the frame's render reset - the lifetime hazard the
    /// observability stash exposed).
    stored_id: []const u8,
    pixel_dims: types.Vector2,
};

/// Free the session-owned decoration registry (SessionState's
/// `editor_decoration_registry`): the duped sprite strings (`id` aliases
/// `sprite` - one free per definition), each layer's sprite, the footprint
/// + layers arrays, and the slice. The OWNED shape - every string is duped
/// into the owning allocator at load (editor/handlers' registry load);
/// loaders' freeDecorationRegistry is the borrowed-shape free (strings
/// still owned by the parsed sections). Shared by the registry re-load's
/// previous-free + the history deinit (the re-boot teardown).
pub fn freeEditorDecorationRegistry(
    registry: []const types.DecorationTypeDef,
    allocator: std.mem.Allocator,
) void {
    for (registry) |definition| {
        allocator.free(definition.sprite);
        for (definition.layers) |layer| allocator.free(layer.sprite);
        allocator.free(definition.footprint);
        allocator.free(definition.layers);
    }
    if (registry.len > 0) allocator.free(registry);
}

/// One transient toast notification (see DESIGN → Error Handling → Toast
/// surface): a one-line success/info message, dead center, expiring
/// against `session_clock` (the pause-independent clock - the toast must
/// expire in real time even under a modal overlay).
pub const Toast = struct {
    text: []const u8,
    /// The `session_clock` microsecond stamp past which the frame's clock
    /// site clears the toast.
    expires_at_session_us: u64,
};

/// The toast duration - one tweak site (DESIGN → Error Handling → Toast
/// surface; 1s by shipped default).
const toast_duration_us: u64 = std.time.us_per_s;

pub const SessionState = struct {
    /// Sentinel for `save_files_last_scan_us` - no scan has run yet this
    /// session.
    pub const save_files_never_scanned: u64 = std.math.maxInt(u64);

    input_state: input.InputState = .{},

    /// Set by the console channel when an INPUT command merged this frame
    /// (press/release/move/scroll/type/action): the render gate honors it
    /// alongside the vsync interval, so the NEXT frame renders before any
    /// further scripted command can act. Without it, console commands land
    /// per uncapped game-loop frame while views refresh only per render
    /// interval - a scripted click could hit-test the view from BEFORE the
    /// previous command's effect (observed live as the intermittent
    /// hub-click swallow). Cleared by the render gate after the forced
    /// render. Never replayed (the input layer never runs during replay).
    force_render_next: bool = false,
    ui_state: UiState = .{},
    tile_cursor: ?types.Vector2 = null,
    /// Whether an autosave exists in the persistent dir at session start.
    /// Detected once in `createSessionSetup` (a file-stat, not per-frame I/O
    /// - `view()` is pure over GameState + SessionState + frame arena, no
    /// file access). Drives the main-menu Continue button on a fresh launch
    /// before PlayerData is populated; once PlayerData is populated (any
    /// path), the populated branch drives Continue instead. Off the undoable
    /// GameState → replay-safe by construction. See DESIGN → File System &
    /// IO (autosave).
    autosave_available: bool = false,

    /// The on-disk path of the persistent data dir, for user-facing messages
    /// (the Save Game tooltip: "Saves to <dir>/saves/"). Set once by the
    /// NATIVE entry from its resolved path (flag / env / $HOME - a
    /// process-lifetime allocation); null on web, where the export is a
    /// browser download with no user-visible path. Off the undoable
    /// GameState → replay-safe by construction.
    persistent_dir_path: ?[]const u8 = null,

    /// The save files listed in the load-save browser (newest first), plus
    /// the session-clock stamp of the last scan (session_clock, not the
    /// animation clock, so the throttle keeps ticking while the browser
    /// overlay pauses the game). File-derived UI state
    /// like `autosave_available` - off the undoable GameState, but scanned
    /// from the input path (never `view()`, which stays file-free): on open
    /// + throttled periodic rescans while the browser is open, so files
    /// dropped into saves/ from outside appear live. Owned by
    /// `backing_allocator`; each rescan frees the previous slice, so the
    /// only leak is the FINAL list at process exit (bounded, one slice).
    save_files: []file_source_mod.SaveFileEntry = &.{},

    /// The LOCAL missions under `missions/` in the persistent dir (the
    /// editor browser's Your Missions tab + the custom-missions middle
    /// panel - one list per concern, rescanned by whichever surface opens).
    /// Scanned from the input path when a surface OPENS (never `view()`,
    /// which stays file-free) - no periodic rescan while open: nothing can
    /// add a local mission while the surface is up (a web import triggers
    /// its own explicit rescan), so a reopen is the refresh path. Owned by
    /// `backing_allocator`; each scan frees the previous list, so the only
    /// leak is the FINAL list at process exit (the editor_mission_sprites
    /// pattern).
    local_missions: []file_source_mod.FileSource.MissionEntry = &.{},

    /// The OFFICIAL missions listed in the editor's mission browser (the
    /// Official tab: the shipped embedded campaign missions). Parsed from
    /// the embedded mission.txt files at the browser's FIRST open of the
    /// session (the embedded map is immutable per build - no rescan ever);
    /// `editor_official_missions_scanned` gates the one-time scan. Owned by
    /// `backing_allocator`; kept for the session (the only leak is the
    /// final list at process exit - bounded, one slice).
    editor_official_missions: []file_source_mod.FileSource.MissionEntry = &.{},
    editor_official_missions_scanned: bool = false,

    /// The LOCAL campaigns listed in the campaign browser (the Your
    /// Campaigns tab: `campaigns/` in the persistent dir - see
    /// `file_source.listCampaigns`). The local_missions pattern:
    /// scanned when the browser OPENS (view stays file-free, no periodic
    /// rescan while open - reopening is the refresh path), owned by
    /// `backing_allocator`, each scan freeing the previous list.
    campaign_browser_local: []file_source_mod.FileSource.CampaignEntry = &.{},

    /// The campaign editor's background-picker stems (the campaign dir's
    /// PNG stems + the current stem, scanned at the picker's open - the
    /// rescanEditorMissionSprites pattern; session-owned, backing
    /// allocator, freed by the rescan).
    campaign_background_stems: []const []const u8 = &.{},

    /// The campaign save's identity MEMO (the editor_saved_mission
    /// pattern, extended): the uuids + canonical dirs minted THIS session
    /// for content whose GameState identity is still empty (fresh
    /// campaigns/hubs/missions - the write-only mint rule means the
    /// state's uuid never fills in; the memo is how repeated saves keep
    /// the same identity). Keyed by handle; the campaign itself uses the
    /// sentinel handle `campaign_save_memo_handle`. Session-owned
    /// (backing allocator, appended by the save, never freed - bounded by
    /// the session's fresh-content count).
    campaign_save_memos: []types.CampaignSaveMemo = &.{},

    /// The campaign save's deletion list: the content dirs of hubs/
    /// missions deleted this session, collected by the delete handlers
    /// (gated !replaying) and reconciled at the NEXT full save (an entry
    /// whose dir is back in the graph - an UNDO restored it - is skipped;
    /// only genuinely-absent content is removed from disk, and only at
    /// the save - never at the delete). Session-owned, appended by the
    /// handlers.
    campaign_deleted_dirs: []const []const u8 = &.{},

    /// The OFFICIAL campaigns (the Official tab: the shipped embedded
    /// campaigns). Parsed at the browser's FIRST open of the session (the
    /// embedded map is immutable per build); the `_scanned` flag gates the
    /// one-time scan. The editor_official_missions pattern.
    campaign_browser_official: []file_source_mod.FileSource.CampaignEntry = &.{},
    campaign_browser_official_scanned: bool = false,

    /// The campaign whose graph the world map is VIEWING (the campaign
    /// browser's pick). Null = the ACTIVE campaign (`current.campaign` on
    /// GameState - the map falls back to it). Viewing ≠ state (DESIGN →
    /// Campaigns & the Campaign Editor → Campaign switching): this cache
    /// is session-side acquisition, never recorded, never replayed; the
    /// pick derives the graph with the same loader chain the active
    /// campaign's load uses, but through plain file reads (no
    /// reconstruction cache - nothing about it is event-relevant). Picking
    /// the ACTIVE campaign clears the slot. Owned by `backing_allocator`;
    /// freed + replaced on repick, freed at the session deinit
    /// (`loaders.freeCampaign`).
    viewed_campaign: ?types.Campaign = null,

    /// The mission-local `.png`s for the editor sprite picker's Mission
    /// tab (see DESIGN → Architecture → Level Editor → Editor UI layout -
    /// the centered sprite picker). Scanned from the input path when the
    /// picker OPENS (never `view()`, which stays file-free); re-scanned on
    /// every open, so a png dropped into the mission dir appears on the
    /// next open. Each entry carries the file's pixel dims (IHDR,
    /// resolved at scan time - the decoration cells' aspect-fit needs
    /// them and view() must stay file-free). Owned by
    /// `backing_allocator`; each scan frees the previous list, so the only
    /// leak is the FINAL list at process exit (bounded, one slice).
    editor_mission_sprites: []MissionSprite = &.{},
    /// The hub editor's HUB-LOCAL sprite scan (the drilled-in hub's
    /// content dir PNGs - the editor_mission_sprites pattern over the
    /// hub's path; empty for an unsaved hub, no dir to scan). Backing-
    /// owned, freed + rebuilt by each rescan (the open_editor_sprite_
    /// picker arm's hub branch).
    hub_sprites: []MissionSprite = &.{},

    /// The decoration registry (`data/decorations.txt` prefabs - the
    /// decoration sprite picker's Official tab + the commit site's
    /// prefab-adoption source). Loaded when the editor OPENS (never
    /// `view()`, which stays file-free); owned by `backing_allocator`,
    /// each load frees the previous list, so the only leak is the FINAL
    /// list at process exit (the editor_mission_sprites pattern).
    editor_decoration_registry: []const types.DecorationTypeDef = &.{},
    /// The mission this editing session last SAVED - the write-only uuid
    /// mint's memory. A re-save reuses the memo's uuid (stable identity
    /// across saves, no churn) instead of minting again; a mission OPENED
    /// from disk carries its uuid in `editor.mission` and doesn't need the
    /// memo. The save is an input-layer side effect off the undo timeline
    /// (replay never runs the input layer), so the random uuid living
    /// HERE breaks nothing - GameState stays uuid-free for fresh missions.
    /// Backing-owned strings, freed + replaced on each save; the FINAL
    /// value leaks at process exit (the editor_mission_sprites pattern).
    editor_saved_mission: ?EditorSavedMission = null,

    /// The stashed bytes of a validation replay that was NOT auto-written
    /// (the run was slower than the personal best - the personal-best
    /// overwrite guard; see DESIGN → Custom Missions & Online Services →
    /// Validation replay). Backing-allocator owned (survives arena
    /// compaction); freed + replaced by the next validation's stash, freed
    /// when the manual Overwrite Replay button writes it, freed when the
    /// next run starts (a new run retires the previous offer). Null when no
    /// overwrite is on offer. Set by mission_io.writeValidationReplay;
    /// cleared at start_validation (both gated `!replaying` - side-effect
    /// state, replay must not eat a pending offer on undo/redo scrubbing).
    pending_validation_replay: ?[]const u8 = null,

    /// True when the just-finished validation run was slower than the
    /// personal best and the validation stats screen should show the
    /// manual Overwrite Replay button. Cleared with the stash.
    validation_replay_overwrite_offered: bool = false,

    /// The validated mission's personal-best turn count (the replay
    /// FILE's derived turns - what the author medal targets derive from).
    /// Captured at the validation-replay write site (both guard branches:
    /// the kept old file's turns, or the just-written run's). Null when
    /// no replay has landed (a failed write - the popup says so). Display
    /// state for the validation stats screen; the browser/UI derives from
    /// the file itself later.
    validation_personal_best_turns: ?u32 = null,

    /// The mission-start medal capture: the entered mission's author turn
    /// count when its dir carries a validation replay certifying the
    /// mission's CURRENT content (the checkMissionValidationArtifact
    /// standard - validation_replay.authorTurnsForValidatedMission), null
    /// when unvalidated. The campaign mission-complete variant derives its
    /// medal row's targets from this (validation runs use
    /// `validation_personal_best_turns` instead). Captured in the
    /// start_mission handler, gated `!replaying` (side-effect display
    /// state - view is file-free, the same class as
    /// validation_personal_best_turns), and REWRITTEN on every mission
    /// start, so it can never describe a stale mission.
    mission_author_turns: ?u32 = null,
    save_files_last_scan_us: u64 = save_files_never_scanned,
    // Camera pan (right-drag): offset in world pixels added to the player-
    // centered camera, plus the drag anchor + press position. Transient view
    // state - off the undoable GameState, replay-safe by construction (like
    // tile_cursor / the animation clock). Levels/hubs only. A deliberate pan
    // PINS the view: frame() re-anchors it when the player's tile changes
    // (the camera stays where it was panned instead of following the player
    // - applyCameraPanPersistence in main.zig) and clears it on screen/world
    // transition + editor level-tab switch. The pan engages only once the
    // pointer moves beyond ui.drag_threshold_pixels from the press. See
    // handleCameraPan in input_gestures.zig.
    camera_pan: ?types.Vector2 = null,
    camera_pan_anchor: ?CameraPanAnchor = null,
    // Press position (full-precision pointer space) of a right-drag that
    // hasn't crossed the drag threshold yet; dropped when the pan engages
    // (latch - a wiggle back near the press point keeps panning) and on
    // release. Read only by handleCameraPan.
    camera_pan_press: ?input.PointerPosition = null,

    /// Held keyboard modifiers at this frame, copied from the per-frame
    /// `PlayerInput.modifiers` each tick in `update()`. Read by `view()` to
    /// highlight the salvage-tool indicator while Shift is held. Transient
    /// view state - off the undoable GameState, replay-safe by construction
    /// (like tile_cursor / camera_pan). See DESIGN → Input.
    held_modifiers: types.Modifiers = .{},

    /// Monotonic session-relative animation clock (accumulated microseconds).
    /// Advanced by `frame()` only when the world isn't paused (options menu /
    /// pending error open), so anims freeze during pause and resume cleanly.
    /// Read by `view()` to pick sprite-animation frames (the flag banner) and
    /// gate one-shot anims (skill-icon pop, hit flash, damage/heal numbers).
    /// NEVER read by event handlers - that would
    /// make a handler impure (its output would depend on wall-clock time),
    /// breaking the replay-verification invariant (handlers are deterministic
    /// functions of (state, event)). See DESIGN → Animation. Off the
    /// undoable GameState → never in snapshots → replay-safe by construction
    /// (replay doesn't render anyway). A fresh session starts at 0 so looping
    /// anims start at frame 0 (raw wall-clock mod would start mid-loop).
    animation_clock: u64 = 0,

    /// Non-pause-gated session-relative monotonic clock (accumulated
    /// microseconds). Unlike `animation_clock` (which freezes during pause),
    /// this advances every frame regardless - the clock for
    /// pause-independent timing: debounced write deadlines (currently
    /// settings persistence, so writes fire even while the options menu
    /// is open - see DESIGN → Input) and the outline stripe phase (so UI
    /// marching outlines animate everywhere, options/settings menus
    /// included - see DESIGN → Animation). Off the undoable GameState, so
    /// replay-safe by construction.
    session_clock: u64 = 0,

    /// Snapshot of the render resolution the last time `frame()` applied it
    /// to the backend. `frame()` compares `history.settings.render_resolution`
    /// against this and calls `backend.applyRenderResolution` on a diff, then
    /// updates it on success. Initialized to the default preset - the backend
    /// creates its target at the same default before settings load, so the
    /// snapshot starts in sync and a default setting costs no first-frame
    /// swap. On apply failure the setting REVERTS to this value (the backend
    /// kept its old target), so it also names the "kept" preset in the
    /// failure popup. See DESIGN → Platform Seam → Render target resolution.
    last_applied_render_resolution: types.RenderResolution = types.default_render_resolution,

    /// Smoothed FPS counter for the optional on-screen diagnostic overlay
    /// (`settings.show_fps`). An exponential moving average over the actual
    /// rendered frame interval (the time between consecutive renders, sampled
    /// in `frame()`'s render gate). Transient view state - off the undoable
    /// GameState, advanced in `frame()` only (never in handlers, so the
    /// replay-purity invariant holds), so replay-safe by construction. 0
    /// until the first render lands (then seeded with the first instant FPS).
    /// See DESIGN → Animation for the clock-in-`frame()`-only invariant this
    /// mirrors.
    fps_smoothed: f32 = 0,

    /// Pending debounced writes (currently settings persistence). A small fixed array keyed by `PendingWrite.Tag`; each tag
    /// coalesces (a new dirty-mark refreshes the deadline rather than
    /// enqueueing a second write). Fired by `frame()` when the deadline
    /// elapses (gated `!replaying` - but `frame()` is the live path, so the
    /// gate is automatic). See DESIGN → Input.
    pending_writes: [max_pending_writes]?PendingWrite = @splat(null),

    /// Pending sound cues (base + optional layer) queued by event
    /// handlers (gated `!replaying`) and input handlers during a frame.
    /// Drained by `frame()` after the update drain and played via the
    /// backend. Off the undoable GameState → replay-safe by construction
    /// (replay queues nothing; the `!replaying` gate is at the push site).
    /// Backed by `backing_allocator` (not an arena - cleared each frame, so
    /// an arena would leak growth). See DESIGN → Audio.
    pending_sounds: std.ArrayListUnmanaged(types.SoundCue) = .empty,

    /// Pending clipboard text queued by the input path (the repo-link
    /// button's native click - browser_url.handleRepoLinkClick; the web
    /// arm opens the tab directly instead). Drained by `frame()` after
    /// the update drain and applied via the backend's clipboard
    /// (`rl.setClipboardText`); empty = nothing pending. A pure input-path
    /// side effect, never recorded - off the undoable GameState →
    /// replay-safe by construction (replays replay events, never
    /// PlayerInput). Backed by `backing_allocator`, cleared each drain
    /// (the `pending_sounds` convention).
    pending_clipboard_text: std.ArrayListUnmanaged(u8) = .empty,

    /// Pending one-shot anims queued by event handlers (gated `!replaying`)
    /// during a frame. `frame()` drains this after the update drain, stamps
    /// `end_clock = animation_clock + duration_us`, and appends to
    /// `active_anims`. Mirrors `pending_sounds` (see DESIGN → Audio /
    /// Animation). Backed by `backing_allocator` (cleared each frame).
    pending_anims: std.ArrayListUnmanaged(types.PendingAnim) = .empty,

    /// Active one-shot anims. `view()` filters this each frame (event_index
    /// < current_event_index AND animation_clock < end_clock) - no explicit
    /// removal of elapsed/undone entries. Cleared on screen/world transition
    /// (an anim is out of scope once the world it belonged to is gone).
    /// Grows unbounded within a screen (accepted, same tradeoff as
    /// `event_history`); bounded in practice by short durations + the
    /// transition clear. See DESIGN → Animation.
    active_anims: std.ArrayListUnmanaged(types.ActiveAnim) = .empty,

    /// The editor tile-tool paint drag's visited-tile set (see
    /// `handleEditorTileDrag` in input_gestures.zig): tiles the current drag
    /// has already entered, so wiggling back over painted ground never
    /// re-fires. Reset (capacity retained) at every drag press. Session-
    /// owned rather than UiState so the wholesale UiState reset on screen
    /// transitions can't orphan the buffer; bounded by the longest drag.
    /// Backed by `backing_allocator` (the `active_anims` shape).
    editor_tile_drag_visited: std.ArrayListUnmanaged(types.Vector2) = .empty,

    /// The button currently under a press (the `Action` it carries), for the
    /// press-then-release click model: the action fires on release over the
    /// SAME button, drag-off cancels. Null when no button is pressed. Off the
    /// undoable GameState → replay-safe by construction (UI interaction is
    /// live-only, never replayed). See DESIGN → Audio / Input.
    pressed_button: ?types.Action = null,

    /// The text field currently under a press (its `TextFieldRef`), for the
    /// same press-then-release model as `pressed_button`: release over the
    /// SAME field focuses it (or positions the caret when it is already
    /// focused), drag-off cancels. Null when no field is pressed. Off the
    /// undoable GameState, like `pressed_button`. See DESIGN → UI Framework
    /// → Text input widget.
    pressed_text_field: ?types.TextFieldRef = null,

    // A recoverable load failure (a corrupt/overridden config file, an
    // incompatible session log, etc.) surfaced to the player as a modal
    // popup. Set by the drain loop after a handler returns an error and
    // the state is reverted to the last idle-point snapshot; cleared on
    // dismiss (`Action.dismiss_error`). Off the undoable GameState, so
    // replay-safe by construction (like the other fields here). The message
    // is duped into `history_arena` (durable across frames until process
    // exit); overwriting a prior error leaks the old bytes in the arena -
    // accepted, since errors are rare and small (same unbounded-arena
    // tradeoff as `event_history`). See DESIGN → Error Handling.
    pending_error: ?[]const u8 = null,

    /// Scroll offset for the error popup's body, in LINES - the index of
    /// the first visible body line (the game-wide row-scroll convention;
    /// see DESIGN → Error Handling → Recoverable error surface). Reset to
    /// 0 by `setPendingError`. Lower-clamped at the input site; upper-
    /// clamped in `buildErrorPopup` (the view is the only place that knows
    /// the wrapped line count).
    error_scroll_offset: i32 = 0,

    /// Exit Game requested (the main-menu options menu's Exit Game button,
    /// native-only - the button is not emitted on web). A request, not a
    /// state transform: never recorded, off the undo timeline; the game
    /// loop's exit condition consumes it, and the shutdown defers flush
    /// pending writes + diagnostics on the way out.
    quit_requested: bool = false,

    /// Import Game completed - the imported ziplop.zip has been overlaid onto
    /// the persistent dir and the session must re-boot (web only; native
    /// never sets it - the main-menu Import Game button is web-only, the
    /// poll that sets this is comptime-dead on native). A request, not a
    /// state transform: never recorded, off the undo timeline (input-path
    /// side effect, the reset-to-defaults class - the reboot resets the
    /// timeline anyway). The WEB DRIVER consumes it at the FRAME BOUNDARY,
    /// right after `frame` returns and before the next rAF: a mid-frame
    /// swap would be a use-after-free of the old history (the running frame
    /// holds references into it). Read before the old history is freed.
    /// See DESIGN → File System & IO → Web storage model + game_zip.zig.
    pending_import_reboot: bool = false,

    /// The active toast - a transient one-line success/info notification,
    /// top middle (flush below the top bar), auto-expiring (see DESIGN →
    /// Error Handling → Toast
    /// surface). Off the undoable GameState, so replay-safe by
    /// construction. Single-slot by design: a new toast overwrites. Bytes
    /// live in the history arena (the setPendingError convention); clear
    /// drops the pointer.
    active_toast: ?Toast = null,

    /// Copy `msg` into the durable history arena and set it as the pending
    /// error. Overwrites (leaks) any prior message. The caller passes
    /// `history_arena.allocator()` so the message outlives `current_arena`
    // compaction (idle points) - a `current_arena`-backed message could be
    // freed while the popup is still displayed.
    pub fn setPendingError(
        self: *SessionState,
        allocator: std.mem.Allocator,
        msg: []const u8,
    ) void {
        self.pending_error = allocator.dupe(u8, msg) catch
            @panic("failed to allocate pending error message");
        self.error_scroll_offset = 0;
    }

    /// Clear the pending error. The bytes live in `history_arena` (never
    /// individually freed), so this just drops the pointer.
    pub fn clearPendingError(self: *SessionState) void {
        self.pending_error = null;
    }

    /// The pending error message, or null when no popup is shown.
    pub fn pendingError(self: *const SessionState) ?[]const u8 {
        return self.pending_error;
    }

    /// Set the toast (overwrites any prior - single-slot by design; the
    /// cases are rare and never simultaneous). Bytes are duped into the
    /// durable history arena (the setPendingError convention: outlives
    /// current_arena compaction, never individually freed). Forces a
    /// render so the appearance shows under render gating.
    pub fn setToast(
        self: *SessionState,
        allocator: std.mem.Allocator,
        message: []const u8,
    ) void {
        self.active_toast = .{
            .text = allocator.dupe(u8, message) catch
                @panic("failed to allocate toast text"),
            .expires_at_session_us = self.session_clock + toast_duration_us,
        };
        self.force_render_next = true;
    }

    /// Clear the toast (expiry, or overwrite via setToast); the bytes
    /// live in the history arena, so this drops the pointer.
    fn clearToast(self: *SessionState) void {
        self.active_toast = null;
    }

    /// Clear the toast if its time has passed - the frame's clock site
    /// calls this right after advancing `session_clock`. Returns whether
    /// a toast was cleared, so the caller forces the render that shows
    /// the disappearance under render gating. A null toast is a no-op.
    pub fn expireToast(self: *SessionState) bool {
        const toast = self.active_toast orelse return false;
        if (self.session_clock < toast.expires_at_session_us) return false;
        self.clearToast();
        return true;
    }

    /// Append a plain one-shot sound (a base-only cue) to the pending
    /// queue. Callers gate on `!history.replaying` so replaying pushes
    /// nothing (replay-safe by construction). `allocator` is
    /// `history.backing_allocator`. See DESIGN → Audio.
    pub fn queueSound(
        self: *SessionState,
        allocator: std.mem.Allocator,
        sound: types.SoundId,
    ) void {
        self.queueCue(allocator, .{ .base = sound });
    }

    /// Append a layered sound cue (base + optional layer) to the pending
    /// queue. Same replay-gate convention as `queueSound` (the gate is at
    /// the call site). See DESIGN → Audio (layered cues).
    pub fn queueCue(
        self: *SessionState,
        allocator: std.mem.Allocator,
        cue: types.SoundCue,
    ) void {
        self.pending_sounds.append(allocator, cue) catch
            @panic("failed to queue sound");
    }

    /// Queue text for the platform clipboard (the repo-link button's
    /// native click). The `queueSound` convention: pushed on the input
    /// path, drained by `frame()` at the frame boundary.
    pub fn queueClipboardText(
        self: *SessionState,
        allocator: std.mem.Allocator,
        text: []const u8,
    ) void {
        self.pending_clipboard_text.appendSlice(allocator, text) catch
            @panic("failed to queue clipboard text");
    }

    /// Drain and return the pending clipboard text (empty = nothing
    /// pending). The `drainPendingSounds` convention: length reset to 0,
    /// the backing bytes left intact for the caller's read.
    pub fn drainPendingClipboardText(self: *SessionState) []const u8 {
        const text = self.pending_clipboard_text.items;
        self.pending_clipboard_text.items.len = 0;
        return text;
    }

    /// Queue the layer half of an action cue for `action` - no base (the
    /// release seam owns the base up, and keyboard-triggered actions get
    /// the layer alone so keys stay click-sound-free). A missing layer
    /// file is silent - no fallback. Callers gate on `!history.replaying`
    /// (the `queueSound` convention).
    pub fn queueActionSound(
        self: *SessionState,
        allocator: std.mem.Allocator,
        action: types.Action,
    ) void {
        self.queueCue(allocator, .{
            .layer = .{ .action = action },
        });
    }

    /// Drain and return the pending sounds slice, with same-frame
    /// duplicate cues COALESCED: an exact (base + layer) match earlier in
    /// the batch plays once (first occurrence wins, order preserved).
    /// The frame's drained batch is one perceptual moment - the shipped
    /// case is the salvage region, which queues one item cue per
    /// occupied slot and drains inline in a single frame - and the
    /// backend's voice pool deliberately overlaps only ACROSS frames
    /// (its cadence floor is the 40ms key-repeat interval; same-frame
    /// duplicates used to sit beneath the old single-buffer restart
    /// semantics for free). Not a cooldown: the coalescing is per-batch,
    /// no time state - a re-queue on any later frame always plays.
    /// The caller owns playing them; the queue length is reset to 0
    /// (capacity retained) WITHOUT memset - Zig's
    /// `clearRetainingCapacity` does `@memset(items, undefined)` which
    /// would clobber the slice the caller just received before they play
    /// it. We reset the length directly instead, leaving the backing
    /// bytes intact (they'll be overwritten on the next `append`). See
    /// DESIGN → Audio.
    pub fn drainPendingSounds(
        self: *SessionState,
    ) []const types.SoundCue {
        const items = self.pending_sounds.items;
        // In-place compaction: `kept` never exceeds the read index, so
        // writing `items[kept]` never clobbers an unread cue.
        var kept: usize = 0;
        for (items) |cue| {
            var duplicate = false;
            for (items[0..kept]) |kept_cue| {
                if (std.meta.eql(kept_cue, cue)) {
                    duplicate = true;
                    break;
                }
            }
            if (duplicate) continue;
            items[kept] = cue;
            kept += 1;
        }
        self.pending_sounds.items.len = 0;
        return items[0..kept];
    }

    /// Append a pending one-shot anim. Callers gate on `!history.replaying`
    /// (same convention as `queueSound`). `allocator` is
    /// `history.backing_allocator`. See DESIGN → Animation.
    pub fn queueAnim(
        self: *SessionState,
        allocator: std.mem.Allocator,
        anim: types.PendingAnim,
    ) void {
        self.pending_anims.append(allocator, anim) catch
            @panic("failed to queue anim");
    }

    /// Drain and return the pending anims slice. The caller stamps
    /// `end_clock` and moves entries into `active_anims`; the queue length is
    /// reset to 0 (capacity retained) without memset, like
    /// `drainPendingSounds` - the backing bytes stay valid until the next
    /// `append` overwrites them. See DESIGN → Animation.
    pub fn drainPendingAnims(
        self: *SessionState,
    ) []const types.PendingAnim {
        const anims = self.pending_anims.items;
        self.pending_anims.items.len = 0;
        return anims;
    }

    /// Clear all active + pending anims. Called on screen/world transition
    /// (an anim belongs to the world it was triggered in; a level-to-level
    /// or hub-to-level change invalidates it). See DESIGN → Animation.
    pub fn clearAnims(
        self: *SessionState,
    ) void {
        self.active_anims.clearRetainingCapacity();
        self.pending_anims.clearRetainingCapacity();
    }

    /// Stamp + activate the drained pending anims: `end_clock` from the
    /// live animation clock, and `start_clock` staggered for the queue
    /// kinds - per-ENTITY for damage/heal (a same-entity multi-hit in one
    /// drain doesn't overlap), per-KIND for material numbers, the single
    /// item-icon queue. The queue state is DERIVED from the active list
    /// (`stampAnimQueue`): only members that would render NOW (event in
    /// the projected history, clock window open) constrain spacing or
    /// occupy a fan lane, so undo, expiry, and the purge all release
    /// slots by construction. The clock is read HERE (the frame
    /// boundary), never in handlers, so the replay-purity invariant holds
    /// (handlers never touch wall-clock). Called by `frame()` after the
    /// update drain, which owns `current_event_index`.
    ///
    /// `material_number_anchor_open` (whether the inventory panel - the
    /// material numbers' anchor - is open) also PURGES: with the anchor
    /// gone, material-number anims stop + clear from BOTH lists (not
    /// merely hide - reopening the panel must not show stale numbers). The
    /// only anim class with an explicit removal; the coarse screen/world
    /// transition clear (clearAnims) covers the rest. See DESIGN →
    /// Animation.
    pub fn stampPendingAnims(
        self: *SessionState,
        allocator: std.mem.Allocator,
        material_number_anchor_open: bool,
        current_event_index: u32,
    ) void {
        if (!material_number_anchor_open) {
            // Purge the pending list BEFORE stamping so the activation
            // below can't resurrect a purged entry (the queue drains into
            // `anims` and re-appends every entry it sees).
            var pending_index: usize = 0;
            while (pending_index < self.pending_anims.items.len) {
                if (self.pending_anims.items[pending_index].kind == .material_number) {
                    _ = self.pending_anims.orderedRemove(pending_index);
                } else {
                    pending_index += 1;
                }
            }
            var active_index: usize = 0;
            while (active_index < self.active_anims.items.len) {
                if (self.active_anims.items[active_index].kind == .material_number) {
                    _ = self.active_anims.swapRemove(active_index);
                } else {
                    active_index += 1;
                }
            }
            // No bookkeeping to reset: the stagger/fan queue state is
            // DERIVED from the active list (stampAnimQueue), so removing
            // the purged numbers releases their slots - a fresh number
            // after a reopen starts immediately, at the canonical angle.
        }
        const pending_anims = self.drainPendingAnims();
        for (pending_anims) |anim| {
            // The staggered kinds (number + icon anims) space same-queue
            // anims via `stampAnimQueue` - which also assigns the travel
            // fan (consecutive queue members ride distinct rays, first
            // always canonical); other anims start immediately, unfanned.
            // `start_clock` is when the anim begins visibly advancing;
            // `end_clock` is `start_clock + duration_us`. See DESIGN →
            // Animation.
            var fan_offset_degrees: i32 = 0;
            const start_clock: u64 = switch (anim.kind) {
                .damage_number, .heal_number => blk: {
                    // Damage + heal share the per-entity queue (a mixed
                    // stream on one entity staggers + fans together).
                    const stamped = stampAnimQueue(
                        self.active_anims.items,
                        anim.kind,
                        self.animation_clock,
                        number_stagger_gap_microseconds,
                        current_event_index,
                    );
                    fan_offset_degrees = stamped.fan_offset_degrees;
                    break :blk stamped.start_clock;
                },
                .material_number => blk: {
                    const stamped = stampAnimQueue(
                        self.active_anims.items,
                        anim.kind,
                        self.animation_clock,
                        number_stagger_gap_microseconds,
                        current_event_index,
                    );
                    fan_offset_degrees = stamped.fan_offset_degrees;
                    break :blk stamped.start_clock;
                },
                .item_icon => blk: {
                    // The pickup anims' single stagger queue: every
                    // item-icon anim shares the inventory-button anchor,
                    // so there is no target dimension.
                    const stamped = stampAnimQueue(
                        self.active_anims.items,
                        anim.kind,
                        self.animation_clock,
                        item_icon_stagger_gap_microseconds,
                        current_event_index,
                    );
                    fan_offset_degrees = stamped.fan_offset_degrees;
                    break :blk stamped.start_clock;
                },
                else => self.animation_clock,
            };
            self.active_anims.append(allocator, .{
                .event_index = anim.event_index,
                .kind = anim.kind,
                .start_clock = start_clock,
                .end_clock = start_clock + anim.duration_us,
                .fan_offset_degrees = fan_offset_degrees,
            }) catch @panic("failed to activate anim");
        }
    }

    /// Mark a debounced write as dirty. If a write with the same tag is
    /// already pending, refresh its deadline (debounce - a burst of changes
    /// coalesces into one write). If not, enqueue a new one. The max-wait cap
    /// guarantees a write fires within `write_max_wait_microseconds` of the
    /// first dirty mark even under continuous change (a steady stream that
    /// keeps refreshing the debounce would otherwise never fire). `now` is
    /// `session_clock` at the call site. See DESIGN → Input.
    fn markWriteDirty(
        self: *SessionState,
        tag: PendingWrite.Tag,
        write_fn: *const fn (*GameStateHistory) void,
        now: u64,
    ) void {
        // Refresh existing entry (debounce).
        for (&self.pending_writes) |*slot| {
            if (slot.*) |*entry| {
                if (entry.tag == tag) {
                    // If the dirty-since age already exceeds max-wait, fire
                    // immediately; otherwise push the deadline out by the
                    // debounce interval from now.
                    if (now - entry.dirty_since >= write_max_wait_microseconds) {
                        entry.deadline = now;
                    } else {
                        entry.deadline = now + write_debounce_microseconds;
                    }
                    return;
                }
            }
        }
        // Enqueue a new entry.
        for (&self.pending_writes) |*slot| {
            if (slot.* == null) {
                slot.* = .{
                    .tag = tag,
                    .write_fn = write_fn,
                    .dirty_since = now,
                    .deadline = now + write_debounce_microseconds,
                };
                return;
            }
        }
        // No room - the array is too small (a real bug; max_pending_writes
        // should cover all tags). Fail fast rather than firing a writer on
        // an undefined history pointer (UB).
        @panic("pending_writes overflow: max_pending_writes too small for the tag set");
    }

    /// Fire any pending writes whose deadline has elapsed. Called by `frame()`
    /// each tick after advancing `session_clock`. `history` is passed to each
    /// writer fn. Gated `!replaying` - but `frame()` is the live path (replay
    /// goes through `restoreTo`/`replayTo`, not `frame()`), so the gate is
    /// automatic. See DESIGN → Input.
    pub fn fireElapsedWrites(self: *SessionState, history: *GameStateHistory, now: u64) void {
        for (&self.pending_writes) |*slot| {
            if (slot.*) |entry| {
                if (now >= entry.deadline) {
                    entry.write_fn(history);
                    slot.* = null;
                }
            }
        }
    }

    /// Flush all pending writes immediately (shutdown safety net). Called by
    /// the native driver's `defer` and the web `beforeunload` handler so a
    /// quick change-then-quit isn't lost. See DESIGN → Input.
    pub fn flushPendingWrites(self: *SessionState, history: *GameStateHistory) void {
        for (&self.pending_writes) |*slot| {
            if (slot.*) |entry| {
                entry.write_fn(history);
                slot.* = null;
            }
        }
    }
};

/// Maximum number of concurrent pending writes (one per tag). Covers all
/// debounced-write systems; growing past this is a real bug.
const max_pending_writes: usize = 4;

/// Debounced-write cadence. A dirty mark fires after `write_debounce_microseconds`
/// of quiet, or immediately if dirty for longer than `write_max_wait_microseconds`
/// (so a continuous stream of changes can't starve the write forever).
const write_debounce_microseconds: u64 = 1 * std.time.us_per_s;
const write_max_wait_microseconds: u64 = 5 * std.time.us_per_s;

/// One pending debounced write. `write_fn` is called with the `GameStateHistory`
/// when the deadline elapses. See `SessionState.markWriteDirty`.
pub const PendingWrite = struct {
    pub const Tag = enum { settings };

    tag: Tag,
    write_fn: *const fn (*GameStateHistory) void,
    dirty_since: u64,
    deadline: u64,
};

/// Write the current settings to `settings.txt` in the persistent dir
/// (best-effort - errors are swallowed since a failed preferences write is
/// not critical; the preference just doesn't persist). The settings
/// `PendingWrite` writer fn, shared by preference-change persistence and
/// the startup repair write. Also called directly (a synchronous flush,
/// bypassing the debounce) by the reset-to-defaults backup, so
/// `settings.txt` holds the exact current settings before the byte copy -
/// see `input_handlers.backUpSettingsFile`. See DESIGN → Input → Debounced
/// writes.
pub fn writeSettingsToFile(history: *GameStateHistory) void {
    const allocator = history.backing_allocator;
    const bytes = writers.writeSettings(history.settings, allocator) catch return;
    defer allocator.free(bytes);
    history.file_source.writeFile("settings.txt", bytes) catch return;
}

/// Mark settings as dirty for debounced persistence. Called after a tunable
/// setting changes, and once at startup when the user-settings overlay
/// repaired stale entries (see DESIGN → Input → Binding overlay semantics).
pub fn markSettingsDirty(history: *GameStateHistory) void {
    history.session.markWriteDirty(.settings, writeSettingsToFile, history.session.session_clock);
}

/// The world point grabbed at the start of a camera-pan drag, in float tile
/// units so the cursor tracks it at sub-tile precision (an integer-tile
/// anchor would jump up to half a tile at drag start). See floatWorldPoint
/// in input.zig.
pub const CameraPanAnchor = struct {
    world_x: f32,
    world_y: f32,
};

pub const GameState = struct {
    screen: Screen,
    event_stack: []const Event,
    // Non-null while turn flow is paused (see WaitState).
    waiting: ?WaitState = null,
    /// The ACCELERATING-WAIT gap counter: how many `accelerating_wait` events
    /// have elapsed since the current effect chain began (reset by `use_skill`
    /// - every attack is skill-mediated). The wait arm computes its duration
    /// from this (125ms decayed by 3/4 per prior gap). Event-driven GameState -
    /// carried in snapshots, recomputed identically on replay - so the derived
    /// durations stay deterministic. See DESIGN → Architecture → Skill pacing.
    wait_acceleration: u32 = 0,
    player_data: PlayerData,
    camera: ?Camera,
    editor: ?Editor,
    campaign_editor: ?types.CampaignEditor = null,
    /// The hub editor drill-in (screen .hub_editor - see
    /// `types.HubEditor`). Null except on that screen.
    hub_editor: ?types.HubEditor = null,
    replay_viewer: ?ReplayViewer,
    campaign: ?Campaign,
    mission: ?Mission,
    level: ?Level,
    hub: ?Hub,
    /// Monotonic counter bumped whenever a new world is installed (start_hub,
    /// start_level, start_playtest, start_validation). Level-to-level
    /// transitions keep `screen == .level`, so the live loop can't detect a
    /// world swap from the Screen enum alone; this field gives it a second,
    /// world-scoped change signal so transient view/input state (tile cursor,
    /// camera pan, pressed button, ui_state) is reset on every world change,
    /// not just on screen changes. See DESIGN → Architecture.
    world_generation: u64 = 0,

    /// Info for the mission-complete overlay, set by `start_hub` when the
    /// hub entry follows a mission completion (carried through end_mission →
    /// start_hub), or by `end_validation` for the editor's stats screen.
    /// Null on a normal hub entry (new game, load save, abandon mission,
    /// editor exit). On the undo timeline (GameState) so undo/redo handles
    /// the overlay naturally. Cleared by `dismiss_mission_complete` (the
    /// Continue button). The overlay's stack slot pairs with the payload
    /// via `setCompletedMission` - every write site goes through it. See
    /// DESIGN → Architecture.
    last_completed_mission: ?types.MissionCompleteInfo = null,

    /// Class-1 semantic surface state - what UI is open. On the undo timeline
    /// behind the `toggle_ui_surface` / `inspect_entity` events so replay
    /// reproduces it and `validatePlayerAction` can gate gameplay
    /// orchestrators on the surface that supplies their trigger. See
    /// DESIGN → UI Framework → UI state classification.
    ui_surfaces: types.UiSurfaceState = .{},

    /// Transition to a new screen, clearing any data that was in scope
    /// for the old screen but is not in scope for the new one.
    /// Also clears the event stack to prevent dangling events from the
    /// previous screen (e.g. level events lingering after exit to menu).
    /// Set or clear the mission-complete overlay: the payload AND its
    /// overlay-stack slot move together (the view belts the render on the
    /// payload, Escape routes the pop to `dismiss_mission_complete`, and
    /// the two must never diverge). Every payload write site goes through
    /// here. EXCEPTION: a site whose handler still calls `transitionScreen`
    /// AFTER this (the end_validation restore) must re-open the surface
    /// after the transition - closeAll wipes the slot; the re-open site
    /// carries its own comment.
    pub fn setCompletedMission(self: *GameState, info: ?types.MissionCompleteInfo) void {
        self.last_completed_mission = info;
        if (info != null) {
            self.ui_surfaces.openSurface(.mission_complete);
        } else {
            self.ui_surfaces.close(.mission_complete);
        }
    }

    pub fn transitionScreen(self: *GameState, new_screen: Screen) void {
        self.event_stack = &.{};

        // Close every UI surface - class-1 surface state lives on
        // GameState, so the close runs HERE (inside the handlers that
        // install worlds / change screens) for replay to reproduce it;
        // the classes-2-4 wholesale reset stays in the live loop. Every
        // world install routes through this (start_level / start_hub /
        // start_playtest call it even when the screen enum stays the
        // same), so same-screen world swaps close surfaces too. See
        // DESIGN → UI Framework → UI state classification.
        self.ui_surfaces.closeAll();

        const old_scope = self.screen.scope();
        const new_scope = new_screen.scope();

        if (old_scope.campaign and !new_scope.campaign) self.campaign = null;
        if (old_scope.mission and !new_scope.mission) self.mission = null;
        if (old_scope.level and !new_scope.level) self.level = null;
        if (old_scope.hub and !new_scope.hub) self.hub = null;
        if (old_scope.editor and !new_scope.editor) self.editor = null;
        if (old_scope.campaign_editor and !new_scope.campaign_editor) self.campaign_editor = null;
        if (old_scope.hub_editor and !new_scope.hub_editor) self.hub_editor = null;
        if (old_scope.replay_viewer and !new_scope.replay_viewer) self.replay_viewer = null;

        self.screen = new_screen;
    }
};

// A saved GameState at a known event index, with its own arena owning all
// referenced memory. Used for both snapshots (frequent, ring buffer) and
// checkpoints (at major transitions, ring buffer).
pub const SavedState = struct {
    state: GameState,
    event_index: u32, // position in the full event history
    arena: std.heap.ArenaAllocator, // owns all memory referenced by this state
};

// One cached file read for a reconstruction-read event, keyed by
// (event_index, path). event_index is the index of the event under
// handling (processEvent increments current_event_index before dispatch,
// so it's current_event_index - 1); path distinguishes the multiple files a
// single handler may read (e.g. start_new_game reads new_player.txt then
// campaign.txt). Entries are appended in monotonic event-index order; within
// an event, in read order. See reconstruction_cache on GameStateHistory.
pub const ReconstructionCacheEntry = struct {
    event_index: u32,
    path: []const u8,
    bytes: []const u8,
};

/// How a cross-session reconstruction (reconstructFromEventLog) resolves
/// reconstruction reads. In-session replay (replayTo) is always
/// authoritative - live play populated the cache.
pub const ReconstructionReadPolicy = enum {
    /// Every read the replay will make is already cached (a session-log
    /// bundle pre-populated the cache via loadReconstructionCache). A
    /// cache miss is a broken or hand-edited bundle - fail fast, never
    /// silently fall back to disk.
    authoritative,
    /// Misses fall back to file_source and cache the result (the
    /// revalidate path): the validation replay deliberately carries no
    /// embedded cache - it replays against the mission's CURRENT files,
    /// hash-gated upstream - so the disk is the intended source.
    lazy_disk,
};

pub const snapshot_count = 8; // snapshots saved in each direction from current position
pub const checkpoint_count = 8; // checkpoints kept in ring buffer

/// A replay-verification failure caught in CHECKING mode (see
/// `GameStateHistory.replay_checking` / `reconstructFromEventLogChecking`).
/// Normal replay fails fast via @panic instead and never produces one of
/// these.
pub const ReplayRejection = struct {
    /// Index into the replayed event log where the divergence was caught
    /// (the event the verification was comparing when it failed).
    event_index: u32,
    /// Human-readable description - the same text the fail-fast path
    /// panics with.
    message: []const u8,
};

/// The inert default for `InitOptions.color_theme_definitions`: no
/// gradients, black theme colors. `view()` falls back to the fixed UI
/// palette with no definitions loaded.
const default_color_theme_definitions: ColorThemeDefinitions = .{
    .lightest = .{ .r = 0, .g = 0, .b = 0 },
    .darkest = .{ .r = 0, .g = 0, .b = 0 },
    .gradients = &.{},
};

/// The inert default for `InitOptions.salvage_definitions`: empty splits
/// (nothing salvageable). The history deinit skips zero-length splits, so
/// the comptime-empty slices need no ownership.
pub const default_salvage_definitions: SalvageDefinitions = .{
    .weapon = @splat(.{ .splits = &.{} }),
    .amulet = .{ .splits = &.{} },
    .coat = .{ .splits = &.{} },
    .gloves = .{ .splits = &.{} },
    .pants = .{ .splits = &.{} },
    .boots = .{ .splits = &.{} },
    .skill_tome = .{ .splits = &.{} },
};

pub const GameStateHistory = struct {
    // Player preferences - not part of game state, not affected by undo/redo.
    settings: Settings,

    // Transient view/input state - not part of game state, not affected by
    // undo/redo. See SessionState.
    session: SessionState = .{},

    // Static game data loaded once at startup.
    weapon_type_definitions: *const [weapon_type_count]WeaponTypeDefinition,
    color_theme_definitions: ColorThemeDefinitions,
    salvage_definitions: SalvageDefinitions,
    /// The upgrade-economy model (a value type - nothing to free at
    /// deinit): authored constants from data/upgrade_model.txt plus the
    /// derived starter stats; the wealth-gap price fns live in
    /// src/upgrade.zig. DESIGN → Gear Upgrading.
    upgrade_model: types.UpgradeModel,
    /// The tips (data/tips.txt), one self-owned prose string each - see
    /// loaders.loadTips.
    tips: []const []const u8,

    // Unified file I/O (read-only content via the embedded map + player
    // overrides; writable artifacts via the persistent dir). Session-resident,
    // like settings - never deep-copied into snapshots, never touched by
    // replay. See DESIGN → File System & IO and file_source.zig.
    file_source: *const FileSource,

    // The general I/O handle (clocks, etc.) - a sibling to `file_source`,
    // NOT nested inside it, because `std.Io` is broader than file reading/
    // writing. Callers that need the clock (e.g. formatSessionTimestamp)
    // read this directly instead of reaching through the file abstraction.
    // A cheap vtable-handle copy of the same `std.Io` that `file_source`
    // also holds.
    io: std.Io,

    // The initial game state at launch - ultimate fallback for replay.
    initial_state: GameState,
    initial_arena: std.heap.ArenaAllocator, // owns all memory referenced by initial_state

    // Complete event history since game launch.
    // Any game state can be reconstructed by replaying events from initial_state.
    event_history: std.ArrayList(Event),

    // Reconstruction cache: the bytes read by each reconstruction-read event
    // (start_level / start_hub / start_mission / load_save), keyed by the
    // event index under handling. Live reads cache their bytes here (in
    // history_arena); replay serves them back from the cache so the bytes a
    // reconstruction-read event applies are a pure function of its position
    // in history - fully deterministic regardless of later file changes
    // (e.g. editor saves overwrite a mission's files mid-session). Entries
    // are appended in monotonic event-index order; trimmed on branch
    // (discardFutureTimeline). See DESIGN → File System & IO → Reconstruction cache and the
    // readReconstructionFile helper below. Not serialized (within-session
    // only).
    reconstruction_cache: std.ArrayList(ReconstructionCacheEntry) = .empty,

    // Ring buffer of checkpoints at major game transitions (entering a level/hub).
    // Replay starts from the nearest checkpoint before the target, keeping
    // replay chains short even late in a session.
    checkpoints: [checkpoint_count]?SavedState,
    checkpoint_ring_index: u32, // next slot to write in ring buffer

    // Ring buffer of snapshots around the current position, for fast undo/redo
    // without replaying. Only taken when the event stack is empty
    // (i.e. waiting for player input).
    snapshots: [snapshot_count * 2]?SavedState,
    snapshot_ring_index: u32, // next slot to write in ring buffer

    // Event indices where the event stack was empty (waiting for player input).
    // These are the only points that undo/redo will stop at.
    idle_points: std.ArrayList(u32),

    // Which idle point we're currently at. Points into idle_points.
    current_idle_index: u32,

    // Current position in the event history.
    current_event_index: u32,

    // The base allocator (gpa) backing every arena. Stored so the history
    // methods don't have to thread it through on every call.
    backing_allocator: std.mem.Allocator,

    // Durable arena for the append-only session log (event_history + idle_points
    // backing, plus deep-copied event payloads). Event payload slices are the
    // replay source of truth, so they must outlive current_arena resets - hence
    // a separate arena from current_state's. Grows unbounded with the session
    // (accepted; see DESIGN → Memory & Budget); never reset.
    history_arena: std.heap.ArenaAllocator,

    // The live game state - what update() works on and view() renders.
    current_state: GameState,
    current_arena: std.heap.ArenaAllocator, // owns all memory referenced by current_state

    // True while replaying events to reconstruct a past state (undo/redo).
    // Event handlers must run pure state transforms unconditionally, but gate
    // observable side effects (file writes, downloads, audio, dialogs) on
    // !replaying so scrubbing history doesn't re-fire them. Reconstruction
    // reads (level/hub/save config) still run - the rebuilt state depends on
    // them. See processEvent handlers.
    replaying: bool = false,

    // Set by a reconstruction-read handler (start_level / start_mission /
    // start_hub / load_save / open_editor) when its config read or parse
    // fails during LIVE play. The drain loop checks this after each
    // processEvent; when set, it reverts to the last idle-point snapshot,
    // trims the failed transaction's recorded events, and surfaces the
    // error via session.pending_error. Distinct from pending_error (which
    // is the user-facing message and can be set advisorially by key
    // validation without triggering a revert). A handler failure during
    // replay panics instead (fail-fast - unexpected; in-session replay has
    // cached bytes). See DESIGN → Error Handling → three contexts.
    load_error: bool = false,

    // True only during lazy-disk cross-session reconstruction
    // (reconstructFromEventLog with .lazy_disk - the revalidate path): the
    // validation replay deliberately carries no embedded cache, so on a
    // reconstruction-cache miss, readReconstructionFile falls back to
    // file_source and caches the result (establishing the cache
    // retroactively) instead of panicking - the mission's CURRENT files
    // are the intended content there, hash-gated upstream. Session-log
    // bundles (.authoritative - the cache pre-populated from the bundle
    // via loadReconstructionCache) and in-session replay never set this:
    // their caches cover every read, so a miss is a bug - fail fast
    // rather than silently fall back to disk.
    reconstruction_disk_fallback: bool = false,

    // Replay-verification CHECKING mode (the revalidate path - see
    // `rejectReplay`). False (normal replay/undo/redo/cross-session
    // reconstruction): verification failures fail fast via @panic - a
    // diverging replay is an integrity violation. True: the first failure
    // is recorded on `replay_rejection` and the replay loop aborts - the
    // same failure is a benign "run no longer matches the content"
    // report. Only set by `reconstructFromEventLogChecking`.
    replay_checking: bool = false,

    /// First verification failure of a checking-mode replay (null until
    /// one fires; first wins - later rejections are ignored). The message
    /// is backing-allocator-owned: valid until the history's allocator
    /// deinits (checking mode runs on short-lived scratch histories).
    replay_rejection: ?ReplayRejection = null,

    /// Static-data + optional args for `init`, so a NEW history-resident
    /// config field defaults here instead of mechanically editing every
    /// call site (the options-struct settle - the init-ripple item in
    /// TODO → Tech Debt). Required: the loaded settings, the weapon-type
    /// skill mapping, the file source + io. Defaulted: everything whose
    /// empty shape is inert (no themes, empty salvage splits, no tips,
    /// the zero upgrade model).
    pub const InitOptions = struct {
        settings: Settings,
        weapon_type_definitions: *const [weapon_type_count]WeaponTypeDefinition,
        file_source: *const FileSource,
        io: std.Io,
        color_theme_definitions: ColorThemeDefinitions = default_color_theme_definitions,
        salvage_definitions: SalvageDefinitions = default_salvage_definitions,
        tips: []const []const u8 = &.{},
        upgrade_model: types.UpgradeModel = .{},
    };

    pub fn init(
        allocator: std.mem.Allocator,
        initial_state: GameState,
        options: InitOptions,
    ) GameStateHistory {
        var history = GameStateHistory{
            .settings = options.settings,
            .weapon_type_definitions = options.weapon_type_definitions,
            .color_theme_definitions = options.color_theme_definitions,
            .salvage_definitions = options.salvage_definitions,
            .upgrade_model = options.upgrade_model,
            .tips = options.tips,
            .file_source = options.file_source,
            .io = options.io,
            .backing_allocator = allocator,
            .history_arena = std.heap.ArenaAllocator.init(allocator),
            .initial_state = undefined,
            .initial_arena = std.heap.ArenaAllocator.init(allocator),
            .event_history = .empty,
            .checkpoints = @splat(null),
            .checkpoint_ring_index = 0,
            .snapshots = @splat(null),
            .snapshot_ring_index = 0,
            .idle_points = .empty,
            .current_idle_index = 0,
            .current_event_index = 0,
            .current_state = undefined,
            .current_arena = std.heap.ArenaAllocator.init(allocator),
            .replaying = false,
        };
        // The starting state is DEEP-COPIED into initial_arena (the
        // arena's own ownership claim - designed, never wired until now):
        // the caller's fixture stays pristine, so two histories built
        // from one starting state stay isolated. A borrowed state used to
        // leak the first history's in-place entity mutations into the
        // second's initial state (observed as a false replay divergence
        // while authoring the skip_move_to_skill regression test; the
        // round-trip tests dodged it by convergent mutation). Both
        // fields alias the ONE owned copy - the existing initial<->
        // current aliasing semantics, preserved on owned memory.
        history.initial_state = deepCopy(GameState, initial_state, history.initial_arena.allocator());
        history.current_state = history.initial_state;
        return history;
    }

    /// Free everything the history owns: the session-owned config values
    /// (settings bindings, theme gradients, salvage splits - all backing-
    /// allocator allocations, independent of the startup config bytes they
    /// were parsed from, so they are freed here BEFORE `freeSessionSetup`
    /// frees the tracked startup bytes + sections), SessionState's backing-
    /// owned lists + scan entries, the snapshot/checkpoint/initial arenas,
    /// and the two arenas (event_history + idle_points + the
    /// reconstruction cache + pending_error all live in history_arena;
    /// current_state in current_arena - one deinit each covers them).
    /// The FileSource + IO are NOT freed (owned by the platform driver,
    /// shared across re-boots). The web re-boot's prerequisite (a mid-frame
    /// swap would be a use-after-free - run at the frame boundary); native
    /// never tears down (process lifetime). Test/scratch histories that
    /// live in a throwaway arena skip deinit (the arena reclaims).
    pub fn deinit(self: *GameStateHistory) void {
        const allocator = self.backing_allocator;

        // Session-owned config values.
        loaders.freeSettings(self.settings, allocator);
        if (self.color_theme_definitions.gradients.len > 0) {
            allocator.free(self.color_theme_definitions.gradients);
        }
        for (self.salvage_definitions.weapon) |definition| {
            if (definition.splits.len > 0) allocator.free(definition.splits);
        }
        if (self.salvage_definitions.amulet.splits.len > 0) allocator.free(self.salvage_definitions.amulet.splits);
        if (self.salvage_definitions.coat.splits.len > 0) allocator.free(self.salvage_definitions.coat.splits);
        if (self.salvage_definitions.gloves.splits.len > 0) allocator.free(self.salvage_definitions.gloves.splits);
        if (self.salvage_definitions.pants.splits.len > 0) allocator.free(self.salvage_definitions.pants.splits);
        if (self.salvage_definitions.boots.splits.len > 0) allocator.free(self.salvage_definitions.boots.splits);
        if (self.salvage_definitions.skill_tome.splits.len > 0) allocator.free(self.salvage_definitions.skill_tome.splits);
        loaders.freeTips(self.tips, allocator);

        // SessionState's backing-owned lists + scan entries.
        self.session.pending_sounds.deinit(allocator);
        self.session.pending_clipboard_text.deinit(allocator);
        self.session.pending_anims.deinit(allocator);
        self.session.active_anims.deinit(allocator);
        self.session.editor_tile_drag_visited.deinit(allocator);
        file_source_mod.freeSaveFiles(allocator, self.session.save_files);
        file_source_mod.freeMissions(allocator, self.session.local_missions);
        file_source_mod.freeMissions(allocator, self.session.editor_official_missions);
        file_source_mod.freeCampaigns(allocator, self.session.campaign_browser_local);
        file_source_mod.freeCampaigns(allocator, self.session.campaign_browser_official);
        if (self.session.viewed_campaign) |viewed| {
            loaders.freeCampaign(viewed, allocator);
        }
        for (self.session.editor_mission_sprites) |sprite| {
            allocator.free(sprite.file_name);
            allocator.free(sprite.stored_id);
        }
        if (self.session.editor_mission_sprites.len > 0) {
            allocator.free(self.session.editor_mission_sprites);
        }
        if (self.session.editor_decoration_registry.len > 0) {
            freeEditorDecorationRegistry(self.session.editor_decoration_registry, allocator);
        }
        if (self.session.editor_saved_mission) |saved| {
            allocator.free(saved.uuid);
            allocator.free(saved.dir_path);
        }
        if (self.session.pending_validation_replay) |bytes| {
            allocator.free(bytes);
        }

        // The arenas: snapshots + checkpoints + the initial-state copy each
        // own one; then the two big ones. Everything else the history
        // references lives in one of these.
        for (&self.snapshots) |*slot| {
            if (slot.*) |*saved| saved.arena.deinit();
        }
        for (&self.checkpoints) |*slot| {
            if (slot.*) |*saved| saved.arena.deinit();
        }
        self.initial_arena.deinit();
        self.current_arena.deinit();
        self.history_arena.deinit();
    }

    /// Record a live (non-replay) event into the history log. If the player has
    /// undone and is now taking a new action, the previously-recorded events
    /// ahead of the current position are a stale branch: discard them before
    /// appending, so the new action continues a fresh timeline from here.
    /// Only call while !replaying (replay must not create events).
    pub fn recordEvent(
        self: *GameStateHistory,
        event: Event,
    ) void {
        if (self.current_event_index < self.event_history.items.len) {
            self.discardFutureTimeline();
        }
        // Deep-copy into the durable history arena: the event's payload slices
        // may point into current_arena, which is reset on the next
        // reconstruction; the recorded copy must stand on its own.
        const arena = self.history_arena.allocator();
        const durable_event = deepCopy(Event, event, arena);
        self.event_history.append(arena, durable_event) catch @panic("failed to append event");

        // The record-time legality trap (dev builds only, live sessions
        // only): run the replay-side player-action legality check at
        // RECORD time, so a live-pushed action the log cannot reconstruct
        // traps HERE - with the crash-dump bundle capturing the live
        // state - instead of silently poisoning the log for the next
        // replay. This is the instrument that caught the undo-mangle
        // poison at the moment it recorded (DONE.md, "the undo-mangle
        // root cause"); the crash turns the worst failure mode (silent
        // poisoning) into the best (instant, actionable, bundled). Dev
        // builds first: promote to release after a false-positive-free
        // stretch (TODO tracks it). Tests are excluded by design - the
        // harness pushes actions against synthetic fixtures (force-opened
        // surfaces, hand-built states) that legality correctly rejects;
        // the legality CORE (validatePlayerAction) is fully suite-covered.
        if (build_info.dev_mode and !@import("builtin").is_test) switch (event) {
            .player_input_event => self.validatePlayerAction(event),
            else => {},
        };
    }

    /// Read a file for a reconstruction-read event handler (start_level /
    /// start_hub / start_mission / load_save). Live: reads via file_source
    /// and caches the bytes in history_arena, keyed by the event index
    /// under handling, and PROPAGATES a read error (a missing/unreadable
    /// file is recoverable per DESIGN → Error Handling → context 2 - the
    /// caller turns it into `failReconstructionRead` + revert, not a crash).
    /// Replay: returns the cached bytes. This makes replay fully
    /// deterministic regardless of later file changes (e.g. editor saves
    /// overwrite a mission's files mid-session) - the bytes a
    /// reconstruction-read event reads are a pure function of its position
    /// in history. Call this INSTEAD of file_source.readFile from any event
    /// handler whose read result becomes part of the reconstructed state.
    ///
    /// Cache-miss during replay is a bug (live always populates before
    /// replay can reach the same index; a session-log bundle pre-populates
    /// the cache via loadReconstructionCache), so we fail fast with a
    /// descriptive panic rather than silently falling back to disk (which
    /// would reintroduce divergence, just quieter). The only legitimate
    /// miss is lazy-disk reconstruction (.lazy_disk - the revalidate
    /// path), which reads the current files and caches retroactively; a
    /// read failure THERE is genuinely unrecoverable (the log references
    /// files that no longer exist) and panics.
    pub fn readReconstructionFile(
        self: *GameStateHistory,
        path: []const u8,
    ) ![]const u8 {
        // processEvent increments current_event_index BEFORE dispatching the
        // handler, so the event under handling is at current_event_index - 1.
        // This is identical in live and replay (same increment, same dispatch).
        const event_index = self.current_event_index - 1;
        if (self.replaying) {
            // Binary search by event_index to the first entry for this event,
            // then linear-scan within the event for a matching path (a single
            // handler may read several files; the per-event count is small).
            const items = self.reconstruction_cache.items;
            var lo: usize = 0;
            var hi: usize = items.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (items[mid].event_index < event_index) lo = mid + 1 else hi = mid;
            }
            var index = lo;
            while (index < items.len and items[index].event_index == event_index) : (index += 1) {
                if (std.mem.eql(u8, items[index].path, path)) return items[index].bytes;
            }
            // Miss. In-session replay (replayTo) never misses - live play
            // cached before replay could reach this index - and a
            // session-log bundle pre-populated the cache from its
            // embedded copies, so a miss there means a broken or
            // hand-edited bundle: fail fast. Lazy-disk reconstruction
            // (.lazy_disk - the revalidate path) starts with an empty
            // cache BY DESIGN: fall back to file_source and cache the
            // result (establishing the cache retroactively).
            if (!self.reconstruction_disk_fallback) {
                @panic("reconstruction cache miss: no cached bytes for this event+path (a live read did not cache, or the replayed session-log bundle is missing its cache entry - broken or hand-edited bundle)");
            }
            const arena = self.history_arena.allocator();
            const durable_path = arena.dupe(u8, path) catch @panic("failed to dupe reconstruction cache path");
            // A read failure here (the referenced file no longer exists)
            // is the caller's call: the live handler surfaces the
            // recoverable popup (failReconstructionRead), the checking
            // replay (revalidate) converts it to a rejection - never a
            // crash over a mission the user renamed out from under the
            // artifact (the recorded paths ride the artifact's
            // creation-time dirs - see rebaseRecordedMissionPaths).
            const bytes = self.file_source.readFile(arena, path) catch
                return error.ReconstructionFileUnreadable;
            self.reconstruction_cache.append(arena, .{
                .event_index = event_index,
                .path = durable_path,
                .bytes = bytes,
            }) catch @panic("failed to append reconstruction cache entry");
            return bytes;
        }
        const arena = self.history_arena.allocator();
        const durable_path = arena.dupe(u8, path) catch @panic("failed to dupe reconstruction cache path");
        const bytes = self.file_source.readFile(arena, path) catch |err| {
            // Recoverable on the live path (DESIGN → Error Handling →
            // context 2): propagate so the caller's catch turns a
            // missing/unreadable file into a popup + revert, not a crash.
            // The dupe above leaked a few bytes into history_arena on a
            // failed read - accepted (history_arena is unbounded, same
            // tradeoff as event_history; not worth a two-phase alloc).
            return err;
        };
        self.reconstruction_cache.append(arena, .{
            .event_index = event_index,
            .path = durable_path,
            .bytes = bytes,
        }) catch @panic("failed to append reconstruction cache entry");
        return bytes;
    }

    /// Read one campaign's IDENTITY (start hub + uuid) from its
    /// campaign.txt through the reconstruction cache - the map-acting
    /// legality read for cross-campaign validation (a never-entered
    /// campaign has no discovered group, so its start hub is only
    /// knowable from the file; the cache keeps the check
    /// replay-deterministic). Returns false when the campaign.txt is
    /// unreadable or unparseable (the caller fails closed). Parses in a
    /// throwaway arena; writes `start_hub` + `campaign_uuid` outputs
    /// (history-arena-duped when present, left untouched when absent).
    fn readCampaignIdentity(
        self: *const GameStateHistory,
        campaign_dir: []const u8,
        hub_uuid: []const u8,
        start_hub: *?[]const u8,
        campaign_uuid: *[]const u8,
    ) bool {
        _ = hub_uuid;
        var path_buf: [256]u8 = undefined;
        const campaign_path = std.fmt.bufPrint(
            &path_buf,
            "{s}/campaign.txt",
            .{campaign_dir},
        ) catch return false;

        // The cache discipline needs the mutable self the read takes -
        // cast away the const here (validatePlayerAction's call chain is
        // const-correct at the GameState level; the cache append is the
        // same one every reconstruction read does).
        const history: *GameStateHistory = @constCast(self);
        // VALIDATION CONTEXT (validatePlayerAction runs BEFORE the event
        // is seeded, so current_event_index names no dispatching event):
        // read the bytes directly (no cache append), then cache them ON
        // the event's own index so the replayed handler finds them - the
        // handler re-reads the same path through readReconstructionFile
        // and must hit the cache (its file may have changed by then; the
        // validation's answer must match the event's effect).
        const event_index = history.current_event_index;
        const arena = history.history_arena.allocator();
        const durable_path = arena.dupe(u8, campaign_path) catch
            @panic("failed to dupe campaign identity path");
        const bytes = history.file_source.readFile(arena, campaign_path) catch return false;
        history.reconstruction_cache.append(arena, .{
            .event_index = event_index,
            .path = durable_path,
            .bytes = bytes,
        }) catch @panic("failed to append campaign identity cache entry");

        var parse_arena = std.heap.ArenaAllocator.init(history.backing_allocator);
        defer parse_arena.deinit();
        const pa = parse_arena.allocator();
        const sections = parser.parseConfigFile(bytes, pa, &parser.campaign_sections) catch return false;
        const metadata = parser.findSection(sections, "Metadata") orelse return false;
        if (metadata.entry_groups.len == 0) return false;
        const pairs = metadata.entry_groups[0].pairs;
        if (parser.findValue(pairs, "start_hub")) |value| {
            start_hub.* = history.history_arena.allocator().dupe(u8, value) catch
                @panic("failed to dupe campaign start hub");
        }
        if (parser.findValue(pairs, "campaign_uuid")) |value| {
            campaign_uuid.* = history.history_arena.allocator().dupe(u8, value) catch
                @panic("failed to dupe campaign uuid");
        }
        return true;
    }

    /// Absence-tolerant reconstruction read: same cache discipline as
    /// `readReconstructionFile`, but a live `FileNotFound` is an EXPECTED
    /// answer, not an error - it caches an empty-bytes "known absent"
    /// marker for the path and returns null, so replay re-derives the same
    /// absence even if the file appears on disk later (the listing
    /// alternative would re-list and drift). Replay serves real bytes or
    /// the marker (null); a genuine cache miss still panics (the
    /// fail-fast invariant - only a live read populates the cache). The
    /// empty marker rides the session-log bundle as an empty content file
    /// (hash-consistent). Used by the mission level-count probe - see
    /// handlers/shared.countMissionLevelsCached. Any error other than
    /// FileNotFound propagates (the recoverable-read convention).
    pub fn readReconstructionFileOptional(
        self: *GameStateHistory,
        path: []const u8,
    ) !?[]const u8 {
        const event_index = self.current_event_index - 1;
        if (self.replaying) {
            const items = self.reconstruction_cache.items;
            var lo: usize = 0;
            var hi: usize = items.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (items[mid].event_index < event_index) lo = mid + 1 else hi = mid;
            }
            var index = lo;
            while (index < items.len and items[index].event_index == event_index) : (index += 1) {
                if (std.mem.eql(u8, items[index].path, path)) {
                    // Empty bytes = the cached known-absent marker.
                    if (items[index].bytes.len == 0) return null;
                    return items[index].bytes;
                }
            }
            // Miss. Same rule as readReconstructionFile: in-session replay
            // + bundles never miss (the live run cached, the bundle
            // pre-populated); lazy-disk reconstruction (.lazy_disk - the
            // revalidate path) starts empty BY DESIGN and falls back to
            // file_source, caching the result (FileNotFound caches the
            // absent marker, same as the live path).
            if (!self.reconstruction_disk_fallback) {
                @panic("reconstruction cache miss on optional read: no cached bytes for this event+path (a live read did not cache, or the replayed session-log bundle is missing its cache entry - broken or hand-edited bundle)");
            }
        }
        const arena = self.history_arena.allocator();
        const durable_path = arena.dupe(u8, path) catch @panic("failed to dupe reconstruction cache path");
        const bytes = self.file_source.readFile(arena, path) catch |err| switch (err) {
            error.FileNotFound => &[_]u8{},
            else => return err,
        };
        self.reconstruction_cache.append(arena, .{
            .event_index = event_index,
            .path = durable_path,
            .bytes = bytes,
        }) catch @panic("failed to append reconstruction cache entry");
        if (bytes.len == 0) return null;
        return bytes;
    }

    /// Drop the recorded timeline ahead of the current position - the stale
    /// future left behind when the player undoes and then acts. Trims the event
    /// log and idle points to the current position and frees any snapshots /
    /// checkpoints that captured the abandoned branch (those at a later event
    /// index; positions at or before the branch point are shared history).
    /// The shared timeline prune to the current position: log +
    /// idle_points + snapshots/checkpoints + reconstruction-cache entries
    /// past `current_event_index`. TWO callers: `recordEvent`'s
    /// undo-branch (a new action recorded after an undo discards the
    /// replaced timeline) and the load-error revert in main.zig's drain
    /// loop (the failed transaction's recorded events AND its
    /// mid-cascade reconstruction reads - a successful read before the
    /// failing one leaves a cache entry past the revert point, and the
    /// regrown log's replay would find the STALE bytes at that
    /// position). Both must trim through THIS one function: a hand-rolled
    /// log-only shrink leaves the other ledgers dangling at positions
    /// whose meaning changes when the log regrows.
    pub fn discardFutureTimeline(self: *GameStateHistory) void {
        self.event_history.shrinkRetainingCapacity(self.current_event_index);

        // current_event_index is an idle point (new events only start from
        // one), so idle_points[current_idle_index] == current_event_index;
        // keep up to and including it, drop the rest.
        self.idle_points.shrinkRetainingCapacity(self.current_idle_index + 1);

        for (&self.snapshots) |*slot| {
            if (slot.*) |*saved| {
                if (saved.event_index > self.current_event_index) {
                    saved.arena.deinit();
                    slot.* = null;
                }
            }
        }
        for (&self.checkpoints) |*slot| {
            if (slot.*) |*saved| {
                if (saved.event_index > self.current_event_index) {
                    saved.arena.deinit();
                    slot.* = null;
                }
            }
        }

        // Drop reconstruction-cache entries ahead of the branch. Entries are
        // appended in monotonic event-index order, so find the first with
        // event_index >= current_event_index and shrink to it. The bytes they
        // point at live in history_arena (never individually freed); trimming
        // the list is enough - they're reclaimed only when history_arena is
        // torn down at process exit.
        var cache_keep: usize = self.reconstruction_cache.items.len;
        while (cache_keep > 0 and
            self.reconstruction_cache.items[cache_keep - 1].event_index >= self.current_event_index)
        {
            cache_keep -= 1;
        }
        self.reconstruction_cache.shrinkRetainingCapacity(cache_keep);
    }

    /// Save a snapshot at the current position (call when event stack is empty).
    /// Also records this as an idle point for undo/redo.
    fn takeSnapshot(
        self: *GameStateHistory,
    ) void {
        // Record this event index as an undo/redo stop (durable session log).
        self.idle_points.append(self.history_arena.allocator(), self.current_event_index) catch @panic("failed to append idle point");
        self.current_idle_index = @intCast(self.idle_points.items.len - 1);

        // Find the ring buffer slot to use
        const slot = self.snapshot_ring_index % (snapshot_count * 2);

        // Free the old snapshot's arena if one exists in this slot
        if (self.snapshots[slot]) |*old| {
            old.arena.deinit();
        }

        // Create a new arena and copy the current state into it
        self.snapshots[slot] = .{
            .state = undefined,
            .event_index = self.current_event_index,
            .arena = std.heap.ArenaAllocator.init(self.backing_allocator),
        };
        self.snapshots[slot].?.state = deepCopy(GameState, self.current_state, self.snapshots[slot].?.arena.allocator());

        self.snapshot_ring_index += 1;
    }

    /// Save a checkpoint at the current position (call on major game transitions).
    pub fn setCheckpoint(
        self: *GameStateHistory,
    ) void {
        const slot = self.checkpoint_ring_index % checkpoint_count;

        // Free the old checkpoint's arena if one exists in this slot
        if (self.checkpoints[slot]) |*old| {
            old.arena.deinit();
        }

        // Create a new arena and copy the current state into it
        self.checkpoints[slot] = .{
            .state = undefined,
            .event_index = self.current_event_index,
            .arena = std.heap.ArenaAllocator.init(self.backing_allocator),
        };
        self.checkpoints[slot].?.state = deepCopy(GameState, self.current_state, self.checkpoints[slot].?.arena.allocator());

        self.checkpoint_ring_index += 1;
    }

    /// Record an idle point: the live loop's stack-empty bookkeeping. Bundles
    /// snapshot + arena compaction so the live loop and reconstruction share
    /// one action (detection of the idle boundary differs - the live loop
    /// watches the real stack drain; reconstruction tracks virtual stack
    /// depth over the recorded stream). Call only when the event stack is
    /// empty (live) or the virtual depth has hit 0 (reconstruction).
    pub fn recordIdlePoint(
        self: *GameStateHistory,
    ) void {
        self.takeSnapshot();
        self.compactCurrentArena();
    }

    /// Record an idle point when an event boundary just completed, shared by
    /// `frame()`'s drain loop and idle branch so the detection condition lives
    /// in one place. `events_processed` is the caller's signal that `update()`
    /// actually ran events this tick (drain loop: `had_events`; idle branch:
    /// `current_event_index` advanced). The recording fires only when events
    /// ran, the stack is now empty, and the current position isn't ALREADY an
    /// idle point - that last check excludes undo/redo, which are anytime
    /// actions handled inside `update()` and land on an existing idle point
    /// (recording a duplicate there would corrupt the timeline and make
    /// undo/redo cycle between adjacent states). Reconstruction does not call
    /// this - it records idle points from virtual stack depth in
    /// `replayToWithIdleTracking`.
    pub fn maybeRecordIdlePoint(
        self: *GameStateHistory,
        events_processed: bool,
    ) void {
        if (events_processed and
            self.current_state.event_stack.len == 0 and
            // "Not already an idle point" - excludes undo/redo, which land
            // on an existing idle point (recording a duplicate would corrupt
            // the timeline). Only meaningful when idle_points is non-empty;
            // when empty (the very first idle point at startup) the position
            // can't already be indexed, so record. takeSnapshot appends before
            // indexing, so the empty case never reached this read before.
            (self.idle_points.items.len == 0 or
                self.idle_points.items[self.current_idle_index] != self.current_event_index))
        {
            self.recordIdlePoint();
        }
    }

    /// Compact current_state into a fresh arena, reclaiming the per-turn churn
    /// (abandoned event-stack reallocations, rebuilt slices, exited levels/hubs)
    /// that accumulated in current_arena since the last reset. Call at idle
    /// points (stack empty) during live play only - replay manages current_arena
    /// itself. Without this, current_arena grows unbounded across a long forward
    /// session (it is otherwise only reset on undo/redo reconstruction).
    fn compactCurrentArena(self: *GameStateHistory) void {
        var fresh = std.heap.ArenaAllocator.init(self.backing_allocator);
        const rebuilt = deepCopy(GameState, self.current_state, fresh.allocator());
        self.current_arena.deinit();
        self.current_arena = fresh;
        self.current_state = rebuilt;
    }

    /// Find a saved state in a buffer that exactly matches the given event index.
    fn findExact(
        buffer: []const ?SavedState,
        target_event_index: u32,
    ) ?*const SavedState {
        for (buffer) |*slot| {
            if (slot.*) |*saved| {
                if (saved.event_index == target_event_index) {
                    return saved;
                }
            }
        }
        return null;
    }

    /// Find the nearest saved state at or before the target event index.
    /// Searches both checkpoints and snapshots, returns whichever is closest.
    fn findNearestBefore(
        self: *const GameStateHistory,
        target_event_index: u32,
    ) ?*const SavedState {
        var best: ?*const SavedState = null;

        const buffers = [_][]const ?SavedState{
            &self.checkpoints,
            &self.snapshots,
        };

        for (buffers) |buffer| {
            for (buffer) |*slot| {
                if (slot.*) |*saved| {
                    if (saved.event_index <= target_event_index) {
                        if (best) |best_saved| {
                            if (saved.event_index > best_saved.event_index) {
                                best = saved;
                            }
                        } else {
                            best = saved;
                        }
                    }
                }
            }
        }

        return best;
    }

    /// Format an Event's full discriminator ("meta_event.start_level" etc.) into
    /// `buf` for use in replay-mismatch panic messages. The slice is borrowed
    /// from the caller's buffer, valid as long as `buf` lives (i.e. within the
    /// panic-building scope).
    fn eventName(buf: []u8, event: Event) []const u8 {
        return switch (event) {
            .meta_event => |m| std.fmt.bufPrint(buf, "meta_event.{s}", .{@tagName(m)}) catch "meta_event.?",
            .super_event => |m| std.fmt.bufPrint(buf, "super_event.{s}", .{@tagName(m)}) catch "super_event.?",
            .editor_event => |m| std.fmt.bufPrint(buf, "editor_event.{s}", .{@tagName(m)}) catch "editor_event.?",
            .campaign_editor_event => |m| std.fmt.bufPrint(buf, "campaign_editor_event.{s}", .{@tagName(m)}) catch "campaign_editor_event.?",
            .hub_editor_event => |m| std.fmt.bufPrint(buf, "hub_editor_event.{s}", .{@tagName(m)}) catch "hub_editor_event.?",
            .player_event => |m| std.fmt.bufPrint(buf, "player_event.{s}", .{@tagName(m)}) catch "player_event.?",
            .player_input_event => |m| std.fmt.bufPrint(buf, "player_input_event.{s}", .{@tagName(m)}) catch "player_input_event.?",
            .level_event => |m| std.fmt.bufPrint(buf, "level_event.{s}", .{@tagName(m)}) catch "level_event.?",
            .sub_level_event => |m| std.fmt.bufPrint(buf, "sub_level_event.{s}", .{@tagName(m)}) catch "sub_level_event.?",
            .replay_viewer_event => |m| std.fmt.bufPrint(buf, "replay_viewer_event.{s}", .{@tagName(m)}) catch "replay_viewer_event.?",
        };
    }

    /// Record (checking mode) or raise (normal mode) a replay-verification
    /// failure. Normal mode: fail-fast @panic - a diverging replay is an
    /// integrity violation (see DESIGN → Determinism & Tiebreaking →
    /// Replay VERIFICATION). Checking mode (`replay_checking` - the
    /// revalidate path): record the FIRST failure on `replay_rejection`
    /// and return, so the replay loop aborts without crashing; the same
    /// failure is a benign "run no longer matches the content" report.
    /// Every converted validation site calls this instead of @panic -
    /// including the handler-side reconstruction-read failure
    /// (`shared.failReconstructionRead`), which is why this is pub.
    pub fn rejectReplay(self: *GameStateHistory, message: []const u8) void {
        if (!self.replay_checking) @panic(message);
        if (self.replay_rejection == null) {
            const owned = self.backing_allocator.dupe(u8, message) catch
                @panic("failed to record a replay rejection");
            self.replay_rejection = .{
                .event_index = self.current_event_index,
                .message = owned,
            };
        }
    }

    /// A replay-validation rejection that names the action it rejected.
    /// Every SHARED validator takes the acting event's tag (`@tagName(pi)`
    /// at the dispatch arm) so a grouped body keeps its per-event
    /// identity - the failure question's identity half; a family name is
    /// the fallback only when the body genuinely cannot know who it is.
    /// See DESIGN → Architecture, "Grouping is an equivalence claim".
    fn rejectReplayAction(
        self: *GameStateHistory,
        action_name: []const u8,
        context: []const u8,
    ) void {
        var buffer: [160]u8 = undefined;
        const message = std.fmt.bufPrint(
            &buffer,
            "replay validation: {s} {s}",
            .{ action_name, context },
        ) catch "replay validation: unnamed action (message formatting overflowed)";
        self.rejectReplay(message);
    }

    /// Verify that the event about to be dispatched (the stack top) matches
    /// the recorded event at `recorded_index`. Called before each
    /// `apply_event` during the natural-stack replay loops (`replayTo` /
    /// `replayToWithIdleTracking`), for handler-pushed children AND seeded
    /// top-level events. For top-level events (just seeded from the
    /// recording) the check is trivially true; for handler-pushed children
    /// it is the real verification - a handler that pushes a different child
    /// than the original session did panics here. A divergence means the
    /// engine's (state, event) → (state', children) transform is not a pure
    /// function of its inputs (a nondeterminism bug), so we fail fast.
    /// Runs for ALL replay origins including cross-session
    /// (`reconstructFromEventLog`); see DESIGN → Determinism & Tiebreaking →
    /// Replay VERIFICATION.
    fn verifyReplayMatch(
        self: *GameStateHistory,
        expected: Event,
        recorded_index: u32,
    ) void {
        const recorded = self.event_history.items[recorded_index];
        if (!deepEqual(Event, expected, recorded)) {
            var exp_buf: [128]u8 = undefined;
            var act_buf: [128]u8 = undefined;
            const exp_name = eventName(&exp_buf, recorded);
            const act_name = eventName(&act_buf, expected);
            const field_hint = firstDiffField(Event, expected, recorded) orelse "";
            var msg_buf: [512]u8 = undefined;
            const msg = std.fmt.bufPrint(
                &msg_buf,
                "replay mismatch at recorded event {d}: handler would run {s}, but recorded history has {s} (first differing field: \"{s}\")",
                .{ recorded_index, act_name, exp_name, field_hint },
            ) catch "replay mismatch: handler-pushed event does not match recorded history";
            self.rejectReplay(msg);
            return;
        }
    }

    /// The structural replay whitelist: is `event` a kind of event a player
    /// can push at an idle point at all? This is the OUTER replay-anti-cheat
    /// gate - `verifyReplayMatch` only checks structural equality (trivially
    /// true for top-level seeded events), so without this a hand-crafted log
    /// could seed any handler-internal machinery event (`attack`, `turn_end`,
    /// `end_level`, `start_mission`, ...) at an idle point and the handlers
    /// would execute it. Fail-closed: only explicitly whitelisted events
    /// return true; every other variant hits `else => false`. New player-
    /// pushable events must be added here AND have a corresponding input-
    /// handler push site. `player_skip_level` is additionally gated on
    /// `build_info.dev_mode` (dev-only build). See DESIGN → Determinism &
    /// Tiebreaking → Replay PLAYER-ACTION LEGALITY.
    fn isPlayerAction(self: *GameStateHistory, event: Event) bool {
        _ = self;
        // The type IS the whitelist: only `PlayerInputEvent` variants are
        // player-pushable. `player_skip_level` is additionally dev-gated.
        // See DESIGN → Determinism & Tiebreaking → Replay PLAYER-ACTION LEGALITY.
        if (event == .player_input_event) {
            if (event.player_input_event == .player_skip_level) {
                return build_info.dev_mode;
            }
            return true;
        }
        return false;
    }

    /// Validate that a top-level player-action event was LEGAL at the point
    /// it was recorded - i.e. the player could actually have done what the
    /// replay claims. This is the replay anti-cheat seam: `verifyReplayMatch`
    /// only checks structural equality (the handler would run the same
    /// event the recording has), and for TOP-LEVEL events that check is
    /// trivially true because the replay loop seeds them from the recording.
    /// So a hand-crafted replay can inject `player_use_skill{skill_not_owned}`
    /// or `player_move_action{tile_20_squares_away}` and the handlers would
    /// execute it (they trust their inputs; the live input path is the only
    /// gate, and replay bypasses it). This method closes that gap.
    ///
    /// Called in `replayTo` / `replayToWithIdleTracking` right BEFORE seeding
    /// a top-level event from the recording (the one site where the recording
    /// becomes authoritative). Handler-pushed children are never seeded, so
    /// they never reach here (their legality is enforced by the parent
    /// handler's own logic, and `verifyReplayMatch` checks their structure).
    ///
    /// Fail-fast `@panic` (malicious replay = reject); server-side leaderboard
    /// validation reuses this hard gate. See DESIGN → Determinism &
    /// Tiebreaking → Replay VERIFICATION.
    /// Structural legality shared by the inspector's entity-edit commits
    /// (scalars + equipped-slot items): the editor screen with an editor
    /// present, and the target's palette index in range (a recorded commit
    /// always has a live target - a stale focus records nothing at the
    /// would-change gate). Item VALUES are unrestricted (stats are clamped
    /// at the UI; a crafted out-of-range value is a harmless gameplay
    /// Shared legality check for the metadata sidebar's level-indexed
    /// commits: the editor screen, an editor present, and the level index
    /// in range (the live path addresses the active tab).
    /// The campaign-editor player actions' shared legality: the
    /// campaign-editor screen + a live editor + (when a hub rides the
    /// payload) a handle that resolves. The live paths resolve targets
    /// from state; an unresolvable handle is a crafted log.
    /// The mission-targeted campaign-editor actions' legality (the hub
    /// twin of validateCampaignEditorAction): the screen + editor + a
    /// mission handle that resolves.
    fn validateCampaignMissionAction(
        self: *GameStateHistory,
        action_name: []const u8,
        mission_handle: u32,
    ) void {
        if (self.current_state.screen != .campaign_editor) {
            self.rejectReplayAction(action_name, "outside campaign editor screen");
            return;
        }
        const campaign_editor = self.current_state.campaign_editor orelse {
            self.rejectReplayAction(action_name, "with no campaign editor");
            return;
        };
        for (campaign_editor.missions) |mission| {
            if (mission.handle == mission_handle) return;
        }
        self.rejectReplayAction(action_name, "mission handle does not resolve");
    }

    /// Structural legality for the hub-name commit: legal on EITHER
    /// campaign screen (the campaign map's hub inspector + the hub
    /// editor drill-in's metadata sidebar edit the same field through the
    /// same event) - the campaign editor present + the handle resolving.
    fn validateCampaignHubNameAction(
        self: *GameStateHistory,
        action_name: []const u8,
        hub_handle: u32,
    ) void {
        if (self.current_state.screen != .campaign_editor and self.current_state.screen != .hub_editor) {
            self.rejectReplayAction(action_name, "outside a campaign screen");
            return;
        }
        const campaign_editor = self.current_state.campaign_editor orelse {
            self.rejectReplayAction(action_name, "with no campaign editor");
            return;
        };
        for (campaign_editor.hubs) |hub| {
            if (hub.handle == hub_handle) return;
        }
        self.rejectReplayAction(action_name, "target handle does not resolve");
    }

    fn validateCampaignEditorAction(
        self: *GameStateHistory,
        action_name: []const u8,
        hub_handle: ?u32,
    ) void {
        if (self.current_state.screen != .campaign_editor) {
            self.rejectReplayAction(action_name, "outside campaign editor screen");
            return;
        }
        const campaign_editor = self.current_state.campaign_editor orelse {
            self.rejectReplayAction(action_name, "with no campaign editor");
            return;
        };
        const handle = hub_handle orelse return;
        for (campaign_editor.hubs) |hub| {
            if (hub.handle == handle) return;
        }
        self.rejectReplayAction(action_name, "hub handle does not resolve");
    }

    /// Structural legality for the hub editor drill-in's orchestrators:
    /// the hub_editor screen + the drill-in state + its target handle
    /// resolving in the live authored graph (the validateCampaignEditorAction
    /// mirror).
    fn validateHubEditorAction(
        self: *GameStateHistory,
        action_name: []const u8,
    ) void {
        if (self.current_state.screen != .hub_editor) {
            self.rejectReplayAction(action_name, "outside hub editor screen");
            return;
        }
        const hub_editor = self.current_state.hub_editor orelse {
            self.rejectReplayAction(action_name, "with no drill-in state");
            return;
        };
        const campaign_editor = self.current_state.campaign_editor orelse {
            self.rejectReplayAction(action_name, "with no campaign editor");
            return;
        };
        for (campaign_editor.hubs) |hub| {
            if (hub.handle == hub_editor.hub) return;
        }
        self.rejectReplayAction(action_name, "target hub handle does not resolve");
    }

    fn validateEditorLevelMetadataCommit(
        self: *GameStateHistory,
        action_name: []const u8,
        level_index: u32,
    ) void {
        if (self.current_state.screen != .editor) {
            self.rejectReplayAction(action_name, "outside editor screen");
            return;
        }
        const editor = self.current_state.editor orelse {
            self.rejectReplayAction(action_name, "with no editor");
            return;
        };
        if (level_index >= editor.levels.len) {
            self.rejectReplayAction(action_name, "level index out of range");
            return;
        }
    }

    /// Structural legality shared by the inspector's entity-edit commits
    /// (scalars + equipped-slot items): the editor screen with an editor
    /// present, and the target's palette index in range (a recorded commit
    /// always has a live target - a stale focus records nothing at the
    /// would-change gate). Item VALUES are unrestricted (stats are clamped
    /// at the UI; a crafted out-of-range value is a harmless gameplay
    /// number, same class as an unbalanced base stat).
    fn validateInspectorEntityEdit(
        self: *GameStateHistory,
        action_name: []const u8,
        target: types.EntityEditTarget,
    ) void {
        if (self.current_state.screen != .editor) {
            self.rejectReplayAction(action_name, "outside editor screen");
            return;
        }
        const editor = self.current_state.editor orelse {
            self.rejectReplayAction(action_name, "with no editor");
            return;
        };
        switch (target) {
            .entity_type => |type_id| {
                if (type_id >= editor.entity_types.len) {
                    self.rejectReplayAction(action_name, "type id out of range");
                    return;
                }
            },
            .player_def => {},
        }
    }

    /// Structural legality shared by the decoration inspector commits:
    /// editor screen + editor present + decoration type id in range. The
    /// def commit's payload values are unrestricted at this seam (an empty
    /// footprint is defensively ignored by the handler, the
    /// editor_set_tool posture - the live path can't produce one).
    fn validateInspectorDecorationEdit(
        self: *GameStateHistory,
        action_name: []const u8,
        type_id: u32,
    ) void {
        if (self.current_state.screen != .editor) {
            self.rejectReplayAction(action_name, "outside editor screen");
            return;
        }
        const editor = self.current_state.editor orelse {
            self.rejectReplayAction(action_name, "with no editor");
            return;
        };
        if (type_id >= editor.decoration_types.len) {
            self.rejectReplayAction(action_name, "type id out of range");
            return;
        }
    }

    /// Structural legality for the decoration-type commits shared by BOTH
    /// editor surfaces (the inspector reuse): the mission editor's palette
    /// via validateInspectorDecorationEdit; the hub editor drill-in's
    /// campaign palette (the drill-in structural checks + the campaign
    /// decoration-type bound). Used only by the two surface-polymorphic
    /// commits; the mission-only decoration events (def / footprint /
    /// layers) keep validateInspectorDecorationEdit.
    fn validateDecorationTypeCommit(
        self: *GameStateHistory,
        action_name: []const u8,
        type_id: u32,
    ) void {
        if (self.current_state.screen != .hub_editor) {
            self.validateInspectorDecorationEdit(action_name, type_id);
            return;
        }
        self.validateHubEditorAction(action_name);
        // A reject inside validateHubEditorAction already invalidated the
        // replay; the bound below still guards the unwrap.
        const campaign_editor = self.current_state.campaign_editor orelse return;
        if (type_id >= campaign_editor.decoration_types.len) {
            self.rejectReplayAction(action_name, "type id out of range");
            return;
        }
    }

    fn validateInspectorItemEdit(
        self: *GameStateHistory,
        action_name: []const u8,
        type_id: u32,
    ) void {
        if (self.current_state.screen != .editor) {
            self.rejectReplayAction(action_name, "outside editor screen");
            return;
        }
        const editor = self.current_state.editor orelse {
            self.rejectReplayAction(action_name, "with no editor");
            return;
        };
        if (type_id >= editor.item_types.len) {
            self.rejectReplayAction(action_name, "type id out of range");
            return;
        }
    }

    /// Structural legality shared by the inventory-slot commits: the
    /// editor screen with an editor present + the slot index inside
    /// `inventory_slot_count`.
    fn validateInspectorInventoryEdit(
        self: *GameStateHistory,
        action_name: []const u8,
        index: u32,
    ) void {
        if (self.current_state.screen != .editor) {
            self.rejectReplayAction(action_name, "outside editor screen");
            return;
        }
        if (self.current_state.editor == null) {
            self.rejectReplayAction(action_name, "with no editor");
            return;
        }
        if (index >= types.inventory_slot_count) {
            self.rejectReplayAction(action_name, "slot index out of range");
            return;
        }
    }

    /// Structural legality shared by the entity LAYER commits: the entity
    /// scalar checks + the player target rejected (the player loadout has
    /// no layers) + the layer index in range for remove/set (null = add).
    fn validateInspectorEntityLayerEdit(
        self: *GameStateHistory,
        action_name: []const u8,
        target: types.EntityEditTarget,
        layer_index: ?u32,
    ) void {
        self.validateInspectorEntityEdit(action_name, target);
        const editor = self.current_state.editor.?;
        switch (target) {
            .entity_type => |type_id| {
                const template = editor.entity_types[type_id].template;
                if (layer_index) |index| {
                    if (index >= template.layers.len) {
                        self.rejectReplayAction(action_name, "layer index out of range");
                        return;
                    }
                }
            },
            // The player loadout has no layers - the live path never
            // targets it (the Layers section is enemy content only).
            .player_def => {
                self.rejectReplayAction(action_name, "on the player loadout");
                return;
            },
        }
    }

    /// Structural legality shared by the decoration LAYER commits: the
    /// decoration scalar checks + the load-time invariant (a layer's pixel
    /// dims must equal the base's - add/set only; remove carries no layer)
    /// + the layer index in range for remove/set (null = add).
    fn validateInspectorDecorationLayerEdit(
        self: *GameStateHistory,
        action_name: []const u8,
        type_id: u32,
        pixel_dims: ?types.Vector2,
        layer_index: ?u32,
    ) void {
        self.validateInspectorDecorationEdit(action_name, type_id);
        const editor = self.current_state.editor.?;
        const definition = editor.decoration_types[type_id];
        if (pixel_dims) |dims| {
            if (dims.x != definition.pixel_dims.x or
                dims.y != definition.pixel_dims.y)
            {
                self.rejectReplayAction(action_name, "dims differ from the base");
                return;
            }
        }
        if (layer_index) |index| {
            if (index >= definition.layers.len) {
                self.rejectReplayAction(action_name, "layer index out of range");
                return;
            }
        }
    }

    /// Validate that a top-level player-action event was LEGAL at the point
    /// it was recorded - i.e. the player could actually have done what the
    /// replay claims. This is the replay anti-cheat seam: `verifyReplayMatch`
    /// only checks structural equality (the handler would run the same
    /// event the recording has), and for TOP-LEVEL events that check is
    /// trivially true because the replay loop seeds them from the recording.
    /// So a hand-crafted replay can inject `player_use_skill{skill_not_owned}`
    /// or `player_move_action{tile_20_squares_away}` and the handlers would
    /// execute it (they trust their inputs; the live input path is the only
    /// gate, and replay bypasses it). This method closes that gap.
    ///
    /// Called in `replayTo` / `replayToWithIdleTracking` right BEFORE seeding
    /// a top-level event from the recording (the one site where the recording
    /// becomes authoritative). Handler-pushed children are never seeded, so
    /// they never reach here (their legality is enforced by the parent
    /// handler's own logic, and `verifyReplayMatch` checks their structure).
    ///
    /// Fail-fast `@panic` for now (malicious replay = reject). A future
    /// viewer-facing load may soften this to a popup; server-side leaderboard
    /// validation keeps it hard. See DESIGN → Determinism →
    /// Replay PLAYER-ACTION LEGALITY.
    fn validatePlayerAction(self: *GameStateHistory, event: Event) void {
        switch (event) {
            .player_input_event => |pi| {
                // Surface-supply gate, hoisted: a click/drag orchestrator
                // is only legal while the panel that renders its trigger
                // is open - the legality mirror of the live pointer gate (a
                // slot only renders inside its open panel). The per-family
                // mapping lives in `actionTriggerSurfaceOpen` (the bool
                // core, tested directly - the no-expectPanics convention).
                // See DESIGN → Determinism → Replay PLAYER-ACTION LEGALITY.
                if (!actionTriggerSurfaceOpen(&self.current_state, pi)) {
                    self.rejectReplayAction(@tagName(pi), "without its trigger panel open");
                    return;
                }
                switch (pi) {
                    // Exit/skip orchestrators: screen-context legality.
                    .player_skip_level,
                    .player_exit_mission,
                    => {
                        if (self.current_state.screen != .level) {
                            self.rejectReplayAction(@tagName(pi), "outside level screen");
                            return;
                        }
                    },
                    // Live: the restart button exists only over the level
                    // screen. A cross-session validation replay may seed
                    // the restart CLICK as its slice's first event (the
                    // final attempt's slice starts at the initiating player
                    // action - the extractor backs up from the
                    // start_validation boundary), so a no-run state is also
                    // legal - the player_start_validation bar's rationale:
                    // the click carries its resolved mission_path (the
                    // resolved-payload rule), and the mission files are read
                    // in the handler (missing/unreadable - the recoverable
                    // path).
                    .player_restart_mission => {
                        if (self.current_state.screen != .level and
                            (self.current_state.level != null or self.current_state.mission != null))
                        {
                            self.rejectReplay("replay validation: player_restart_mission outside level screen with a run active");
                            return;
                        }
                    },
                    .player_exit_to_menu => {
                        // Every screen whose options menu offers Exit to
                        // Main Menu (the menu hides it on main_menu only -
                        // options_menu.zig). The hub editor drill-in joined
                        // the family after the list was written; the
                        // record-time trap caught the omission live (a
                        // legal exit crashed dev builds - the validator is
                        // the stale side, the handler arm is complete).
                        if (self.current_state.screen != .level and self.current_state.screen != .hub and
                            self.current_state.screen != .editor and self.current_state.screen != .campaign_editor and
                            self.current_state.screen != .hub_editor)
                        {
                            self.rejectReplay("replay validation: player_exit_to_menu from a screen without the exit path");
                            return;
                        }
                    },
                    // World-map acting (hub travel + mission entry): the
                    // map must be open, the screen must be level/hub (the
                    // map toggle's screens), and the acting target must be
                    // discovered-or-start (backtrack-only travel; an edge
                    // is clickable exactly when its start hub is - see
                    // mapHubActingLegal + DESIGN → Campaigns & the
                    // Campaign Editor → Discovery + travel).
                    .player_travel_to_hub => |travel| {
                        if (!self.current_state.ui_surfaces.isSurfaceOpen(.world_map)) {
                            self.rejectReplay("replay validation: map travel without the world map open");
                            return;
                        }
                        if (self.current_state.screen != .level and self.current_state.screen != .hub) {
                            self.rejectReplay("replay validation: map travel outside level/hub screen");
                            return;
                        }
                        if (!self.mapHubActingLegal(travel.campaign_dir, travel.hub_uuid)) {
                            self.rejectReplay("replay validation: map travel to an undiscovered hub");
                            return;
                        }
                    },
                    .player_start_mission_from_map => |entry| {
                        if (!self.current_state.ui_surfaces.isSurfaceOpen(.world_map)) {
                            self.rejectReplay("replay validation: map mission entry without the world map open");
                            return;
                        }
                        if (self.current_state.screen != .level and self.current_state.screen != .hub) {
                            self.rejectReplay("replay validation: map mission entry outside level/hub screen");
                            return;
                        }
                        if (!self.mapHubActingLegal(entry.campaign_dir, entry.start_hub_id)) {
                            self.rejectReplay("replay validation: map mission entry from an undiscovered hub");
                            return;
                        }
                    },
                    // Dream-guide mission entry (a row click in the
                    // custom-missions panel): the panel must be open on
                    // the hub screen - its only live open path (the
                    // open_editor convention: no file existence check,
                    // replay re-reads the mission files; a broken
                    // mission is the recoverable reconstruction-read
                    // failure at start_mission).
                    .player_start_custom_mission => {
                        if (!self.current_state.ui_surfaces.isSurfaceOpen(.custom_missions)) {
                            self.rejectReplay("replay validation: custom mission entry without the panel open");
                            return;
                        }
                        if (self.current_state.screen != .hub) {
                            self.rejectReplay("replay validation: custom mission entry outside the hub screen");
                            return;
                        }
                    },
                    // Editor Test button: only from the editor's edit mode -
                    // the button exists only there, so anything else in a
                    // crafted log is rejected.
                    .player_start_playtest => {
                        if (self.current_state.screen != .editor) {
                            self.rejectReplay("replay validation: editor playtest start outside editor screen");
                            return;
                        }
                        const editor = self.current_state.editor orelse {
                            self.rejectReplay("replay validation: editor playtest start with no editor");
                            return;
                        };
                        if (editor.mode != .edit) {
                            self.rejectReplay("replay validation: editor playtest start outside edit mode");
                            return;
                        }
                    },
                    // Validate: file-based (the handler needs no editor), so
                    // the legality bar is just "no run active" - which a
                    // fresh state satisfies, letting a cross-session
                    // validation replay seed this as its first event (see
                    // DESIGN → Custom Missions & Online Services → Validation
                    // replay). The mission files themselves are read in the
                    // handler (missing/unreadable → the recoverable-read
                    // path).
                    .player_start_validation => {
                        if (self.current_state.level != null or self.current_state.mission != null) {
                            self.rejectReplay("replay validation: player_start_validation with an active level/mission");
                            return;
                        }
                    },
                    // Revalidate: the options-menu button exists only on the
                    // editor screen with an editor present; the handler owns
                    // the rest (the replay file exists, the uuid identity
                    // gate, the checking replay). File-based like validate -
                    // no run-active check needed for a cross-session log.
                    .player_revalidate_mission => {
                        if (self.current_state.screen != .editor) {
                            self.rejectReplay("replay validation: player_revalidate_mission outside editor screen");
                            return;
                        }
                        if (self.current_state.editor == null) {
                            self.rejectReplay("replay validation: player_revalidate_mission with no editor");
                            return;
                        }
                    },
                    .player_set_editor_level => |set| {
                        if (self.current_state.screen != .editor) {
                            self.rejectReplay("replay validation: player_set_editor_level outside editor screen");
                            return;
                        }
                        const editor = self.current_state.editor orelse {
                            self.rejectReplay("replay validation: player_set_editor_level with no editor");
                            return;
                        };
                        if (set.level_index >= editor.levels.len) {
                            self.rejectReplay("replay validation: player_set_editor_level index out of range");
                            return;
                        }
                    },
                    // Structural legality: screen + editor + the tool's palette
                    // index in range (the live path gates on the rendered palette
                    // cells; a hand-crafted log could name a nonexistent type).
                    .player_set_editor_tool => |set| {
                        if (self.current_state.screen != .editor) {
                            self.rejectReplay("replay validation: player_set_editor_tool outside editor screen");
                            return;
                        }
                        const editor = self.current_state.editor orelse {
                            self.rejectReplay("replay validation: player_set_editor_tool with no editor");
                            return;
                        };
                        const tool_valid = switch (set.tool) {
                            .select, .tile => true,
                            .entity_type => |type_id| type_id < editor.entity_types.len,
                            .decoration_type => |type_id| type_id < editor.decoration_types.len,
                            .item_type => |type_id| type_id < editor.item_types.len,
                        };
                        if (!tool_valid) {
                            self.rejectReplay("replay validation: player_set_editor_tool type id out of range");
                            return;
                        }
                    },
                    // Structural legality: the editor screen with an editor
                    // present (the live path is the editor's top-left toggle
                    // button; no other screen renders it).
                    .player_toggle_editor_inspector => {
                        if (self.current_state.screen != .editor) {
                            self.rejectReplay("replay validation: player_toggle_editor_inspector outside editor screen");
                            return;
                        }
                        if (self.current_state.editor == null) {
                            self.rejectReplay("replay validation: player_toggle_editor_inspector with no editor");
                            return;
                        }
                    },
                    // Structural legality: same shape - the live path is a
                    // palette group's "+" cell (the editor's bottom bar).
                    .player_add_editor_entity_type,
                    .player_add_editor_decoration_type,
                    .player_add_editor_item_type,
                    => {
                        if (self.current_state.screen != .editor) {
                            self.rejectReplayAction(@tagName(pi), "outside editor screen");
                            return;
                        }
                        if (self.current_state.editor == null) {
                            self.rejectReplayAction(@tagName(pi), "with no editor");
                            return;
                        }
                    },
                    // Structural legality: same shape - the live path is the
                    // top-bar add-level "+".
                    .player_add_editor_level => {
                        if (self.current_state.screen != .editor) {
                            self.rejectReplay("replay validation: player_add_editor_level outside editor screen");
                            return;
                        }
                        if (self.current_state.editor == null) {
                            self.rejectReplay("replay validation: player_add_editor_level with no editor");
                            return;
                        }
                    },
                    // Structural legality: same shape - the live path is a level
                    // tab's × button. The index must be in range AND the
                    // mission must keep ≥1 level (the handler enforces both as
                    // its documented invariant; this is the gate that keeps
                    // crafted logs away from those panics).
                    .player_delete_editor_level => |delete| {
                        if (self.current_state.screen != .editor) {
                            self.rejectReplay("replay validation: player_delete_editor_level outside editor screen");
                            return;
                        }
                        const editor = self.current_state.editor orelse {
                            self.rejectReplay("replay validation: player_delete_editor_level with no editor");
                            return;
                        };
                        if (editor.levels.len <= 1) {
                            self.rejectReplay("replay validation: player_delete_editor_level with a single-level mission");
                            return;
                        }
                        if (delete.level_index >= editor.levels.len) {
                            self.rejectReplay("replay validation: player_delete_editor_level level index out of range");
                            return;
                        }
                    },
                    // Structural legality: the live path is a palette tool cell's
                    // delete button. The type id must be in range for its kind
                    // (the editor_set_tool range-check posture; the handler
                    // ignores out-of-range defensively).
                    .player_delete_editor_type => |delete| {
                        if (self.current_state.screen != .editor) {
                            self.rejectReplay("replay validation: player_delete_editor_type outside editor screen");
                            return;
                        }
                        const editor = self.current_state.editor orelse {
                            self.rejectReplay("replay validation: player_delete_editor_type with no editor");
                            return;
                        };
                        const type_valid = switch (delete.type_kind) {
                            .entity => delete.type_id < editor.entity_types.len,
                            .decoration => delete.type_id < editor.decoration_types.len,
                            .item => delete.type_id < editor.item_types.len,
                        };
                        if (!type_valid) {
                            self.rejectReplay("replay validation: player_delete_editor_type type id out of range");
                            return;
                        }
                    },
                    // Structural legality: same shape - the live path is the
                    // editor's top-right toggle button.
                    .player_toggle_editor_metadata_sidebar => {
                        if (self.current_state.screen != .editor) {
                            self.rejectReplay("replay validation: player_toggle_editor_metadata_sidebar outside editor screen");
                            return;
                        }
                        if (self.current_state.editor == null) {
                            self.rejectReplay("replay validation: player_toggle_editor_metadata_sidebar with no editor");
                            return;
                        }
                    },
                    // Structural legality: a surface toggle is legal only on
                    // the screens that surface exists on (mirrors the live
                    // gates: the in_game arms run at level/hub, the modal
                    // buttons render in their contexts, escape works everywhere).
                    .player_toggle_ui_surface => |toggle| {
                        if (!surfaceToggleLegal(self, self.current_state.screen, toggle.surface)) {
                            var buf: [128]u8 = undefined;
                            const msg = std.fmt.bufPrint(
                                &buf,
                                "replay validation: player_toggle_ui_surface .{s} outside its screens",
                                .{@tagName(toggle.surface)},
                            ) catch "replay validation: player_toggle_ui_surface outside its screens";
                            self.rejectReplay(msg);
                            return;
                        }
                    },
                    // Structural legality: right-click inspect is level-only (the
                    // gesture's scope - hubs are excluded by design) and the
                    // target index must name a live entity.
                    .player_inspect_entity => |inspect| {
                        if (self.current_state.screen != .level) {
                            self.rejectReplay("replay validation: player_inspect_entity outside level screen");
                            return;
                        }
                        if (inspect.entity_index) |index| {
                            const level = self.current_state.level orelse return;
                            if (index >= level.entities.len) {
                                self.rejectReplay("replay validation: player_inspect_entity index out of range");
                                return;
                            }
                        }
                    },
                    // Structural legality: same shape as the inspector toggle -
                    // the live path is the picker's own open buttons, with the
                    // target's bounds validated here (type ids / level indices
                    // / layer indices in range against the palette).
                    .player_open_editor_picker => |open| {
                        if (self.current_state.screen != .editor) {
                            self.rejectReplay("replay validation: player_open_editor_picker outside editor screen");
                            return;
                        }
                        const editor = self.current_state.editor orelse {
                            self.rejectReplay("replay validation: player_open_editor_picker with no editor");
                            return;
                        };
                        const target_legal = switch (open.target) {
                            .utility_skill_slot => |slot_index| slot_index < types.utility_skill_count,
                            .entity_sprite, .decoration_sprite => true,
                            // A layer index is bounds-checked downstream - the
                            // pick/commit handlers guard against
                            // `template.layers.len` (a stale index no-ops).
                            .entity_layer, .decoration_layer => true,
                            .decoration_footprint => |type_id| type_id < editor.decoration_types.len,
                            .level_gradient => |gradient| gradient.level_index < editor.levels.len,
                            // The hub drill-in's target can never ride the
                            // mission editor's picker (a crafted log) - the
                            // pick arms no-op on the kind gate.
                            .hub_gradient => false,
                        };
                        if (!target_legal) {
                            self.rejectReplay("replay validation: player_open_editor_picker target out of range");
                            return;
                        }
                    },
                    .player_close_editor_picker => {
                        if (self.current_state.screen != .editor) {
                            self.rejectReplay("replay validation: player_close_editor_picker outside editor screen");
                            return;
                        }
                        if (self.current_state.editor == null) {
                            self.rejectReplay("replay validation: player_close_editor_picker with no editor");
                            return;
                        }
                    },
                    // Structural legality: same shape as the inspector toggle -
                    // the live path is the player inspector's Import buttons
                    // (the session data / autosave, the default save, and the
                    // max-player loadout). One prong per variant with exact
                    // literals (the landed shape); the shared-body arms
                    // elsewhere keep their identity by passing @tagName(pi)
                    // into the validator - both name the ACTUAL event, so a
                    // crafted-log debug is never pointed at a neighboring
                    // event (see DESIGN → Architecture, "Grouping is an
                    // equivalence claim").
                    .player_import_editor_player => {
                        if (self.current_state.screen != .editor) {
                            self.rejectReplay("replay validation: player_import_editor_player outside editor screen");
                            return;
                        }
                        if (self.current_state.editor == null) {
                            self.rejectReplay("replay validation: player_import_editor_player with no editor");
                            return;
                        }
                    },
                    .player_import_editor_new_player => {
                        if (self.current_state.screen != .editor) {
                            self.rejectReplay("replay validation: player_import_editor_new_player outside editor screen");
                            return;
                        }
                        if (self.current_state.editor == null) {
                            self.rejectReplay("replay validation: player_import_editor_new_player with no editor");
                            return;
                        }
                    },
                    .player_import_editor_max_player => {
                        if (self.current_state.screen != .editor) {
                            self.rejectReplay("replay validation: player_import_editor_max_player outside editor screen");
                            return;
                        }
                        if (self.current_state.editor == null) {
                            self.rejectReplay("replay validation: player_import_editor_max_player with no editor");
                            return;
                        }
                    },
                    // Settings-sidebar commits. The mission-name commit needs
                    // only the editor context; the level-indexed commits bound
                    // the level index (the live path addresses the active tab;
                    // a crafted log could name any level - the bound still
                    // holds because the sidebar only ever renders real tabs).
                    .player_set_editor_mission_name => {
                        if (self.current_state.screen != .editor) {
                            self.rejectReplay("replay validation: player_set_editor_mission_name outside editor screen");
                            return;
                        }
                        if (self.current_state.editor == null) {
                            self.rejectReplay("replay validation: player_set_editor_mission_name with no editor");
                            return;
                        }
                    },
                    .player_set_editor_level_name => |set| self.validateEditorLevelMetadataCommit(@tagName(pi), set.level_index),
                    // The campaign editor's name-field commits: the
                    // campaign-editor screen + editor + (hub arm) a hub
                    // handle that resolves. The hub-NAME commit is legal on
                    // both campaign screens (the drill-in's sidebar edits
                    // it too).
                    .player_set_campaign_hub_name => |set| {
                        self.validateCampaignHubNameAction(@tagName(pi), set.hub);
                    },
                    .player_set_campaign_tool,
                    .player_set_campaign_name,
                    => self.validateCampaignEditorAction(@tagName(pi), null),
                    // The hub editor drill-in's orchestrators: structural
                    // legality only (the handlers no-op defensively; the
                    // positions/types are unrestricted - occupant no-op
                    // clicks are legal in a recorded session).
                    .player_set_hub_tool,
                    .player_toggle_hub_inspector,
                    .player_toggle_hub_metadata_sidebar,
                    .player_paint_hub_tile,
                    .player_place_hub_npc,
                    .player_place_hub_decoration,
                    .player_add_hub_decoration_type,
                    .player_delete_hub_decoration_type,
                    .player_set_hub_decoration_def,
                    .player_set_hub_gradient,
                    .player_open_hub_picker,
                    .player_close_hub_picker,
                    .player_place_hub_exit_marker,
                    .player_toggle_hub_selection,
                    .player_replace_hub_selection,
                    .player_select_hub_region,
                    .player_select_hub_all,
                    .player_delete_hub_selection,
                    .player_clear_hub_selection,
                    .player_move_hub_selection,
                    .player_delete_hub_at,
                    => self.validateHubEditorAction(@tagName(pi)),
                    .player_select_campaign_hub => |set| {
                        if (set.hub) |hub| self.validateCampaignEditorAction(@tagName(pi), hub);
                    },
                    .player_place_campaign_hub => self.validateCampaignEditorAction(@tagName(pi), null),
                    .player_move_campaign_hub => |set| self.validateCampaignEditorAction(@tagName(pi), set.hub),
                    .player_set_campaign_start_hub => |set| self.validateCampaignEditorAction(@tagName(pi), set.hub),
                    .player_delete_campaign_hub => |set| self.validateCampaignEditorAction(@tagName(pi), set.hub),
                    .player_open_campaign_picker,
                    .player_close_campaign_picker,
                    .player_toggle_campaign_inspector,
                    .player_toggle_campaign_metadata_sidebar,
                    => self.validateCampaignEditorAction(@tagName(pi), null),
                    .player_select_campaign_mission => |set| self.validateCampaignMissionAction(@tagName(pi), set.mission),
                    // The place gesture's two ends must both resolve as
                    // hubs (the live path resolves them from clicks on hub
                    // buttons; a crafted log could name anything).
                    .player_place_campaign_mission => |set| {
                        self.validateCampaignEditorAction(@tagName(pi), set.start);
                        self.validateCampaignEditorAction(@tagName(pi), set.destination);
                    },
                    .player_set_campaign_mission_name => |set| self.validateCampaignMissionAction(@tagName(pi), set.mission),
                    .player_set_campaign_mission_direction => |set| self.validateCampaignMissionAction(@tagName(pi), set.mission),
                    .player_reattach_campaign_mission => |set| {
                        self.validateCampaignMissionAction(@tagName(pi), set.mission);
                        self.validateCampaignEditorAction(@tagName(pi), set.hub);
                    },
                    .player_delete_campaign_mission => |set| self.validateCampaignMissionAction(@tagName(pi), set.mission),
                    .player_import_campaign_mission => self.validateCampaignEditorAction(@tagName(pi), null),
                    .player_set_campaign_background => |set| {
                        self.validateCampaignEditorAction(@tagName(pi), null);
                        // An empty stem (the None pick) is legal - it clears
                        // the background.
                        if (set.stem.len == 0) return;
                        // A picked stem must be in the campaign's scanned
                        // list OR be the current stem (the official
                        // campaign's embedded background is offered even
                        // though the persistent scan can't see it).
                        const editor = self.current_state.campaign_editor orelse return; // the shared validation already rejected
                        if (std.mem.eql(u8, editor.background_stem, set.stem)) return;
                        for (self.session.campaign_background_stems) |stem| {
                            if (std.mem.eql(u8, stem, set.stem)) return;
                        }
                        self.rejectReplay("replay validation: player_set_campaign_background stem not in the campaign's background list");
                    },
                    .player_set_editor_level_color_wheel => |set| self.validateEditorLevelMetadataCommit(@tagName(pi), set.level_index),
                    .player_set_editor_level_enemy_gradient => |set| self.validateEditorLevelMetadataCommit(@tagName(pi), set.level_index),
                    .player_set_editor_level_player_gradient => |set| self.validateEditorLevelMetadataCommit(@tagName(pi), set.level_index),
                    // Structural legality: the editor screen + editor + the
                    // target's palette index in range (the live path resolves
                    // the target from the focused field; a stale focus - its
                    // type deleted mid-edit - commits nothing, so an out-of-
                    // range target here is a crafted log).
                    .player_set_editor_entity_name => |set| {
                        if (self.current_state.screen != .editor) {
                            self.rejectReplay("replay validation: player_set_editor_entity_name outside editor screen");
                            return;
                        }
                        const editor = self.current_state.editor orelse {
                            self.rejectReplay("replay validation: player_set_editor_entity_name with no editor");
                            return;
                        };
                        switch (set.target) {
                            .entity_type => |type_id| {
                                if (type_id >= editor.entity_types.len) {
                                    self.rejectReplay("replay validation: player_set_editor_entity_name type id out of range");
                                    return;
                                }
                            },
                            .player_def => {},
                        }
                    },
                    // Same structural legality as the name commit.
                    .player_set_editor_entity_sprite => |set| {
                        if (self.current_state.screen != .editor) {
                            self.rejectReplay("replay validation: player_set_editor_entity_sprite outside editor screen");
                            return;
                        }
                        const editor = self.current_state.editor orelse {
                            self.rejectReplay("replay validation: player_set_editor_entity_sprite with no editor");
                            return;
                        };
                        switch (set.target) {
                            .entity_type => |type_id| {
                                if (type_id >= editor.entity_types.len) {
                                    self.rejectReplay("replay validation: player_set_editor_entity_sprite type id out of range");
                                    return;
                                }
                            },
                            .player_def => {},
                        }
                    },
                    // The remaining inspector scalar commits share one structural
                    // legality (helper below): editor screen + editor + target
                    // index in range (values are unrestricted - base stats are
                    // unbounded by design, color_index is bounded by the swatch
                    // count at the UI, and a crafted out-of-range index is a
                    // harmless render-time clamp). Separate arms (not a
                    // multi-case capture): the payloads are distinct types.
                    .player_set_editor_entity_color_index => |set| self.validateInspectorEntityEdit(@tagName(pi), set.target),
                    .player_set_editor_entity_displays_weapons => |set| self.validateInspectorEntityEdit(@tagName(pi), set.target),
                    .player_set_editor_entity_keep_original_colors => |set| self.validateInspectorEntityEdit(@tagName(pi), set.target),
                    .player_set_editor_entity_max_health => |set| self.validateInspectorEntityEdit(@tagName(pi), set.target),
                    .player_set_editor_entity_defense => |set| self.validateInspectorEntityEdit(@tagName(pi), set.target),
                    .player_set_editor_entity_speed => |set| self.validateInspectorEntityEdit(@tagName(pi), set.target),
                    .player_set_editor_entity_aggro_range => |set| self.validateInspectorEntityEdit(@tagName(pi), set.target),
                    // Team: enemy-authorable only - the player_def target is
                    // rejected (the player's team is definitionally 0; a
                    // crafted log setting it would corrupt the win
                    // condition's team comparison).
                    .player_set_editor_entity_team => |set| {
                        self.validateInspectorEntityEdit(@tagName(pi), set.target);
                        if (set.target == .player_def) {
                            self.rejectReplay("replay validation: player_set_editor_entity_team on the player target");
                            return;
                        }
                    },
                    // The equipped-slot commit (one slot-parameterized event):
                    // same structural legality - target in range. The payload's
                    // kind/slot match + stat bounds are the handler's defensive
                    // posture (a mismatched payload is ignored, not rejected).
                    .player_set_editor_entity_gear => |set| self.validateInspectorEntityEdit(@tagName(pi), set.target),
                    .player_set_editor_entity_utility_skill => |set| {
                        self.validateInspectorEntityEdit(@tagName(pi), set.target);
                        if (set.slot_index >= types.utility_skill_count) {
                            self.rejectReplay("replay validation: player_set_editor_entity_utility_skill slot index out of range");
                            return;
                        }
                        if (set.value) |skill_id| {
                            if (!utility_skills.isUtilitySkill(skill_id)) {
                                self.rejectReplay("replay validation: player_set_editor_entity_utility_skill with a weapon skill");
                                return;
                            }
                        }
                    },
                    .player_set_editor_decoration_def => |set| self.validateInspectorDecorationEdit(@tagName(pi), set.type_id),
                    .player_set_editor_decoration_color_index => |set| self.validateDecorationTypeCommit(@tagName(pi), set.type_id),
                    .player_set_editor_decoration_keep_original_colors => |set| self.validateDecorationTypeCommit(@tagName(pi), set.type_id),
                    .player_set_editor_decoration_footprint => |set| self.validateInspectorDecorationEdit(@tagName(pi), set.type_id),
                    .player_set_editor_item_def => |set| self.validateInspectorItemEdit(@tagName(pi), set.type_id),
                    .player_set_editor_item_name => |set| self.validateInspectorItemEdit(@tagName(pi), set.type_id),
                    // Inventory-slot commits (the player loadout's Inventory
                    // section): same structural legality - the editor screen
                    // with an editor present + the slot index in range. The
                    // payload's stat bounds are the handler's clamp (same
                    // posture as the item palette arms above).
                    .player_add_editor_inventory_item => |set| self.validateInspectorInventoryEdit(@tagName(pi), set.index),
                    .player_delete_editor_inventory_item => |set| self.validateInspectorInventoryEdit(@tagName(pi), set.index),
                    .player_set_editor_inventory_item_def => |set| self.validateInspectorInventoryEdit(@tagName(pi), set.index),
                    .player_set_editor_inventory_item_name => |set| self.validateInspectorInventoryEdit(@tagName(pi), set.index),
                    .player_add_editor_entity_layer => |set| self.validateInspectorEntityLayerEdit(@tagName(pi), set.target, null),
                    .player_remove_editor_entity_layer => |set| self.validateInspectorEntityLayerEdit(@tagName(pi), set.target, set.layer_index),
                    .player_set_editor_entity_layer => |set| self.validateInspectorEntityLayerEdit(@tagName(pi), set.target, set.layer_index),
                    .player_add_editor_decoration_layer => |set| self.validateInspectorDecorationLayerEdit(@tagName(pi), set.type_id, set.pixel_dims, null),
                    .player_remove_editor_decoration_layer => |set| self.validateInspectorDecorationLayerEdit(@tagName(pi), set.type_id, null, set.layer_index),
                    .player_set_editor_decoration_layer => |set| self.validateInspectorDecorationLayerEdit(@tagName(pi), set.type_id, set.pixel_dims, set.layer_index),
                    // Structural legality: the paint checks + the select tool
                    // active (the live path only toggles from the select tool's
                    // viewport arm; the handler no-ops otherwise as the
                    // defensive path for machinery events). The position is
                    // unrestricted (empty-ground clicks are legal in a recorded
                    // session - they plan empty and record nothing, but a
                    // hand-crafted log may contain one).
                    .player_toggle_editor_selection => {
                        if (self.current_state.screen != .editor) {
                            self.rejectReplay("replay validation: player_toggle_editor_selection outside editor screen");
                            return;
                        }
                        const editor = self.current_state.editor orelse {
                            self.rejectReplay("replay validation: player_toggle_editor_selection with no editor");
                            return;
                        };
                        if (editor.levels.len == 0) {
                            self.rejectReplay("replay validation: player_toggle_editor_selection with no levels");
                            return;
                        }
                        if (editor.active_tool != .select) {
                            self.rejectReplay("replay validation: player_toggle_editor_selection without the select tool active");
                            return;
                        }
                    },
                    // Same structural legality as the toggle (the plain-click
                    // replace path).
                    .player_replace_editor_selection => {
                        if (self.current_state.screen != .editor) {
                            self.rejectReplay("replay validation: player_replace_editor_selection outside editor screen");
                            return;
                        }
                        const editor = self.current_state.editor orelse {
                            self.rejectReplay("replay validation: player_replace_editor_selection with no editor");
                            return;
                        };
                        if (editor.levels.len == 0) {
                            self.rejectReplay("replay validation: player_replace_editor_selection with no levels");
                            return;
                        }
                        if (editor.active_tool != .select) {
                            self.rejectReplay("replay validation: player_replace_editor_selection without the select tool active");
                            return;
                        }
                    },
                    // Same structural legality as the toggle (the marquee is the
                    // select tool's other gesture); the corner positions are
                    // unrestricted (an empty region is a legal no-op in a
                    // recorded session - it plans empty and records nothing, but
                    // a hand-crafted log may contain one).
                    .player_select_editor_region => {
                        if (self.current_state.screen != .editor) {
                            self.rejectReplay("replay validation: player_select_editor_region outside editor screen");
                            return;
                        }
                        const editor = self.current_state.editor orelse {
                            self.rejectReplay("replay validation: player_select_editor_region with no editor");
                            return;
                        };
                        if (editor.levels.len == 0) {
                            self.rejectReplay("replay validation: player_select_editor_region with no levels");
                            return;
                        }
                        if (editor.active_tool != .select) {
                            self.rejectReplay("replay validation: player_select_editor_region without the select tool active");
                            return;
                        }
                    },
                    // Tool-agnostic (a non-select active tool is legal: the
                    // action switches to select - see the handler). Same other
                    // structural legality as the region select (ctrl+A is its
                    // unbounded form).
                    .player_select_editor_all => {
                        if (self.current_state.screen != .editor) {
                            self.rejectReplay("replay validation: player_select_editor_all outside editor screen");
                            return;
                        }
                        const editor = self.current_state.editor orelse {
                            self.rejectReplay("replay validation: player_select_editor_all with no editor");
                            return;
                        };
                        if (editor.levels.len == 0) {
                            self.rejectReplay("replay validation: player_select_editor_all with no levels");
                            return;
                        }
                    },
                    // Same structural legality as the toggle + region (the
                    // selection only exists while the select tool is active).
                    .player_delete_editor_selection => {
                        if (self.current_state.screen != .editor) {
                            self.rejectReplay("replay validation: player_delete_editor_selection outside editor screen");
                            return;
                        }
                        const editor = self.current_state.editor orelse {
                            self.rejectReplay("replay validation: player_delete_editor_selection with no editor");
                            return;
                        };
                        if (editor.levels.len == 0) {
                            self.rejectReplay("replay validation: player_delete_editor_selection with no levels");
                            return;
                        }
                        if (editor.active_tool != .select) {
                            self.rejectReplay("replay validation: player_delete_editor_selection without the select tool active");
                            return;
                        }
                    },
                    // Structural legality: screen + editor (no levels check -
                    // clearing needs no level; a crafted event with an empty
                    // selection is an idempotent no-op in the handler).
                    .player_clear_editor_selection => {
                        if (self.current_state.screen != .editor) {
                            self.rejectReplay("replay validation: player_clear_editor_selection outside editor screen");
                            return;
                        }
                        if (self.current_state.editor == null) {
                            self.rejectReplay("replay validation: player_clear_editor_selection with no editor");
                            return;
                        }
                    },
                    // Same structural legality as the selection delete (the
                    // move reads the selection from state; the delta is
                    // unrestricted - a zero delta is a legal no-op in a
                    // recorded session, the live gesture never fires one).
                    .player_move_editor_selection => {
                        if (self.current_state.screen != .editor) {
                            self.rejectReplay("replay validation: player_move_editor_selection outside editor screen");
                            return;
                        }
                        const editor = self.current_state.editor orelse {
                            self.rejectReplay("replay validation: player_move_editor_selection with no editor");
                            return;
                        };
                        if (editor.levels.len == 0) {
                            self.rejectReplay("replay validation: player_move_editor_selection with no levels");
                            return;
                        }
                        if (editor.active_tool != .select) {
                            self.rejectReplay("replay validation: player_move_editor_selection without the select tool active");
                            return;
                        }
                    },
                    // Structural legality only: screen + editor + a level to
                    // paint on. The position is unrestricted (any tile
                    // coordinate is a legal paint target - the handler no-ops
                    // on an existing tile, and a recorded session may contain
                    // such no-op clicks), so there is no position check here.
                    .player_paint_editor_tile => {
                        if (self.current_state.screen != .editor) {
                            self.rejectReplay("replay validation: player_paint_editor_tile outside editor screen");
                            return;
                        }
                        const editor = self.current_state.editor orelse {
                            self.rejectReplay("replay validation: player_paint_editor_tile with no editor");
                            return;
                        };
                        if (editor.levels.len == 0) {
                            self.rejectReplay("replay validation: player_paint_editor_tile with no levels");
                            return;
                        }
                    },
                    // Structural legality: the paint checks + the entity type
                    // in palette range (an out-of-range type_id would create a
                    // placement the view can't resolve - the live path can't
                    // produce one, a hand-crafted log could). The position is
                    // unrestricted (occupant no-op clicks are legal in a
                    // recorded session).
                    .player_place_editor_entity => |place| {
                        if (self.current_state.screen != .editor) {
                            self.rejectReplay("replay validation: player_place_editor_entity outside editor screen");
                            return;
                        }
                        const editor = self.current_state.editor orelse {
                            self.rejectReplay("replay validation: player_place_editor_entity with no editor");
                            return;
                        };
                        if (editor.levels.len == 0) {
                            self.rejectReplay("replay validation: player_place_editor_entity with no levels");
                            return;
                        }
                        if (place.type_id >= editor.entity_types.len) {
                            self.rejectReplay("replay validation: player_place_editor_entity type id out of range");
                            return;
                        }
                    },
                    // Same shape as the entity placement: the paint checks +
                    // the decoration type in palette range. Position is
                    // unrestricted (occupant no-op clicks are legal in a
                    // recorded session).
                    .player_place_editor_decoration => |place| {
                        if (self.current_state.screen != .editor) {
                            self.rejectReplay("replay validation: player_place_editor_decoration outside editor screen");
                            return;
                        }
                        const editor = self.current_state.editor orelse {
                            self.rejectReplay("replay validation: player_place_editor_decoration with no editor");
                            return;
                        };
                        if (editor.levels.len == 0) {
                            self.rejectReplay("replay validation: player_place_editor_decoration with no levels");
                            return;
                        }
                        if (place.type_id >= editor.decoration_types.len) {
                            self.rejectReplay("replay validation: player_place_editor_decoration type id out of range");
                            return;
                        }
                    },
                    // Same shape: the paint checks + the item type in palette
                    // range. Position unrestricted (occupant no-op clicks are
                    // legal in a recorded session).
                    .player_place_editor_item => |place| {
                        if (self.current_state.screen != .editor) {
                            self.rejectReplay("replay validation: player_place_editor_item outside editor screen");
                            return;
                        }
                        const editor = self.current_state.editor orelse {
                            self.rejectReplay("replay validation: player_place_editor_item with no editor");
                            return;
                        };
                        if (editor.levels.len == 0) {
                            self.rejectReplay("replay validation: player_place_editor_item with no levels");
                            return;
                        }
                        if (place.type_id >= editor.item_types.len) {
                            self.rejectReplay("replay validation: player_place_editor_item type id out of range");
                            return;
                        }
                    },
                    // The right-click delete: screen + editor + a level. The
                    // position is unrestricted - every branch (including the
                    // no-op ones) is legal in a recorded session.
                    .player_delete_editor_at => {
                        if (self.current_state.screen != .editor) {
                            self.rejectReplay("replay validation: player_delete_editor_at outside editor screen");
                            return;
                        }
                        const editor = self.current_state.editor orelse {
                            self.rejectReplay("replay validation: player_delete_editor_at with no editor");
                            return;
                        };
                        if (editor.levels.len == 0) {
                            self.rejectReplay("replay validation: player_delete_editor_at with no levels");
                            return;
                        }
                    },
                    .player_replay_mission => {
                        if (self.current_state.last_completed_mission == null) {
                            self.rejectReplay("replay validation: player_replay_mission with no completed mission");
                            return;
                        }
                    },
                    .player_overwrite_clone => {
                        const info = self.current_state.last_completed_mission orelse {
                            self.rejectReplay("replay validation: player_overwrite_clone with no completed mission");
                            return;
                        };
                        if (!info.overwrite_offered) {
                            self.rejectReplay("replay validation: player_overwrite_clone when not offered");
                            return;
                        }
                    },
                    .player_continue => {
                        if (self.current_state.screen != .main_menu) {
                            self.rejectReplay("replay validation: player_continue outside main menu");
                            return;
                        }
                    },
                    .player_load_save => {
                        if (self.current_state.screen != .main_menu) {
                            self.rejectReplay("replay validation: player_load_save outside main menu");
                            return;
                        }
                    },
                    // Level combat actions: inner legality checks.
                    .player_move_action => |action| {
                        const level = self.current_state.level orelse return;
                        if (level.entities.len == 0) return;
                        const player = level.entities[0];
                        if (!self.isPlayerMoveLegal(level, player, action.destination)) {
                            var buf: [160]u8 = undefined;
                            const msg = std.fmt.bufPrint(
                                &buf,
                                "replay validation: player moved to ({d},{d}) which is not reachable from ({d},{d})",
                                .{ action.destination.x, action.destination.y, player.position.x, player.position.y },
                            ) catch "replay validation: player moved to an unreachable tile";
                            self.rejectReplay(msg);
                            return;
                        }
                    },
                    .player_use_skill => |use| {
                        const level = self.current_state.level orelse return;
                        if (level.entities.len == 0) return;
                        const player = level.entities[0];
                        self.validateSkillOnBarAndOffCooldown(player, use.skill_id);
                        self.validateSkillTarget(level, player, use.skill_id, use.target);
                    },
                    .player_skip_move_to_skill => |skip| {
                        const level = self.current_state.level orelse return;
                        if (level.entities.len == 0) return;
                        const player = level.entities[0];
                        self.validateSkillOnBarAndOffCooldown(player, skip.skill_id);
                        if (!skip.prepare) {
                            self.validateSkillTarget(level, player, skip.skill_id, skip.target);
                        }
                    },
                    .player_prepare_skill => |prepare| {
                        const level = self.current_state.level orelse return;
                        if (level.entities.len == 0) return;
                        const player = level.entities[0];
                        self.validateSkillOnBarAndOffCooldown(player, prepare.skill_id);
                    },
                    // No payload to validate.
                    .player_skip_move,
                    .player_skip_attack,
                    .player_cancel_skill,
                    .start_new_game,
                    .open_editor,
                    .open_campaign_editor,
                    .open_hub_editor,
                    .open_mission_editor,
                    .player_close_mission_editor,
                    .player_close_hub_editor,
                    .save_game,
                    .export_game,
                    .dismiss_mission_complete,
                    .swap_hands,
                    => {},
                    // Hub NPC interaction: the npc_index must address a
                    // live clickable NPC type on the hub screen
                    // (gear_upgrader, dream_guide - the types the click
                    // site fires).
                    .interact_with_npc => |interact| {
                        self.validateNpcInteraction(interact);
                    },
                    // Hub movement: the tile-membership + NPC-occupancy
                    // mirror of the live hub click gate (see
                    // isHubMoveLegal). Outside a hub the handler no-ops -
                    // nothing live can produce that shape, so reject.
                    .move_player => |move| {
                        const hub = self.current_state.hub orelse {
                            self.rejectReplay("replay validation: hub move_player outside a hub");
                            return;
                        };
                        if (!isHubMoveLegal(hub, move.destination)) {
                            var buf: [160]u8 = undefined;
                            const msg = std.fmt.bufPrint(
                                &buf,
                                "replay validation: hub move to ({d},{d}) which is not a walkable hub tile or is NPC-occupied",
                                .{ move.destination.x, move.destination.y },
                            ) catch "replay validation: hub move to a non-walkable or NPC-occupied tile";
                            self.rejectReplay(msg);
                            return;
                        }
                    },
                    // Inventory/gear/skill click + drag orchestrators: screen
                    // must be level/hub (panels only show there) and slot indices
                    // in range. The item-type → machinery resolution lives in the
                    // handler (deterministic from state), so no deeper check here.
                    .player_use_inventory_item => |use| {
                        self.validateInventoryScreenAndSlot(@tagName(pi), use.inventory_slot_index);
                    },
                    .player_salvage_inventory_item => |salvage| {
                        self.validateInventoryScreenAndSlot(@tagName(pi), salvage.inventory_slot_index);
                    },
                    .player_salvage_inventory_region => |region| {
                        self.validateInventoryScreenAndSlot(@tagName(pi), region.start_slot);
                        self.validateInventoryScreenAndSlot(@tagName(pi), region.end_slot);
                    },
                    .player_equip_to_gear => |equip| {
                        self.validateInventoryScreenAndSlot(@tagName(pi), equip.inventory_slot_index);
                    },
                    .player_upgrade_item => |purchase| {
                        self.validateUpgradeLegal(purchase);
                    },
                    .player_unequip_from_gear => |unequip| {
                        self.validateInventoryScreenAndSlot(@tagName(pi), unequip.inventory_slot_index);
                    },
                    .player_assign_utility_skill => |assign| {
                        self.validateUtilitySlot(@tagName(pi), assign.slot_index);
                        // Only UTILITY skills may sit on the bar; the learned
                        // list can contain weapon-skill tomes, so the drag path
                        // is validated here (the handler also no-ops defensively).
                        if (!utility_skills.isUtilitySkill(assign.skill_id)) {
                            self.rejectReplay("replay validation: player_assign_utility_skill with a weapon skill");
                            return;
                        }
                    },
                    .player_swap_utility_skills => |swap| {
                        self.validateUtilitySlot(@tagName(pi), swap.slot_a_index);
                        self.validateUtilitySlot(@tagName(pi), swap.slot_b_index);
                    },
                    .player_clear_utility_skill => |clear| {
                        self.validateUtilitySlot(@tagName(pi), clear.slot_index);
                    },
                    .player_swap_inventory_items => |swap| {
                        self.validateInventoryScreenAndSlot(@tagName(pi), swap.slot_a_index);
                        self.validateInventoryScreenAndSlot(@tagName(pi), swap.slot_b_index);
                    },
                }
            },
            else => {},
        }
    }

    /// The skill must be currently equipped in one of the player's 8 skill
    /// bar slots and off cooldown. The one shared gate behind both live
    /// input sites (the slot press via `resolveSkillSlotAction` + the
    /// prepared-skill tile-click confirm in `handleIdleInput`) and the
    /// replay validator - one definition, so live and replay cannot drift.
    pub fn skillOnBarAndOffCooldown(self: *GameStateHistory, player: types.Entity, skill_id: types.SkillId) bool {
        const slots = player.collectSkillSlots(self.weapon_type_definitions);
        var on_bar = false;
        for (slots) |maybe| {
            if (maybe) |s| if (s == skill_id) {
                on_bar = true;
                break;
            };
        }
        if (!on_bar) return false;
        return player.skill_cooldowns.get(skill_id) == 0;
    }

    fn validateSkillOnBarAndOffCooldown(self: *GameStateHistory, player: types.Entity, skill_id: types.SkillId) void {
        if (self.skillOnBarAndOffCooldown(player, skill_id)) return;
        var buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(
            &buf,
            "replay validation: skill {s} not on bar or on cooldown",
            .{@tagName(skill_id)},
        ) catch "replay validation: skill not on bar or on cooldown";
        self.rejectReplay(msg);
        return;
    }

    /// A vendor purchase is legal when the vendor panel is open on the hub,
    /// the referenced slot holds an item that carries the stat below its
    /// max, and the wallets cover the rung's split cost. Every half is
    /// read from the same sources the live panel + handler read (the
    /// entity's slot, the price fns) - one price definition, so live and
    /// replay cannot drift.
    fn isUpgradeLegal(self: *GameStateHistory, purchase: events.UpgradePurchase) bool {
        if (self.current_state.screen != .hub) return false;
        if (!self.current_state.ui_surfaces.isMiddlePanelOpen(.gear_upgrading)) return false;
        const hub = self.current_state.hub orelse return false;
        const item: types.Item = switch (purchase.item) {
            .gear => |gear_slot| hub.player.gearSlotItem(gear_slot) orelse return false,
            .inventory => |slot_index| blk: {
                if (slot_index >= types.inventory_slot_count) return false;
                break :blk hub.player.inventory.slots[slot_index] orelse return false;
            },
        };
        const current_value = types.itemStatValue(item, purchase.stat) orelse return false;
        if (current_value >= types.itemStatMax(purchase.stat)) return false;
        const definition = functions.getSalvageDefinition(item, self.salvage_definitions);
        const cost = upgrade.rungCostSplit(self.upgrade_model, purchase.stat, definition, current_value);
        return upgrade.canAffordMaterials(self.current_state.player_data.materials, cost);
    }

    fn validateUpgradeLegal(self: *GameStateHistory, purchase: events.UpgradePurchase) void {
        if (self.isUpgradeLegal(purchase)) return;
        var buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(
            &buf,
            "replay validation: illegal upgrade purchase ({s} on {s})",
            .{ @tagName(purchase.stat), @tagName(purchase.item) },
        ) catch "replay validation: illegal upgrade purchase";
        self.rejectReplay(msg);
        return;
    }

    /// An NPC interaction is legal when the screen is the hub and
    /// `npc_index` addresses a live NPC of a clickable type - the types
    /// the click site fires (gear_upgrader → the vendor panel,
    /// dream_guide → the custom-missions panel; see the interact_with_npc
    /// handler arm).
    fn isNpcInteractionLegal(self: *GameStateHistory, interact: events.Interaction) bool {
        if (self.current_state.screen != .hub) return false;
        const hub = self.current_state.hub orelse return false;
        if (interact.npc_index >= hub.npcs.len) return false;
        return switch (hub.npcs[interact.npc_index].npc_type) {
            .gear_upgrader, .dream_guide => true,
        };
    }

    fn validateNpcInteraction(self: *GameStateHistory, interact: events.Interaction) void {
        if (self.isNpcInteractionLegal(interact)) return;
        var buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(
            &buf,
            "replay validation: illegal NPC interaction (index {d})",
            .{interact.npc_index},
        ) catch "replay validation: illegal NPC interaction";
        self.rejectReplay(msg);
        return;
    }

    /// Inventory/gear orchestrators only run from a level or hub (panels are
    /// shown nowhere else) and the inventory slot index must be in range.
    /// (The panels-open half of the family's legality is the hoisted
    /// `actionTriggerSurfaceOpen` gate.)
    fn validateInventoryScreenAndSlot(
        self: *GameStateHistory,
        action_name: []const u8,
        inventory_slot_index: u32,
    ) void {
        if (self.current_state.screen != .level and self.current_state.screen != .hub) {
            self.rejectReplayAction(action_name, "outside level/hub screen");
            return;
        }
        if (inventory_slot_index >= types.inventory_slot_count) {
            self.rejectReplayAction(action_name, "slot index out of range");
            return;
        }
    }

    /// Utility-skill orchestrators: the bar slot index must be in range.
    fn validateUtilitySlot(
        self: *GameStateHistory,
        action_name: []const u8,
        slot_index: u32,
    ) void {
        if (slot_index >= types.utility_skill_count) {
            self.rejectReplayAction(action_name, "slot index out of range");
            return;
        }
    }

    /// Whether the surface state supplies the trigger for a click/drag
    /// orchestrator - the legality mirror of the LIVE pointer gate (a
    /// slot only renders inside its open panel; the skill bar and world
    /// tiles always render, so their actions need no panel). The bool
    /// core under the hoisted gate in `validatePlayerAction` (the
    /// no-expectPanics convention - tested directly). See DESIGN →
    /// Determinism → Replay PLAYER-ACTION LEGALITY.
    /// Whether `hub_uuid` is legal to ACT on from the world map in the
    /// campaign named by `campaign_dir` (null = the ACTIVE campaign):
    /// discovered in that campaign's group, or that campaign's start
    /// hub (discovered-or-start - the same rule the map view lights
    /// hubs by; a never-entered campaign's start hub is always
    /// act-legal, which is what makes entering a new campaign possible
    /// at all - see DESIGN → Campaigns & the Campaign Editor →
    /// Discovery + travel). The bool core behind validatePlayerAction's
    /// map-acting arms (the no-expectPanics convention - tested
    /// directly, the panic wrappers are thin policy over it).
    ///
    /// For the ACTIVE campaign the check is pure state (the graph rides
    /// GameState). For ANOTHER campaign the start hub comes from a
    /// campaign.txt read through the RECONSTRUCTION cache (the
    /// load_save / start_level precedent for handler-side reads -
    /// replay-deterministic; the session graph cache is never read
    /// here). An unreadable campaign.txt fails CLOSED (not act-legal):
    /// the corresponding install would fail anyway, and failing closed
    /// keeps the validation total.
    fn mapHubActingLegal(
        self: *const GameStateHistory,
        campaign_dir: ?[]const u8,
        hub_uuid: []const u8,
    ) bool {
        if (campaign_dir == null) {
            const campaign = self.current_state.campaign orelse return false;
            if (std.mem.eql(u8, hub_uuid, campaign.start_hub)) return true;
            for (self.current_state.player_data.discovered_hubs) |group| {
                if (!std.mem.eql(u8, group.campaign_uuid, campaign.uuid)) continue;
                for (group.hub_uuids) |discovered| {
                    if (std.mem.eql(u8, discovered, hub_uuid)) return true;
                }
            }
            return false;
        }
        // Another campaign: the discovered groups are uuid-keyed PlayerData
        // state (readable now), the start hub needs the campaign's
        // campaign.txt (the reconstruction cache - never the session
        // graph cache).
        var start_hub: ?[]const u8 = null;
        var campaign_uuid: []const u8 = "";
        if (self.readCampaignIdentity(campaign_dir.?, hub_uuid, &start_hub, &campaign_uuid)) {
            if (start_hub) |start| {
                if (std.mem.eql(u8, hub_uuid, start)) return true;
            }
            for (self.current_state.player_data.discovered_hubs) |group| {
                if (campaign_uuid.len == 0 or !std.mem.eql(u8, group.campaign_uuid, campaign_uuid)) continue;
                for (group.hub_uuids) |discovered| {
                    if (std.mem.eql(u8, discovered, hub_uuid)) return true;
                }
            }
        }
        return false;
    }

    fn actionTriggerSurfaceOpen(current: *const GameState, action: events.PlayerInputEvent) bool {
        const surfaces = &current.ui_surfaces;
        return switch (action) {
            // Inventory clicks + drags (use / salvage / salvage-region /
            // swap): the source and target slots render in the inventory
            // panel.
            .player_use_inventory_item,
            .player_salvage_inventory_item,
            .player_salvage_inventory_region,
            .player_swap_inventory_items,
            => surfaces.isMiddlePanelOpen(.inventory),
            // The cross-panel drags (inventory → gear slot, gear slot →
            // inventory): BOTH panels render - the drag's source and
            // target.
            .player_equip_to_gear,
            .player_unequip_from_gear,
            => surfaces.isMiddlePanelOpen(.inventory) and surfaces.isMiddlePanelOpen(.gear),
            // A vendor purchase's trigger renders in the gear-upgrading
            // panel (the upgrade buttons - DESIGN → Gear Upgrading).
            .player_upgrade_item => surfaces.isMiddlePanelOpen(.gear_upgrading),
            // Drag-to-bar (a learned-skill cell → a bar slot): the source
            // renders in the skills panel; the bar always renders.
            .player_assign_utility_skill => surfaces.isMiddlePanelOpen(.skills),
            // Everything else's trigger always renders (the skill bar, the
            // world, the buttons of whatever surface gated it) or carries
            // its own legality in the arms below.
            else => true,
        };
    }

    /// A surface toggle is legal only on the screens that surface exists
    /// on - mirrors the live input gates (the in_game arms run at level/
    /// hub, the main-menu-only modals' buttons render on the main menu,
    /// the editor browser is reachable on editor + main menu, and the
    /// options menu / settings are reachable from every screen via the
    /// options menu). See DESIGN → UI Framework → UI state classification.
    /// TEST-ONLY pub: the surface-screen census in view.zig walks every
    /// Screen x UiSurfaceId pair against this gate (the validator-mirror
    /// exhaustiveness check); no production consumer outside this file.
    pub fn surfaceToggleLegal(self: *GameStateHistory, screen: Screen, surface: types.UiSurfaceId) bool {
        return switch (surface) {
            .options_menu, .settings => true,
            .credits, .load_save_menu => screen == .main_menu,
            // The tips overlay opens from the global top bar, which draws
            // on every screen.
            .tips => true,
            // Mirrors the live gate `editorBrowserReachableScreen`: the
            // browser opens from the main menu and every editor context
            // (the mission, campaign, and hub editors), each with its
            // session present.
            .editor_browser => switch (screen) {
                .main_menu => true,
                .editor => self.current_state.editor != null,
                .campaign_editor, .hub_editor => self.current_state.campaign_editor != null,
                else => false,
            },
            // The campaign browser opens from the world map (its top-left
            // campaign button), which is itself level/hub-gated; the world
            // map + its browser NEVER open during an editor run (the
            // .level screen with an editor session): the run's gameplay
            // context has no campaign, so the map has nothing to show, and
            // its travel/pick machinery must not fire mid-run - a
            // hand-off run gets the campaign-map return instead (the
            // world-map button + menu entry), a standalone run no map at
            // all.
            .campaign_browser, .world_map => screen == .hub or
                (screen == .level and self.current_state.editor == null),
            .inventory,
            .gear,
            .skills,
            .full_combat_log,
            => screen == .level or screen == .hub,
            // The vendor panel opens only by clicking the upgrade-vendor
            // NPC (hub-only - no keybind, no button; DESIGN → Gear
            // Upgrading → The surface).
            .gear_upgrading => screen == .hub,
            // The custom-missions panel opens only by clicking the
            // dream-guide NPC (hub-only, the vendor precedent; DESIGN →
            // Custom Missions & Online Services → Browser).
            .custom_missions => screen == .hub,
            // The inspect panel reads current_state.level (a live
            // inspected entity); the right-click gesture is level-only,
            // and the keyboard toggle on hub renders nothing - a hub
            // inspect toggle is a recorded no-op the view can never draw
            // (pinned by the surface-screen census).
            .entity_inspect => screen == .level,
            // The mission overlays are stack members but never toggle
            // surfaces: they open from the completion/death cascades and
            // close via their own orchestrators (Escape routes their pop
            // to dismiss_mission_complete / player_exit_mission, never a
            // bare toggle). No live path can produce this event shape, so
            // reject it on every screen (pinned by the census tail).
            .mission_complete, .mission_fail => false,
        };
    }

    /// If the skill uses targeting, the target tile must be in the skill's
    /// valid-target set at the current state (e.g. within range, empty for
    /// teleport skills, hostile for attacks). Non-targeting skills skip the
    /// check (target is null/ignored). Matches the live input gate
    /// (`resolveSkillSlotAction` auto-targets at the cursor against
    /// `getValidTargets`).
    fn skillTargetLegal(self: *GameStateHistory, skill_id: types.SkillId, target: ?types.Vector2) bool {
        const definition = lookups.getSkillDefinition(skill_id) orelse return true;
        if (!definition.uses_targeting) return true;
        const target_tile = target orelse return false;
        const valid = definition.getValidTargets(0, self.current_state, self.current_arena.allocator()) orelse return false;
        for (valid) |tile| {
            if (tile.x == target_tile.x and tile.y == target_tile.y) return true;
        }
        return false;
    }

    fn validateSkillTarget(
        self: *GameStateHistory,
        level: Level,
        player: types.Entity,
        skill_id: types.SkillId,
        target: ?types.Vector2,
    ) void {
        _ = level;
        _ = player;
        if (self.skillTargetLegal(skill_id, target)) return;
        var buf: [128]u8 = undefined;
        const target_tile = target orelse types.Vector2{ .x = 0, .y = 0 };
        const msg = std.fmt.bufPrint(
            &buf,
            "replay validation: skill {s} target ({d},{d}) is not a valid target",
            .{ @tagName(skill_id), target_tile.x, target_tile.y },
        ) catch "replay validation: skill target is not a valid target";
        self.rejectReplay(msg);
        return;
    }

    /// The destination must be reachable from the player's current position
    /// within their effective speed (BFS over walkable tiles, entity-
    /// blocking respected). Matches the live input gate (`is_reachable`
    /// against `highlighted_tiles`, which are populated by `refreshMoveHighlights`
    /// via `reachableTiles`).
    fn isPlayerMoveLegal(self: *GameStateHistory, level: Level, player: types.Entity, destination: types.Vector2) bool {
        const reachable = functions.reachableTiles(
            level,
            player.position,
            player.getEffectiveSpeed(),
            self.current_arena.allocator(),
        );
        for (reachable) |tile| {
            if (tile.x == destination.x and tile.y == destination.y) return true;
        }
        return false;
    }

    /// A legal hub `move_player` destination: a walkable hub tile that no
    /// NPC occupies - the legality mirror of the live hub click gate. Hub
    /// movement is free-form (any walkable tile in one click - no adjacency
    /// or speed budget, unlike the level arm's BFS above). The player's
    /// own tile is legal: a recorded no-op, state-consistent (the input
    /// layer's own-tile gate is recording hygiene, not a legality rule).
    fn isHubMoveLegal(hub: types.Hub, destination: types.Vector2) bool {
        var on_walkable_tile = false;
        for (hub.hub_tiles) |tile| {
            if (tile.x == destination.x and tile.y == destination.y) {
                on_walkable_tile = true;
                break;
            }
        }
        if (!on_walkable_tile) return false;
        for (hub.npcs) |npc| {
            if (npc.position.x == destination.x and npc.position.y == destination.y) return false;
        }
        return true;
    }

    /// Replay events up to target_event_index, starting from the best available
    /// restore point (snapshot, checkpoint, or initial state). Uses the
    /// natural-stack model (see `replayToWithIdleTracking`): the stack top
    /// before each dispatch must match the recording, verified via
    /// `verifyReplayMatch`. Does not track idle points (undo/redo uses
    /// snapshots for restore points, not derived idle boundaries).
    fn replayTo(
        self: *GameStateHistory,
        target_event_index: u32,
        apply_event: *const fn (*GameStateHistory) void,
    ) void {
        // Find the best starting point
        if (self.findNearestBefore(target_event_index)) |saved| {
            self.current_arena.deinit();
            self.current_arena = std.heap.ArenaAllocator.init(self.backing_allocator);
            self.current_state = deepCopy(GameState, saved.state, self.current_arena.allocator());
            self.current_event_index = saved.event_index;
        } else {
            // Fall back to initial state
            self.current_arena.deinit();
            self.current_arena = std.heap.ArenaAllocator.init(self.backing_allocator);
            self.current_state = deepCopy(GameState, self.initial_state, self.current_arena.allocator());
            self.current_event_index = 0;
        }

        // Replay events from starting point up to the target. Handlers gate
        // observable side effects on !replaying (see the replaying field).
        self.replaying = true;
        defer self.replaying = false;
        while (self.current_event_index < target_event_index) {
            // If the stack drained, seed the next top-level recorded event.
            if (self.current_state.event_stack.len == 0) {
                const next = self.event_history.items[self.current_event_index];
                if (!self.isPlayerAction(next)) {
                    var buf: [128]u8 = undefined;
                    const name = eventName(&buf, next);
                    var msg_buf: [256]u8 = undefined;
                    const msg = std.fmt.bufPrint(
                        &msg_buf,
                        "replay: non-player event {s} seeded at idle point (event {d})",
                        .{ name, self.current_event_index },
                    ) catch "replay: non-player event seeded at idle point";
                    self.rejectReplay(msg);
                    return;
                }
                self.validatePlayerAction(next);
                // Checking mode: abort at the first recorded rejection
                // (normal mode never records one - rejectReplay panics).
                if (self.replay_rejection != null) return;
                self.current_state.event_stack = &.{next};
            } else {
                // Mid-drain: a recorded PLAYER action at this position is a
                // live anytime input that fired while the cascade was
                // paused (the inventory toggle mid-enemy-turn - a wait's
                // ticking frames are input-active, so the panel opens
                // between a parent's remaining children). Live pushed it
                // ON TOP of the paused cascade; mirror that shape - seed
                // it on the stack top, LIFO - so the recorded
                // interleaving replays. The drained-only seeding below was
                // the natural-stack model's gap. Non-player events here
                // are the cascade's own handler-pushed children: no seed,
                // the verify below checks them against the stack top.
                const next = self.event_history.items[self.current_event_index];
                if (self.isPlayerAction(next)) {
                    self.validatePlayerAction(next);
                    // Checking mode: abort at the first recorded rejection
                    // (normal mode never records one - rejectReplay panics).
                    if (self.replay_rejection != null) return;
                    var stack: std.ArrayList(Event) = .empty;
                    stack.appendSlice(self.current_arena.allocator(), self.current_state.event_stack) catch
                        @panic("failed to copy replay stack for mid-drain seed");
                    stack.append(self.current_arena.allocator(), next) catch
                        @panic("failed to append mid-drain seed");
                    self.current_state.event_stack = stack.toOwnedSlice(self.current_arena.allocator()) catch
                        @panic("failed to own mid-drain replay stack");
                }
            }

            // Verify: the event about to run (stack top) matches the recording.
            const expected = self.current_state.event_stack[
                self.current_state.event_stack.len - 1
            ];
            self.verifyReplayMatch(expected, self.current_event_index);
            if (self.replay_rejection != null) return;

            apply_event(self);
        }

        // Waits are live-play pacing only. Replay streams events straight
        // through processEvent, which would leave `waiting` set by the last
        // wait event; clear it so the reconstructed idle state isn't stalled.
        self.current_state.waiting = null;
    }

    /// Replay events up to target_event_index, deriving idle points along the
    /// way so a reconstructed session undoes/steps "as if played live".
    ///
    /// This uses the NATURAL STACK to drive replay + verification (see AGENTS
    /// → Determinism & Tiebreaking → Replay VERIFICATION): instead of force-
    /// feeding each recorded event and discarding handler outputs, we let
    /// `processEvent`'s pop/push machinery run. The event stack IS the DFS
    /// cursor - before each dispatch, the stack top is the event that should
    /// run next, and we verify it equals the recorded event at
    /// `current_event_index`. Handler-pushed children naturally interleave
    /// with their own subtrees in the recorded stream, and the stack tracks
    /// that interleaving for free. When the stack drains, the next recorded
    /// event is a fresh top-level player action - we seed it (top-level
    /// events come from player input, not handlers, so the recording is the
    /// source of truth for them and the check is trivial there).
    ///
    /// Idle points are simply stack-empty moments (depth 0) - the real stack
    /// depth replaces the old virtual-depth bookkeeping. This still relies on
    /// the one-orchestrator-event-per-player-action convention so that each
    /// idle point is a genuine player-action boundary.
    fn replayToWithIdleTracking(
        self: *GameStateHistory,
        target_event_index: u32,
        apply_event: *const fn (*GameStateHistory) void,
    ) void {
        // Reconstruction always starts from the initial state (no snapshots/
        // checkpoints exist on a freshly-inited history). The initial state
        // carries a single seed event on its stack (e.g. open_main_menu), so
        // the first recorded event is that seed.
        self.current_arena.deinit();
        self.current_arena = std.heap.ArenaAllocator.init(self.backing_allocator);
        self.current_state = deepCopy(GameState, self.initial_state, self.current_arena.allocator());
        self.current_event_index = 0;

        self.replaying = true;
        defer self.replaying = false;

        while (self.current_event_index < target_event_index) {
            // If the stack drained, seed the next top-level recorded event.
            // (Top-level events originate from player input, not handlers, so
            // the recording is authoritative for them; the verify below is
            // trivially true right after a seed.)
            if (self.current_state.event_stack.len == 0) {
                const next = self.event_history.items[self.current_event_index];
                if (!self.isPlayerAction(next)) {
                    var buf: [128]u8 = undefined;
                    const name = eventName(&buf, next);
                    var msg_buf: [256]u8 = undefined;
                    const msg = std.fmt.bufPrint(
                        &msg_buf,
                        "replay: non-player event {s} seeded at idle point (event {d})",
                        .{ name, self.current_event_index },
                    ) catch "replay: non-player event seeded at idle point";
                    self.rejectReplay(msg);
                    return;
                }
                self.validatePlayerAction(next);
                // Checking mode: abort at the first recorded rejection
                // (normal mode never records one - rejectReplay panics).
                if (self.replay_rejection != null) return;
                self.current_state.event_stack = &.{next};
            } else {
                // Mid-drain: a recorded PLAYER action at this position is a
                // live anytime input that fired while the cascade was
                // paused (the inventory toggle mid-enemy-turn - a wait's
                // ticking frames are input-active, so the panel opens
                // between a parent's remaining children). Live pushed it
                // ON TOP of the paused cascade; mirror that shape - seed
                // it on the stack top, LIFO - so the recorded
                // interleaving replays. The drained-only seeding below was
                // the natural-stack model's gap. Non-player events here
                // are the cascade's own handler-pushed children: no seed,
                // the verify below checks them against the stack top.
                const next = self.event_history.items[self.current_event_index];
                if (self.isPlayerAction(next)) {
                    self.validatePlayerAction(next);
                    // Checking mode: abort at the first recorded rejection
                    // (normal mode never records one - rejectReplay panics).
                    if (self.replay_rejection != null) return;
                    var stack: std.ArrayList(Event) = .empty;
                    stack.appendSlice(self.current_arena.allocator(), self.current_state.event_stack) catch
                        @panic("failed to copy replay stack for mid-drain seed");
                    stack.append(self.current_arena.allocator(), next) catch
                        @panic("failed to append mid-drain seed");
                    self.current_state.event_stack = stack.toOwnedSlice(self.current_arena.allocator()) catch
                        @panic("failed to own mid-drain replay stack");
                }
            }

            // Verify: the event about to run (stack top) matches the recording.
            // For handler-pushed children this is the real check - a handler
            // that pushes a different child than the original session did
            // panics here. For seeded top-level events this is trivially true.
            const expected = self.current_state.event_stack[
                self.current_state.event_stack.len - 1
            ];
            self.verifyReplayMatch(expected, self.current_event_index);
            if (self.replay_rejection != null) return;

            apply_event(self);

            // Replay is instant - no real-time wait timer. A `wait` MetaEvent
            // sets `waiting` during the loop, but replay never honors it, so
            // clear it immediately. Without this, snapshots taken at the
            // next stack-empty moment capture `waiting = true`, breaking the
            // live-loop invariant (idle-point snapshots never carry `waiting`)
            // and sticking undo/redo via the mid-drain special case in `undo`.
            // The live loop clears `waiting` via the wait-timer drain; this
            // explicit clear is replay's equivalent.
            self.current_state.waiting = null;

            // Idle point = the stack just drained. (recordIdlePoint snapshots
            // + compacts, mirroring the live gameLoop's idle bookkeeping.)
            if (self.current_state.event_stack.len == 0) {
                self.recordIdlePoint();
            }
        }

        // Belt-and-suspenders: the in-loop clear above keeps `waiting` null
        // throughout, so this is redundant once the loop exits. Kept for
        // parity with `replayTo`.
        self.current_state.waiting = null;
    }

    /// Restore from a saved state, or replay if no exact match exists.
    /// The load-error revert (the recoverable-read path's state half,
    /// called from frame()'s drain loop): clear the flag, restore to the
    /// last idle point (guaranteed exact - its snapshot was just taken -
    /// and stack-empty by construction), then prune through the shared
    /// discardFutureTimeline - never a hand-rolled log-only shrink: the
    /// failed transaction's successful mid-cascade reads left cache
    /// entries past the revert point, and the log regrows with new events
    /// at those positions - an untrimmed ledger dangles against
    /// rewritten content (the poison class the funnel gate exists to
    /// kill). The pending_error popup was set by the failing handler and
    /// survives the restore (SessionState is off GameState). See DESIGN
    /// → Error Handling → context 2.
    pub fn revertAfterLoadError(
        self: *GameStateHistory,
        apply_event: *const fn (*GameStateHistory) void,
    ) void {
        self.load_error = false;
        const last_idle_event_index = self.idle_points.items[self.current_idle_index];
        self.restoreTo(last_idle_event_index, apply_event);
        self.discardFutureTimeline();
    }

    pub fn restoreTo(
        self: *GameStateHistory,
        target_event_index: u32,
        apply_event: *const fn (*GameStateHistory) void,
    ) void {
        // Try exact match in snapshots first, then checkpoints
        const exact = findExact(&self.snapshots, target_event_index) orelse
            findExact(&self.checkpoints, target_event_index);

        if (exact) |saved| {
            // Fast path: restore directly
            self.current_arena.deinit();
            self.current_arena = std.heap.ArenaAllocator.init(self.backing_allocator);
            self.current_state = deepCopy(GameState, saved.state, self.current_arena.allocator());
            self.current_event_index = saved.event_index;
        } else {
            // Slow path: replay from nearest restore point
            self.replayTo(target_event_index, apply_event);
        }
    }

    /// Undo to the previous idle point.
    /// Returns true if undo was performed, false if already at the earliest point.
    ///
    /// Mid-drain special case: if an in-progress player action's subtree is
    /// still on the stack (e.g. enemy turns draining after the player ended
    /// their turn) or a wait is active, the last idle point
    /// (`current_idle_index`) is the state just before this drain started.
    /// Revert TO it - cancelling the partial drain - rather than decrementing
    /// to the idle point before it, which would skip past the state the
    /// player was just at. The partial drain's recorded events are discarded
    /// (the action never completed, so there's nothing to redo). See AGENTS
    /// → Replay & Side Effects.
    pub fn undo(
        self: *GameStateHistory,
        apply_event: *const fn (*GameStateHistory) void,
    ) bool {
        if (self.current_state.event_stack.len > 0 or self.current_state.waiting != null) {
            if (self.idle_points.items.len == 0) return false;
            const target_event_index = self.idle_points.items[self.current_idle_index];
            self.restoreTo(target_event_index, apply_event);
            self.discardFutureTimeline();
            return true;
        }

        if (self.current_idle_index == 0) return false;

        self.current_idle_index -= 1;
        const target_event_index = self.idle_points.items[self.current_idle_index];
        self.restoreTo(target_event_index, apply_event);
        return true;
    }

    /// Redo to the next idle point.
    /// Returns true if redo was performed, false if already at the latest point.
    pub fn redo(
        self: *GameStateHistory,
        apply_event: *const fn (*GameStateHistory) void,
    ) bool {
        // The empty-list case is the fresh-boot state (no idle point recorded
        // yet) - len - 1 would underflow, and there is nothing to redo.
        if (self.idle_points.items.len == 0 or
            self.current_idle_index >= self.idle_points.items.len - 1) return false;

        self.current_idle_index += 1;
        const target_event_index = self.idle_points.items[self.current_idle_index];
        self.restoreTo(target_event_index, apply_event);
        return true;
    }

    /// Whether an undo is available right now - the dim state of the undo
    /// button in the global top bar. Mirrors `undo`'s own branching:
    /// mid-drain (stack non-empty or a wait active) undo jumps to the
    /// CURRENT idle point, so any idle point must exist; otherwise there
    /// must be an earlier one to step back to. Clicking while unavailable
    /// still routes through `undo` (a no-op) - this is purely the visual
    /// truth, so the button can never disagree with the keybind.
    pub fn canUndo(self: *const GameStateHistory) bool {
        if (self.current_state.event_stack.len > 0 or self.current_state.waiting != null) {
            return self.idle_points.items.len > 0;
        }
        return self.current_idle_index > 0;
    }

    /// Whether a redo is available - the dim state of the redo button in
    /// the global top bar. Mirrors `redo`: false at the latest idle point,
    /// and false with an empty timeline (fresh boot - the len - 1 compare
    /// would underflow).
    pub fn canRedo(self: *const GameStateHistory) bool {
        if (self.idle_points.items.len == 0) return false;
        return self.current_idle_index < self.idle_points.items.len - 1;
    }

    /// The event index where the current level began: the most recent
    /// `start_level` meta event at or before `current_event_index`. Returns
    /// null if none is in the prefix (e.g. on the main menu or in a hub), so
    /// the combat-log projection knows there is no current-level span to show.
    /// Pure backward scan, O(events since level start).
    pub fn levelStartEventIndex(
        self: *const GameStateHistory,
    ) ?u32 {
        var index: usize = @intCast(self.current_event_index);
        while (index > 0) {
            index -= 1;
            const event = self.event_history.items[index];
            switch (event) {
                .meta_event => |meta| switch (meta) {
                    .start_level => return @intCast(index + 1),
                    else => {},
                },
                else => {},
            }
        }
        return null;
    }

    /// Load a recorded event history (e.g. from a session-log file) and
    /// reconstruct the state at `target_event_index` (pass the event count for
    /// the end). Events are deep-copied into the durable history arena, then
    /// the state is rebuilt from initial_state.
    ///
    /// Idle points are DERIVED during replay via virtual stack depth (see
    /// replayToWithIdleTracking), NOT serialized - so a loaded session undoes/
    /// redoes and steps "as if played live", with matching idle point indices.
    /// This relies on the one-orchestrator-event-per-player-action convention.
    ///
    /// Must be called on a freshly-inited history whose initial_state matches
    /// the session's starting state; assumes an empty event_history (no live
    /// timeline to branch from). Intended for session-log replay - the test
    /// harness reconstructs to the end; the replay viewer steps by calling
    /// this (or restoreTo) at successive targets.
    /// Populate the reconstruction cache for cross-session bundle replay
    /// (the authoritative policy): append entries in manifest order
    /// (monotonic by event_index - the binary-search invariant). Entries
    /// must outlive the replayed session: the bundle loader
    /// (session_log_bundle.loadSessionLogBundle) allocates them in the
    /// caller's allocator - pass the history arena in production.
    pub fn loadReconstructionCache(
        self: *GameStateHistory,
        entries: []const ReconstructionCacheEntry,
    ) void {
        const arena = self.history_arena.allocator();
        for (entries) |entry| {
            self.reconstruction_cache.append(arena, entry) catch
                @panic("failed to append reconstruction cache entry");
        }
    }

    pub fn reconstructFromEventLog(
        self: *GameStateHistory,
        event_log: []const Event,
        target_event_index: u32,
        apply_event: *const fn (*GameStateHistory) void,
        read_policy: ReconstructionReadPolicy,
    ) void {
        const arena = self.history_arena.allocator();
        for (event_log) |event| {
            const durable_event = deepCopy(Event, event, arena);
            self.event_history.append(arena, durable_event) catch @panic("failed to append event");
        }
        self.reconstruction_disk_fallback = (read_policy == .lazy_disk);
        defer self.reconstruction_disk_fallback = false;
        self.replayToWithIdleTracking(target_event_index, apply_event);
    }

    /// Cross-session reconstruction in CHECKING mode (the revalidate
    /// path): identical to `reconstructFromEventLog`, but a
    /// verification failure ABORTS the replay and is returned instead of
    /// panicking - the same failure is a benign "run no longer matches
    /// the content" report there. Null = the log replays cleanly against
    /// the current content. On a rejection the history is left in the
    /// aborted mid-replay state - callers use a short-lived scratch
    /// history and discard it (see rejectReplay).
    pub fn reconstructFromEventLogChecking(
        self: *GameStateHistory,
        event_log: []const Event,
        target_event_index: u32,
        apply_event: *const fn (*GameStateHistory) void,
    ) ?ReplayRejection {
        self.replay_checking = true;
        defer self.replay_checking = false;
        // The validation replay has no embedded cache - the mission's current
        // files are the content (hash-gated upstream).
        self.reconstructFromEventLog(event_log, target_event_index, apply_event, .lazy_disk);
        return self.replay_rejection;
    }
};

// Build a history with only the timeline-bookkeeping fields populated; the rest
// (settings, definitions, io, current_state) are left undefined because the
// methods under test never read them. Seeds a 5-event forward timeline with
// idle points at indices 2 and 5.
fn historyForTimelineTest(allocator: std.mem.Allocator) GameStateHistory {
    var history: GameStateHistory = undefined;
    history.backing_allocator = allocator;
    history.history_arena = std.heap.ArenaAllocator.init(allocator);
    history.event_history = .empty;
    history.idle_points = .empty;
    history.reconstruction_cache = .empty;
    history.snapshots = @splat(null);
    history.checkpoints = @splat(null);
    history.snapshot_ring_index = 0;
    history.checkpoint_ring_index = 0;

    // Back the session log with the durable history arena, matching production
    // (recordEvent appends there); the arena's deinit frees both lists.
    const arena = history.history_arena.allocator();
    const dummy_event: Event = .{ .meta_event = .open_main_menu };
    for (0..5) |_| history.event_history.append(arena, dummy_event) catch unreachable;
    history.idle_points.append(arena, 2) catch unreachable;
    history.idle_points.append(arena, 5) catch unreachable;
    return history;
}

test "actionTriggerSurfaceOpen: the click/drag families need their panels" {
    // The legality mirror of the live pointer gate: a slot only renders
    // inside its open panel, so a click/drag orchestrator whose trigger
    // panel is closed is an illegal log entry. See DESIGN → Determinism →
    // Replay PLAYER-ACTION LEGALITY.
    var current = GameState{
        .screen = .level,
        .event_stack = &.{},
        .player_data = .{},
        .camera = null,
        .editor = null,
        .replay_viewer = null,
        .campaign = null,
        .mission = null,
        .level = null,
        .hub = null,
    };

    // No panels open: every gated family is illegal; the bar-only family
    // (the skill bar always renders) and everything else stay legal.
    try std.testing.expect(!GameStateHistory.actionTriggerSurfaceOpen(
        &current,
        .{ .player_use_inventory_item = .{ .inventory_slot_index = 0 } },
    ));
    try std.testing.expect(!GameStateHistory.actionTriggerSurfaceOpen(
        &current,
        .{ .player_salvage_inventory_item = .{ .inventory_slot_index = 0 } },
    ));
    try std.testing.expect(!GameStateHistory.actionTriggerSurfaceOpen(
        &current,
        .{ .player_salvage_inventory_region = .{ .start_slot = 0, .end_slot = 1 } },
    ));
    try std.testing.expect(!GameStateHistory.actionTriggerSurfaceOpen(
        &current,
        .{ .player_swap_inventory_items = .{ .slot_a_index = 0, .slot_b_index = 1 } },
    ));
    try std.testing.expect(!GameStateHistory.actionTriggerSurfaceOpen(
        &current,
        .{ .player_equip_to_gear = .{ .inventory_slot_index = 0, .gear_slot = .main_hand } },
    ));
    try std.testing.expect(!GameStateHistory.actionTriggerSurfaceOpen(
        &current,
        .{ .player_unequip_from_gear = .{ .gear_slot = .main_hand, .inventory_slot_index = 0 } },
    ));
    try std.testing.expect(!GameStateHistory.actionTriggerSurfaceOpen(
        &current,
        .{ .player_assign_utility_skill = .{ .skill_id = .heal, .slot_index = 4 } },
    ));
    try std.testing.expect(GameStateHistory.actionTriggerSurfaceOpen(
        &current,
        .{ .player_swap_utility_skills = .{ .slot_a_index = 4, .slot_b_index = 5 } },
    ));
    try std.testing.expect(GameStateHistory.actionTriggerSurfaceOpen(
        &current,
        .{ .player_clear_utility_skill = .{ .slot_index = 4 } },
    ));

    // Inventory open: the inventory-only family legal; the cross-panel
    // drags and the skills-source drag still gated.
    current.ui_surfaces.openMiddlePanel(.inventory);
    try std.testing.expect(GameStateHistory.actionTriggerSurfaceOpen(
        &current,
        .{ .player_use_inventory_item = .{ .inventory_slot_index = 0 } },
    ));
    try std.testing.expect(!GameStateHistory.actionTriggerSurfaceOpen(
        &current,
        .{ .player_equip_to_gear = .{ .inventory_slot_index = 0, .gear_slot = .main_hand } },
    ));
    try std.testing.expect(!GameStateHistory.actionTriggerSurfaceOpen(
        &current,
        .{ .player_assign_utility_skill = .{ .skill_id = .heal, .slot_index = 4 } },
    ));

    // Inventory + gear: the cross-panel drags legal.
    current.ui_surfaces.openMiddlePanel(.gear);
    try std.testing.expect(GameStateHistory.actionTriggerSurfaceOpen(
        &current,
        .{ .player_unequip_from_gear = .{ .gear_slot = .main_hand, .inventory_slot_index = 0 } },
    ));

    // Skills open: the drag-to-bar assignment legal.
    current.ui_surfaces.openMiddlePanel(.skills);
    try std.testing.expect(GameStateHistory.actionTriggerSurfaceOpen(
        &current,
        .{ .player_assign_utility_skill = .{ .skill_id = .heal, .slot_index = 4 } },
    ));

    // The vendor panel: a purchase's trigger renders in it alone.
    try std.testing.expect(!GameStateHistory.actionTriggerSurfaceOpen(
        &current,
        .{ .player_upgrade_item = .{ .item = .{ .gear = .main_hand }, .stat = .weapon_damage } },
    ));
    current.ui_surfaces.openMiddlePanel(.gear_upgrading);
    try std.testing.expect(GameStateHistory.actionTriggerSurfaceOpen(
        &current,
        .{ .player_upgrade_item = .{ .item = .{ .gear = .main_hand }, .stat = .weapon_damage } },
    ));
}

test "transitionScreen closes every UI surface" {
    // The class-1 surface state lives on GameState, so its screen/world-
    // change reset runs INSIDE the handlers (transitionScreen + the
    // start_* world installs), not the live loop - replay reproduces it.
    // See DESIGN → UI Framework → UI state classification.
    var current = GameState{
        .screen = .level,
        .event_stack = &.{},
        .player_data = .{},
        .camera = null,
        .editor = null,
        .replay_viewer = null,
        .campaign = null,
        .mission = null,
        .level = null,
        .hub = null,
        .ui_surfaces = .{
            .open_overlays = .{ .options_menu, null, null, null, null, null, null, null, null, null, null },
            .open_middle_panels = .{ .inventory, .skills, null, null, null, null },
            .inspected_entity_index = 3,
        },
    };
    current.transitionScreen(.main_menu);
    try std.testing.expectEqual(types.UiSurfaceState{}, current.ui_surfaces);
}

test "discardFutureTimeline trims the log, idle points, and stale snapshots" {
    const allocator = std.testing.allocator;
    var history = historyForTimelineTest(allocator);
    defer history.history_arena.deinit();

    // A snapshot ahead of the branch (index 5, stale) and one at the branch
    // point (index 2, shared history).
    history.snapshots[0] = .{ .state = undefined, .event_index = 5, .arena = std.heap.ArenaAllocator.init(allocator) };
    history.snapshots[1] = .{ .state = undefined, .event_index = 2, .arena = std.heap.ArenaAllocator.init(allocator) };
    defer if (history.snapshots[1]) |*saved| saved.arena.deinit();

    // Player has undone to the idle point at index 2.
    history.current_idle_index = 0;
    history.current_event_index = 2;

    history.discardFutureTimeline();

    try std.testing.expectEqual(@as(usize, 2), history.event_history.items.len);
    try std.testing.expectEqual(@as(usize, 1), history.idle_points.items.len);
    try std.testing.expectEqual(@as(u32, 2), history.idle_points.items[0]);
    try std.testing.expect(history.snapshots[0] == null); // stale, freed
    try std.testing.expect(history.snapshots[1] != null); // shared, kept
}

test "recordEvent discards the stale future before appending a new branch" {
    const allocator = std.testing.allocator;
    var history = historyForTimelineTest(allocator);
    defer history.history_arena.deinit();

    // Player has undone to index 2, then takes a new action.
    history.current_idle_index = 0;
    history.current_event_index = 2;
    history.recordEvent(.{ .meta_event = .open_main_menu });

    // Future (indices 2..5) discarded, then the new event appended at 2.
    try std.testing.expectEqual(@as(usize, 3), history.event_history.items.len);
    try std.testing.expectEqual(@as(usize, 1), history.idle_points.items.len);
}

test "recordEvent appends without trimming during normal forward play" {
    const allocator = std.testing.allocator;
    var history = historyForTimelineTest(allocator);
    defer history.history_arena.deinit();

    // At the head of the timeline (index == log length): no branch.
    history.current_idle_index = 1;
    history.current_event_index = 5;
    history.recordEvent(.{ .meta_event = .open_main_menu });

    try std.testing.expectEqual(@as(usize, 6), history.event_history.items.len);
    try std.testing.expectEqual(@as(usize, 2), history.idle_points.items.len);
}

test "canUndo/canRedo track the timeline head for the global-bar dim state" {
    const allocator = std.testing.allocator;
    var history = historyForTimelineTest(allocator);
    defer history.history_arena.deinit();

    // The fixture leaves current_state undefined; initialize the two
    // fields canUndo branches on (a settled, drained state).
    history.current_state.event_stack = &.{};
    history.current_state.waiting = null;

    // At the earliest idle point with a settled stack: nothing to undo;
    // the later idle point is redoable.
    history.current_idle_index = 0;
    history.current_event_index = 2;
    try std.testing.expect(!history.canUndo());
    try std.testing.expect(history.canRedo());

    // At the latest idle point: undo is live, redo exhausted.
    history.current_idle_index = 1;
    try std.testing.expect(history.canUndo());
    try std.testing.expect(!history.canRedo());

    // Undone back to the earlier idle point: redo is live again.
    history.current_idle_index = 0;
    try std.testing.expect(history.canRedo());

    // Mid-drain (stack non-empty): undo jumps to the CURRENT idle point, so
    // it is available whenever any idle point exists - even at index 0.
    history.current_event_index = 0;
    const stack: [1]Event = .{.{ .meta_event = .open_main_menu }};
    history.current_state.event_stack = &stack;
    try std.testing.expect(history.canUndo());

    // The awkward value: an EMPTY timeline is the fresh-boot state (the
    // main menu before any event drains - the crash the global top bar's
    // redo button hit at boot). Both unavailable, redo() a no-op - the
    // len - 1 compares must not underflow.
    history.current_state.event_stack = &.{};
    history.idle_points.items.len = 0;
    history.current_idle_index = 0;
    try std.testing.expect(!history.canUndo());
    try std.testing.expect(!history.canRedo());
    try std.testing.expect(!history.redo(struct {
        fn apply(_: *GameStateHistory) void {}
    }.apply));
}

test "SessionState pending error: set, read, clear" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var session: SessionState = .{};
    try std.testing.expectEqual(@as(?[]const u8, null), session.pendingError());

    session.setPendingError(arena.allocator(), "failed to parse campaigns/act_one/campaign.txt");
    try std.testing.expectEqualStrings(
        "failed to parse campaigns/act_one/campaign.txt",
        session.pendingError().?,
    );

    session.clearPendingError();
    try std.testing.expectEqual(@as(?[]const u8, null), session.pendingError());
}

test "SessionState pending sounds: same-frame duplicate cues coalesce at the drain" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var session: SessionState = .{};
    // An empty batch drains empty.
    try std.testing.expectEqual(@as(usize, 0), session.drainPendingSounds().len);

    // The salvage-region shape: N identical item cues in one batch.
    const salvage_cue: types.SoundCue = .{ .base = .item_base, .layer = .{ .item = .salvage } };
    session.queueCue(arena.allocator(), salvage_cue);
    session.queueCue(arena.allocator(), salvage_cue);
    session.queueCue(arena.allocator(), salvage_cue);
    // A distinct cue survives (a different layer on the same base is its
    // own cue), and a layer-only cue coalesces against itself alone.
    session.queueCue(arena.allocator(), .{ .base = .item_base, .layer = .{ .item = .upgrade } });
    session.queueCue(arena.allocator(), .{ .layer = .{ .action = .undo } });
    session.queueCue(arena.allocator(), .{ .layer = .{ .action = .undo } });

    const drained = session.drainPendingSounds();
    try std.testing.expectEqual(@as(usize, 3), drained.len);
    // Order preserved, first occurrence wins.
    try std.testing.expect(std.meta.eql(salvage_cue, drained[0]));
    try std.testing.expect(std.meta.eql(
        types.SoundCue{ .base = .item_base, .layer = .{ .item = .upgrade } },
        drained[1],
    ));
    try std.testing.expect(std.meta.eql(
        types.SoundCue{ .layer = .{ .action = .undo } },
        drained[2],
    ));

    // The queue drained: a second drain is empty until re-queued.
    try std.testing.expectEqual(@as(usize, 0), session.drainPendingSounds().len);
    // A re-queue on a LATER frame always plays - the coalescing is
    // per-batch bookkeeping, not a cooldown (no time state anywhere).
    session.queueCue(arena.allocator(), salvage_cue);
    const second = session.drainPendingSounds();
    try std.testing.expectEqual(@as(usize, 1), second.len);
    try std.testing.expect(std.meta.eql(salvage_cue, second[0]));
}

test "SessionState pending error: overwrite replaces the message" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var session: SessionState = .{};
    session.setPendingError(arena.allocator(), "first error");
    session.setPendingError(arena.allocator(), "second error with more detail");

    try std.testing.expectEqualStrings("second error with more detail", session.pendingError().?);
    session.clearPendingError();
}

test "SessionState toast: set stamps the expiry, expire clears after the duration" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var session: SessionState = .{};
    // No toast: expire is a no-op that clears nothing.
    try std.testing.expect(!session.expireToast());

    session.setToast(arena.allocator(), "Imported 12 files");
    try std.testing.expectEqualStrings("Imported 12 files", session.active_toast.?.text);
    // The expiry is stamped against the current clock + the one duration
    // constant, and the appearance forces a render (render gating must
    // not swallow it).
    try std.testing.expectEqual(
        session.session_clock + toast_duration_us,
        session.active_toast.?.expires_at_session_us,
    );
    try std.testing.expect(session.force_render_next);
    // Before the stamp: the toast stays.
    try std.testing.expect(!session.expireToast());

    session.session_clock += toast_duration_us;
    try std.testing.expect(session.expireToast());
    try std.testing.expect(session.active_toast == null);
    // And idempotent thereafter.
    try std.testing.expect(!session.expireToast());
}

test "SessionState toast: single-slot overwrite re-stamps against the current clock" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var session: SessionState = .{};
    session.setToast(arena.allocator(), "first toast");
    session.session_clock += 500_000;
    session.setToast(arena.allocator(), "second toast");

    // The later toast wins (single-slot by design), its expiry stamped
    // against the ADVANCED clock, not the first stamp.
    try std.testing.expectEqualStrings("second toast", session.active_toast.?.text);
    try std.testing.expectEqual(
        session.session_clock + toast_duration_us,
        session.active_toast.?.expires_at_session_us,
    );
    // The first stamp alone does not expire it.
    session.session_clock += 500_000;
    try std.testing.expect(!session.expireToast());

    session.clearToast();
    try std.testing.expect(session.active_toast == null);
}

test "SessionState sound queue: queue + drain returns sounds in order" {
    const allocator = std.testing.allocator;
    var session: SessionState = .{};
    defer session.pending_sounds.deinit(allocator);

    session.queueSound(allocator, .move);
    session.queueSound(allocator, .weapon_base);
    session.queueSound(allocator, .damage);

    const drained = session.drainPendingSounds();
    try std.testing.expectEqual(@as(usize, 3), drained.len);
    try std.testing.expectEqual(types.SoundId.move, drained[0].base.?);
    try std.testing.expectEqual(types.SoundId.weapon_base, drained[1].base.?);
    try std.testing.expectEqual(types.SoundId.damage, drained[2].base.?);
    try std.testing.expect(drained[0].layer == null);

    // A second drain returns empty (the queue was cleared).
    const drained_again = session.drainPendingSounds();
    try std.testing.expectEqual(@as(usize, 0), drained_again.len);
}

test "SessionState sound queue: drained slice stays valid after clear" {
    // Regression: drainPendingSounds must NOT memset the backing bytes
    // before the caller reads them. Zig's clearRetainingCapacity does
    // @memset(items, undefined), which would clobber the returned slice.
    // We reset items.len directly instead. This test guards that.
    const allocator = std.testing.allocator;
    var session: SessionState = .{};
    defer session.pending_sounds.deinit(allocator);

    session.queueSound(allocator, .move);
    session.queueSound(allocator, .damage);

    const drained = session.drainPendingSounds();
    // Read the slice AFTER the drain cleared the queue - the values must
    // still be the originals, not undefined garbage.
    try std.testing.expectEqual(@as(usize, 2), drained.len);
    try std.testing.expectEqual(types.SoundId.move, drained[0].base.?);
    try std.testing.expectEqual(types.SoundId.damage, drained[1].base.?);
}

test "SessionState sound queue: reuse after drain" {
    const allocator = std.testing.allocator;
    var session: SessionState = .{};
    defer session.pending_sounds.deinit(allocator);

    session.queueSound(allocator, .move);
    _ = session.drainPendingSounds();
    session.queueSound(allocator, .stun);

    const drained = session.drainPendingSounds();
    try std.testing.expectEqual(@as(usize, 1), drained.len);
    try std.testing.expectEqual(types.SoundId.stun, drained[0].base.?);
}

test "SessionState sound queue: layered cue queues base + layer together" {
    const allocator = std.testing.allocator;
    var session: SessionState = .{};
    defer session.pending_sounds.deinit(allocator);

    session.queueCue(allocator, .{
        .base = .spell_base,
        .layer = .{ .skill = .worldfire },
    });
    session.queueCue(allocator, .{
        .base = .button_base_up,
        .layer = .{ .action = .skip },
    });
    session.queueCue(allocator, .{
        .base = .item_base,
        .layer = .{ .item = .equip },
    });

    const drained = session.drainPendingSounds();
    try std.testing.expectEqual(@as(usize, 3), drained.len);
    try std.testing.expectEqual(types.SoundId.spell_base, drained[0].base.?);
    try std.testing.expectEqual(types.SkillId.worldfire, drained[0].layer.?.skill);
    try std.testing.expectEqual(types.SoundId.button_base_up, drained[1].base.?);
    try std.testing.expectEqual(types.Action.skip, drained[1].layer.?.action);
    try std.testing.expectEqual(types.SoundId.item_base, drained[2].base.?);
    try std.testing.expectEqual(types.ItemActionSound.equip, drained[2].layer.?.item);
}

// --- replay player-action validation tests ---
//
// The legality checks (bool-returning helpers) are tested directly; the
// `validatePlayerAction` wrapper that formats + @panics is a thin policy
// layer over them (Zig 0.16 has no expectPanics, so the panic path itself
// isn't unit-tested - the logic it wraps is). See DESIGN → Determinism &
// Tiebreaking → Replay VERIFICATION.

const test_harness = @import("test_harness.zig");

test "replay validation: movement legality (reachableTiles)" {
    var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer backing.deinit();
    const arena = backing.allocator();
    var harness = test_harness.Harness.init(arena);

    // Player at (0,0), speed 1. Tiles: (0,0),(1,0),(2,0). With speed 1 only
    // (1,0) is reachable; (2,0) is two steps; (5,5) is off the map.
    const tiles = [_]types.Vector2{ .{ .x = 0, .y = 0 }, .{ .x = 1, .y = 0 }, .{ .x = 2, .y = 0 } };
    const player = types.Entity{ .position = .{ .x = 0, .y = 0 } };
    var history = harness.newHistory(test_harness.levelStateWithEntities(arena, &.{player}, &tiles));

    try std.testing.expect(history.isPlayerMoveLegal(history.current_state.level.?, player, .{ .x = 1, .y = 0 }));
    try std.testing.expect(!history.isPlayerMoveLegal(history.current_state.level.?, player, .{ .x = 2, .y = 0 }));
    try std.testing.expect(!history.isPlayerMoveLegal(history.current_state.level.?, player, .{ .x = 5, .y = 5 }));
}

test "replay validation: skill on bar and off cooldown" {
    var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer backing.deinit();
    const arena = backing.allocator();
    var harness = test_harness.Harness.init(arena);

    // Sword main hand: slot 1 = Slice, slot 2 = Spinblade. No off hand, no
    // utility skills. Chop (axe skill 1) is not on the bar.
    const player = types.Entity{
        .position = .{ .x = 0, .y = 0 },
        .main_hand_weapon = .{ .weapon_type = .sword },
    };
    var history = harness.newHistory(test_harness.levelStateWithEntities(arena, &.{player}, &.{}));

    try std.testing.expect(history.skillOnBarAndOffCooldown(player, .slice));
    try std.testing.expect(!history.skillOnBarAndOffCooldown(player, .chop));

    // Slice on cooldown -> not legal.
    var player_cd = player;
    player_cd.skill_cooldowns.set(.slice, 1);
    try std.testing.expect(!history.skillOnBarAndOffCooldown(player_cd, .slice));
}

test "replay validation: skill target legality (getValidTargets)" {
    var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer backing.deinit();
    const arena = backing.allocator();
    var harness = test_harness.Harness.init(arena);

    // Slice (range 1, targeting): valid targets are hostile entities within
    // Chebyshev 1. Place an enemy at (1,0); (1,0) is valid, (5,5) is not.
    const player = types.Entity{
        .position = .{ .x = 0, .y = 0 },
        .main_hand_weapon = .{ .weapon_type = .sword },
    };
    const enemy = types.Entity{ .position = .{ .x = 1, .y = 0 }, .team = 1, .current_health = 1 };
    var history = harness.newHistory(test_harness.levelStateWithEntities(arena, &.{ player, enemy }, &.{}));

    try std.testing.expect(history.skillTargetLegal(.slice, .{ .x = 1, .y = 0 }));
    try std.testing.expect(!history.skillTargetLegal(.slice, .{ .x = 5, .y = 5 }));
    // Null target on a targeting skill is illegal.
    try std.testing.expect(!history.skillTargetLegal(.slice, null));
    // Non-targeting skill (Spinblade) accepts any target (ignored).
    try std.testing.expect(history.skillTargetLegal(.spinblade, null));
}

test "replay validation: editor_browser toggle legality mirrors the live gate" {
    var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer backing.deinit();
    var harness = test_harness.Harness.init(backing.allocator());
    var history = harness.newHistory(null);

    // The validator's screen set must mirror the live input gate
    // (`editorBrowserReachableScreen`): the browser opens from the main
    // menu and every editor context. A stale screen list here is the
    // record-time legality trap firing on a LEGAL flow (the campaign
    // editor's ctrl+O crash).
    history.current_state.screen = .main_menu;
    try std.testing.expect(history.surfaceToggleLegal(.main_menu, .editor_browser));

    history.current_state.screen = .editor;
    history.current_state.editor = .{};
    try std.testing.expect(history.surfaceToggleLegal(.editor, .editor_browser));
    history.current_state.editor = null;
    try std.testing.expect(!history.surfaceToggleLegal(.editor, .editor_browser));

    history.current_state.screen = .campaign_editor;
    history.current_state.campaign_editor = .{};
    try std.testing.expect(history.surfaceToggleLegal(.campaign_editor, .editor_browser));
    // The hub editor drill-in rides the campaign editor session.
    history.current_state.screen = .hub_editor;
    try std.testing.expect(history.surfaceToggleLegal(.hub_editor, .editor_browser));
    history.current_state.campaign_editor = null;
    try std.testing.expect(!history.surfaceToggleLegal(.campaign_editor, .editor_browser));
    try std.testing.expect(!history.surfaceToggleLegal(.hub_editor, .editor_browser));

    // A screen the browser never opens on stays illegal.
    history.current_state.screen = .level;
    try std.testing.expect(!history.surfaceToggleLegal(.level, .editor_browser));
}

test "isPlayerAction: whitelist accepts player-pushable events" {
    var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer backing.deinit();
    var harness = test_harness.Harness.init(backing.allocator());
    var history = harness.newHistory(null);

    // meta orchestrators
    try std.testing.expect(history.isPlayerAction(.{ .player_input_event = .start_new_game }));
    try std.testing.expect(history.isPlayerAction(.{ .player_input_event = .{ .open_editor = .{ .mission_path = "m" } } }));
    try std.testing.expect(history.isPlayerAction(.{ .player_input_event = .{ .save_game = .{ .save_path = "s" } } }));
    try std.testing.expect(history.isPlayerAction(.{ .player_input_event = .dismiss_mission_complete }));
    try std.testing.expect(history.isPlayerAction(.{ .player_input_event = .{ .player_restart_mission = .{
        .mission_path = "missions/test",
    } } }));
    try std.testing.expect(history.isPlayerAction(.{ .player_input_event = .player_exit_mission }));
    try std.testing.expect(history.isPlayerAction(.{ .player_input_event = .player_exit_to_menu }));
    try std.testing.expect(history.isPlayerAction(.{ .player_input_event = .player_replay_mission }));
    try std.testing.expect(history.isPlayerAction(.{ .player_input_event = .player_continue }));
    // player_skip_level: dev-gated (test build is Debug → dev_mode = true)
    try std.testing.expect(history.isPlayerAction(.{ .player_input_event = .player_skip_level }));

    // player/level/hub events
    try std.testing.expect(history.isPlayerAction(.{ .player_input_event = .swap_hands }));
    try std.testing.expect(history.isPlayerAction(.{ .player_input_event = .{ .player_skip_move = .{} } }));
    try std.testing.expect(history.isPlayerAction(.{ .player_input_event = .player_skip_attack }));
    try std.testing.expect(history.isPlayerAction(.{ .player_input_event = .player_cancel_skill }));
    try std.testing.expect(history.isPlayerAction(.{ .player_input_event = .{ .move_player = .{ .destination = .{ .x = 0, .y = 0 } } } }));
    try std.testing.expect(history.isPlayerAction(.{ .player_input_event = .{ .interact_with_npc = .{ .npc_index = 0 } } }));
}

test "setCompletedMission pairs the payload with the overlay slot" {
    var game_state = GameState{
        .screen = .hub,
        .event_stack = &.{},
        .player_data = .{},
        .camera = null,
        .editor = null,
        .replay_viewer = null,
        .campaign = null,
        .mission = null,
        .level = null,
        .hub = null,
    };
    game_state.setCompletedMission(.{ .name = "pairing", .path = "missions/pairing" });
    try std.testing.expect(game_state.last_completed_mission != null);
    try std.testing.expect(game_state.ui_surfaces.isSurfaceOpen(.mission_complete));
    // The mission surfaces never trip the pause gate (their triggers fire
    // inside handlers - the update-gate trap).
    try std.testing.expect(!game_state.ui_surfaces.anyOverlayOpen());

    game_state.setCompletedMission(null);
    try std.testing.expect(game_state.last_completed_mission == null);
    try std.testing.expect(!game_state.ui_surfaces.isSurfaceOpen(.mission_complete));
}

test "readReconstructionFileOptional: live read + absent marker, replay serve, lazy-disk fallback" {
    var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer backing.deinit();
    var harness = test_harness.Harness.init(backing.allocator());
    var history = harness.newHistory(null);
    // readReconstructionFile* is called from INSIDE a handler (after
    // processEvent incremented the index) - simulate that mid-event
    // position (a fresh history sits at 0 and would underflow).
    history.current_event_index = 1;

    // LIVE: an existing file serves bytes; a missing file returns null and
    // caches the known-absent (empty) marker.
    // Any shipped campaign.txt, DERIVED from the embedded map (authored
    // content - never pinned to a campaign name).
    const campaign_txt_path = try std.fmt.allocPrint(
        backing.allocator(),
        "{s}/campaign.txt",
        .{@import("test_harness.zig").officialCampaignDir(backing.allocator())},
    );
    const existing = try history.readReconstructionFileOptional(campaign_txt_path);
    try std.testing.expect(existing != null);
    try std.testing.expect(existing.?.len > 0);
    const missing = try history.readReconstructionFileOptional("missions/nowhere/level_9.txt");
    try std.testing.expect(missing == null);

    // REPLAY over the cache just built: same event index (the reads above
    // all recorded at the current index), same answers - the marker serves
    // absent deterministically even though the disk state is unchanged
    // (the point is replay never consults the disk here).
    history.replaying = true;
    const replayed_existing = try history.readReconstructionFileOptional(campaign_txt_path);
    try std.testing.expect(replayed_existing != null);
    const replayed_missing = try history.readReconstructionFileOptional("missions/nowhere/level_9.txt");
    try std.testing.expect(replayed_missing == null);
    history.replaying = false;

    // LAZY-DISK fallback (the revalidate shape: empty cache BY DESIGN, the
    // disk read is the point): a fresh event index with no cache entries +
    // the fallback flag on - an existing path serves from disk, a missing
    // one returns null (caching its marker).
    history.reconstruction_disk_fallback = true;
    history.current_event_index += 1;
    const fallback_existing = try history.readReconstructionFileOptional(campaign_txt_path);
    try std.testing.expect(fallback_existing != null);
    const fallback_missing = try history.readReconstructionFileOptional("missions/nowhere/level_9.txt");
    try std.testing.expect(fallback_missing == null);
}

test "isPlayerAction: whitelist rejects machinery events" {
    var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer backing.deinit();
    var harness = test_harness.Harness.init(backing.allocator());
    var history = harness.newHistory(null);

    // meta machinery (handler-pushed, never player-pushed at idle)
    try std.testing.expect(!history.isPlayerAction(.{ .meta_event = .open_main_menu }));
    try std.testing.expect(!history.isPlayerAction(.{ .meta_event = .{ .end_level = .{} } }));
    try std.testing.expect(!history.isPlayerAction(.{ .meta_event = .end_hub }));
    try std.testing.expect(!history.isPlayerAction(.{ .meta_event = .{ .start_mission = .{ .mission_path = "m", .end_hub_id = null } } }));
    try std.testing.expect(!history.isPlayerAction(.{ .meta_event = .{ .start_level = .{ .mission_path = "m", .level_index = 0 } } }));
    try std.testing.expect(!history.isPlayerAction(.{ .meta_event = .{ .wait = .{ .duration_milliseconds = 100 } } }));

    // level machinery (handler-pushed combat/turn-flow)
    try std.testing.expect(!history.isPlayerAction(.{ .level_event = .{ .turn_start = .{ .entity_index = 0 } } }));
    try std.testing.expect(!history.isPlayerAction(.{ .level_event = .{ .turn_end = .{ .entity_index = 0 } } }));
    try std.testing.expect(!history.isPlayerAction(.{ .level_event = .{ .move_entity = .{ .entity_index = 0, .destination = .{ .x = 0, .y = 0 } } } }));
    try std.testing.expect(!history.isPlayerAction(.{ .sub_level_event = .{ .attack = .{ .attacker_index = 0, .defender_index = 1, .outgoing_damage = 5 } } }));

    // player machinery (inventory/gear - handler-pushed via drag, not idle input)
    try std.testing.expect(!history.isPlayerAction(.{ .player_event = .{ .equip_item = .{ .inventory_slot_index = 0, .gear_slot = .amulet } } }));

    // super/editor/sub_level/replay_viewer - all machinery
    try std.testing.expect(!history.isPlayerAction(.{ .super_event = .{ .build_data_from_player = .{ .entity_index = 0 } } }));
}

test "replay validation: hub movement legality (tile membership + NPC occupancy)" {
    // The hub click gate's mirror: any walkable tile is legal (free-form
    // movement, no adjacency), an NPC tile is not, an off-map teleport is
    // not, and the player's own tile is legal (a recorded no-op).
    const tiles = [_]types.Vector2{ .{ .x = 0, .y = 0 }, .{ .x = 1, .y = 0 }, .{ .x = 2, .y = 0 } };
    const npcs = [_]types.NPC{
        .{ .npc_type = .gear_upgrader, .position = .{ .x = 2, .y = 0 } },
    };
    const hub: types.Hub = .{
        .hub_tiles = &tiles,
        .player = .{ .position = .{ .x = 0, .y = 0 } },
        .npcs = &npcs,
    };

    try std.testing.expect(GameStateHistory.isHubMoveLegal(hub, .{ .x = 1, .y = 0 }));
    try std.testing.expect(GameStateHistory.isHubMoveLegal(hub, .{ .x = 0, .y = 0 }));
    try std.testing.expect(!GameStateHistory.isHubMoveLegal(hub, .{ .x = 2, .y = 0 }));
    try std.testing.expect(!GameStateHistory.isHubMoveLegal(hub, .{ .x = 5, .y = 5 }));
}

test "map acting legality: discovered-or-start (the backtrack rule)" {
    // The bool core behind validatePlayerAction's map-acting arms: a hub
    // is travel/click legal when discovered OR the campaign's start hub
    // (the same rule the map view lights hubs by - see DESIGN → Campaigns
    // & the Campaign Editor → Discovery + travel). The ACTIVE-campaign
    // half is pure state; the OTHER-campaign half reads the target's
    // campaign.txt through the reconstruction cache (a never-entered
    // campaign's start hub is only knowable from the file - which is what
    // makes entering a new campaign possible at all).
    var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer backing.deinit();
    var harness = @import("test_harness.zig").Harness.init(backing.allocator());
    var history = harness.newHistory(null);

    const campaign = types.Campaign{
        .uuid = "camp-uuid",
        .start_hub = "start-hub",
    };
    history.current_state.campaign = campaign;
    history.current_state.player_data.discovered_hubs = &.{.{
        .campaign_uuid = "camp-uuid",
        .hub_uuids = &.{"discovered-hub"},
    }};

    // Active campaign (null dir): pure state.
    try std.testing.expect(history.mapHubActingLegal(null, "discovered-hub"));
    try std.testing.expect(history.mapHubActingLegal(null, "start-hub"));
    try std.testing.expect(!history.mapHubActingLegal(null, "undiscovered-hub"));
    // A hub discovered in ANOTHER campaign does not count (the groups
    // scope by campaign uuid).
    history.current_state.player_data.discovered_hubs = &.{.{
        .campaign_uuid = "other-camp",
        .hub_uuids = &.{"discovered-hub"},
    }};
    try std.testing.expect(!history.mapHubActingLegal(null, "discovered-hub"));
    // No campaign loaded (the main menu): nothing is map-acting legal.
    history.current_state.campaign = null;
    try std.testing.expect(!history.mapHubActingLegal(null, "start-hub"));

    // Another campaign: the start hub comes from its campaign.txt (read
    // through the reconstruction cache); an unreadable campaign dir fails
    // CLOSED.
    history.file_source.writeFile(
        "campaigns/other/campaign.txt",
        "Metadata\nfile_format_version 3\ncampaign_uuid other-uuid\nstart_hub other-start\n",
    ) catch @panic("write other campaign");
    // The acting dir is the campaign's addressing root (the full content
    // dir), not a bare name.
    try std.testing.expect(history.mapHubActingLegal("campaigns/other", "other-start"));
    try std.testing.expect(!history.mapHubActingLegal("campaigns/other", "other-undiscovered"));
    try std.testing.expect(!history.mapHubActingLegal("campaigns/nonexistent", "any-hub"));
    // Once the player has discovered a hub in the other campaign (the
    // group exists), that hub is act-legal too - and the group scopes by
    // the file's uuid, not the dir name.
    history.current_state.player_data.discovered_hubs = &.{.{
        .campaign_uuid = "other-uuid",
        .hub_uuids = &.{"other-discovered"},
    }};
    try std.testing.expect(history.mapHubActingLegal("campaigns/other", "other-discovered"));
}

test "isUpgradeLegal: the vendor purchase legality core" {
    var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer backing.deinit();
    var harness = test_harness.Harness.init(backing.allocator());
    var history = harness.newHistory(.{
        .screen = .hub,
        .event_stack = &.{},
        .player_data = .{},
        .camera = null,
        .editor = null,
        .replay_viewer = null,
        .campaign = null,
        .mission = null,
        .level = null,
        .hub = .{ .player = .{
            .main_hand_weapon = .{ .name = "sword", .weapon_type = .sword, .weapon_damage = 3 },
        } },
    });
    const current = &history.current_state;

    // The expected wallet demand, derived from the same price fns the
    // legality reads (no pinned numbers).
    const cost = upgrade.rungCostSplit(
        history.upgrade_model,
        .weapon_damage,
        functions.getSalvageDefinition(
            .{ .weapon = .{ .name = "sword", .weapon_type = .sword, .weapon_damage = 3 } },
            history.salvage_definitions,
        ),
        3,
    );

    // Panel closed: illegal whatever the wallets hold.
    current.player_data.materials = cost;
    try std.testing.expect(!history.isUpgradeLegal(.{ .item = .{ .gear = .main_hand }, .stat = .weapon_damage }));

    // Panel open + exactly the price: legal.
    current.ui_surfaces.openMiddlePanel(.gear_upgrading);
    try std.testing.expect(history.isUpgradeLegal(.{ .item = .{ .gear = .main_hand }, .stat = .weapon_damage }));

    // A wallet one short of the split: illegal.
    current.player_data.materials.subtract(.{ .metal = 1, .wood = 1, .leather = 1, .cloth = 1, .knowledge = 1 });
    try std.testing.expect(!history.isUpgradeLegal(.{ .item = .{ .gear = .main_hand }, .stat = .weapon_damage }));

    // Outside the hub screen: illegal (the vendor panel is hub-only).
    current.player_data.materials = cost;
    current.screen = .level;
    try std.testing.expect(!history.isUpgradeLegal(.{ .item = .{ .gear = .main_hand }, .stat = .weapon_damage }));
    current.screen = .hub;

    // Empty slot, uncarried stat, maxed stat: illegal.
    try std.testing.expect(!history.isUpgradeLegal(.{ .item = .{ .gear = .amulet }, .stat = .spell_damage }));
    try std.testing.expect(!history.isUpgradeLegal(.{ .item = .{ .gear = .main_hand }, .stat = .health_bonus }));
    current.hub.?.player.main_hand_weapon.?.weapon_damage = types.max_weapon_damage;
    try std.testing.expect(!history.isUpgradeLegal(.{ .item = .{ .gear = .main_hand }, .stat = .weapon_damage }));
    current.hub.?.player.main_hand_weapon.?.weapon_damage = 3;

    // Inventory refs: in-range + affordable legal; out-of-range illegal.
    current.hub.?.player.inventory.slots[2] = .{ .weapon = .{ .name = "carried", .weapon_type = .sword, .weapon_damage = 3 } };
    current.player_data.materials.add(cost);
    try std.testing.expect(history.isUpgradeLegal(.{ .item = .{ .inventory = 2 }, .stat = .weapon_damage }));
    try std.testing.expect(!history.isUpgradeLegal(.{ .item = .{ .inventory = types.inventory_slot_count }, .stat = .weapon_damage }));
}

test "isNpcInteractionLegal: the interaction legality core" {
    var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer backing.deinit();
    var harness = test_harness.Harness.init(backing.allocator());
    const npcs = [_]types.NPC{
        .{ .npc_type = .gear_upgrader, .position = .{ .x = 1, .y = 0 } },
        .{ .npc_type = .dream_guide, .position = .{ .x = 2, .y = 0 } },
    };
    var history = harness.newHistory(.{
        .screen = .hub,
        .event_stack = &.{},
        .player_data = .{},
        .camera = null,
        .editor = null,
        .replay_viewer = null,
        .campaign = null,
        .mission = null,
        .level = null,
        .hub = .{ .npcs = &npcs },
    });
    const current = &history.current_state;

    // The vendor: legal.
    try std.testing.expect(history.isNpcInteractionLegal(.{ .npc_index = 0 }));

    // The dream guide: legal too - its consumer (the custom-missions
    // panel) is wired; the click site fires it like the vendor.
    try std.testing.expect(history.isNpcInteractionLegal(.{ .npc_index = 1 }));

    // Out of range / outside the hub screen: rejected.
    try std.testing.expect(!history.isNpcInteractionLegal(.{ .npc_index = 2 }));
    current.screen = .level;
    try std.testing.expect(!history.isNpcInteractionLegal(.{ .npc_index = 0 }));
    current.screen = .hub;
    current.hub = null;
    try std.testing.expect(!history.isNpcInteractionLegal(.{ .npc_index = 0 }));
}

test "replay validation: exit to menu records legally from every exit-path screen" {
    var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer backing.deinit();
    var harness = test_harness.Harness.init(backing.allocator());
    var history = harness.newHistory(null);

    // The options menu offers Exit to Main Menu on every screen except
    // main_menu (options_menu.zig) - the gate's screen set must mirror
    // that exactly. The hub editor drill-in joined the family after the
    // list was written; the record-time trap caught the omission live (a
    // legal exit crashed dev builds - the same class as the campaign
    // editor's ctrl+O gap the browser gate's test names). An illegal
    // screen would PANIC via rejectReplay (the no-expectPanics
    // convention - the legal set is what this pins).
    for ([_]Screen{ .level, .hub, .editor, .campaign_editor, .hub_editor }) |screen| {
        history.current_state.screen = screen;
        history.validatePlayerAction(.{ .player_input_event = .player_exit_to_menu });
    }
}

test "stampPendingAnims: number anims stagger per entity and per material kind" {
    var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer backing.deinit();
    var harness = test_harness.Harness.init(backing.allocator());
    var history = harness.newHistory(null);

    // Same-entity damage numbers stagger 0.125s apart; same-kind material
    // numbers do too; DIFFERENT targets/kinds start immediately.
    for ([_]types.AnimKind{
        .{ .damage_number = .{ .entity_index = 0, .value = 5, .direction = .{ .x = 1, .y = 0 } } },
        .{ .damage_number = .{ .entity_index = 0, .value = 3, .direction = .{ .x = 1, .y = 0 } } },
        .{ .damage_number = .{ .entity_index = 1, .value = 2, .direction = .{ .x = 1, .y = 0 } } },
        .{ .material_number = .{ .kind_index = 0, .delta = 3 } },
        .{ .material_number = .{ .kind_index = 0, .delta = -1 } },
        .{ .material_number = .{ .kind_index = 1, .delta = 2 } },
        .{ .item_icon = .{ .item_tag = .weapon, .weapon_type = .sword } },
        .{ .item_icon = .{ .item_tag = .amulet, .weapon_type = .sword } },
    }) |kind| {
        history.session.queueAnim(backing.allocator(), .{
            .event_index = 0,
            .kind = kind,
            .duration_us = 500_000,
        });
    }
    // A nonzero clock (the production shape - the stagger sentinel treats
    // a stamped start of 0 as "no previous", so at clock 0 the first
    // same-target pair would not stagger; the session clock is > 0 in any
    // real drain).
    history.session.animation_clock = 1_000_000;
    history.session.stampPendingAnims(backing.allocator(), true, 5);

    const anims = history.session.active_anims.items;
    try std.testing.expectEqual(@as(usize, 8), anims.len);
    // Same-entity second hit + same-kind second number stagger 0.125s
    // past the first; the different entity/kind start at the clock.
    const clock: u64 = 1_000_000;
    try std.testing.expectEqual(clock, anims[0].start_clock);
    try std.testing.expectEqual(clock + number_stagger_gap_microseconds, anims[1].start_clock);
    try std.testing.expectEqual(clock, anims[2].start_clock);
    try std.testing.expectEqual(clock, anims[3].start_clock);
    try std.testing.expectEqual(clock + number_stagger_gap_microseconds, anims[4].start_clock);
    try std.testing.expectEqual(clock, anims[5].start_clock);
    // Item icons share ONE queue (the single inventory-button anchor - no
    // target dimension), so consecutive pickups stagger regardless of
    // item identity.
    try std.testing.expectEqual(clock, anims[6].start_clock);
    try std.testing.expectEqual(clock + item_icon_stagger_gap_microseconds, anims[7].start_clock);
    // The fan mirrors the stagger's queue shape: first-in-queue always
    // 0 (canonical), the second +15 - per entity, per kind, and the
    // single item queue alike.
    try std.testing.expectEqual(@as(i32, 0), anims[0].fan_offset_degrees);
    try std.testing.expectEqual(@as(i32, 15), anims[1].fan_offset_degrees);
    try std.testing.expectEqual(@as(i32, 0), anims[2].fan_offset_degrees);
    try std.testing.expectEqual(@as(i32, 0), anims[3].fan_offset_degrees);
    try std.testing.expectEqual(@as(i32, 15), anims[4].fan_offset_degrees);
    try std.testing.expectEqual(@as(i32, 0), anims[5].fan_offset_degrees);
    try std.testing.expectEqual(@as(i32, 0), anims[6].fan_offset_degrees);
    try std.testing.expectEqual(@as(i32, 15), anims[7].fan_offset_degrees);
    // end_clock = start + duration for every anim.
    for (anims) |anim| {
        try std.testing.expectEqual(anim.start_clock + 500_000, anim.end_clock);
    }
}

test "stampPendingAnims: queued anims fan 0, +15, -15 cycling; non-staggered kinds stay canonical" {
    var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer backing.deinit();
    var harness = test_harness.Harness.init(backing.allocator());
    var history = harness.newHistory(null);

    // Five same-entity damage numbers: 0, +15, -15, then the pattern
    // cycles back to 0, +15. Plus a skill icon (non-staggered) that
    // stays at the canonical 0 whatever its queue position.
    for (0..5) |hit| {
        history.session.queueAnim(backing.allocator(), .{
            .event_index = 0,
            .kind = .{ .damage_number = .{
                .entity_index = 3,
                .value = @intCast(hit + 1),
                .direction = .{ .x = 1, .y = 0 },
            } },
            .duration_us = 500_000,
        });
    }
    history.session.queueAnim(backing.allocator(), .{
        .event_index = 0,
        .kind = .{ .skill_icon = .{ .entity_index = 3, .skill_id = .bash } },
        .duration_us = 500_000,
    });
    history.session.animation_clock = 1_000_000;
    history.session.stampPendingAnims(backing.allocator(), true, 5);

    const anims = history.session.active_anims.items;
    try std.testing.expectEqual(@as(usize, 6), anims.len);
    const expected_fans = [_]i32{ 0, 15, -15, 0, 15 };
    for (anims[0..5], expected_fans) |anim, expected| {
        try std.testing.expectEqual(expected, anim.fan_offset_degrees);
    }
    // The non-staggered kind is never fanned.
    try std.testing.expectEqual(@as(i32, 0), anims[5].fan_offset_degrees);
    // The pattern continues across drains WHILE THE STREAM IS LIVE (the
    // five batch members' windows still run at this clock): a sixth hit
    // lands on -15, staggered past the last live member.
    history.session.queueAnim(backing.allocator(), .{
        .event_index = 0,
        .kind = .{ .damage_number = .{
            .entity_index = 3,
            .value = 9,
            .direction = .{ .x = 1, .y = 0 },
        } },
        .duration_us = 500_000,
    });
    history.session.animation_clock = 1_100_000;
    history.session.stampPendingAnims(backing.allocator(), true, 5);
    const sixth = history.session.active_anims.items[6];
    try std.testing.expectEqual(@as(i32, -15), sixth.fan_offset_degrees);
    // Five live members (the batch), so the start spaces past the last:
    // batch starts 1.0M..1.5M; the sixth begins at 1.5M + the gap.
    try std.testing.expectEqual(@as(u64, 1_500_000 + number_stagger_gap_microseconds), sixth.start_clock);

    // EXPIRY releases the queue: past every member's end_clock, a fresh
    // hit starts immediately at the canonical angle (the pre-fix rolling
    // bookkeeping would have kept the phase forever).
    history.session.queueAnim(backing.allocator(), .{
        .event_index = 0,
        .kind = .{ .damage_number = .{
            .entity_index = 3,
            .value = 11,
            .direction = .{ .x = 1, .y = 0 },
        } },
        .duration_us = 500_000,
    });
    history.session.animation_clock = 3_000_000;
    history.session.stampPendingAnims(backing.allocator(), true, 5);
    try std.testing.expectEqual(@as(i32, 0), history.session.active_anims.items[7].fan_offset_degrees);
    try std.testing.expectEqual(@as(u64, 3_000_000), history.session.active_anims.items[7].start_clock);

    // UNDO releases the queue: the projected index drops to/below the
    // members' event index, so the fresh hit stamps immediately +
    // canonical even though its PREDECESSOR - stamped moments ago,
    // clock window still wide open - would otherwise constrain it (the
    // reported bug: an undone pickup stream blocked the re-pickup's
    // icons for the stream's whole remaining duration).
    history.session.queueAnim(backing.allocator(), .{
        .event_index = 0,
        .kind = .{ .damage_number = .{
            .entity_index = 3,
            .value = 12,
            .direction = .{ .x = 1, .y = 0 },
        } },
        .duration_us = 500_000,
    });
    history.session.animation_clock = 3_050_000;
    history.session.stampPendingAnims(backing.allocator(), true, 0);
    try std.testing.expectEqual(@as(i32, 0), history.session.active_anims.items[8].fan_offset_degrees);
    try std.testing.expectEqual(@as(u64, 3_050_000), history.session.active_anims.items[8].start_clock);
}

test "stampPendingAnims: closed inventory anchor purges material numbers, others stay" {
    var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer backing.deinit();
    var harness = test_harness.Harness.init(backing.allocator());
    var history = harness.newHistory(null);

    // A queued material anim + a queued damage anim. The anchor is CLOSED:
    // the material anim is purged before activation, the damage anim
    // activates normally.
    history.session.queueAnim(backing.allocator(), .{
        .event_index = 0,
        .kind = .{ .material_number = .{ .kind_index = 0, .delta = 3 } },
        .duration_us = 500_000,
    });
    history.session.queueAnim(backing.allocator(), .{
        .event_index = 0,
        .kind = .{ .damage_number = .{ .entity_index = 0, .value = 5, .direction = .{ .x = 1, .y = 0 } } },
        .duration_us = 500_000,
    });
    // An item icon is NOT anchored to the closable inventory panel (the
    // bottom bar is always visible in-level) - it survives the closed
    // anchor like the damage number.
    history.session.queueAnim(backing.allocator(), .{
        .event_index = 0,
        .kind = .{ .item_icon = .{ .item_tag = .coat, .weapon_type = .sword } },
        .duration_us = 500_000,
    });
    history.session.stampPendingAnims(backing.allocator(), false, 5);
    try std.testing.expectEqual(@as(usize, 2), history.session.active_anims.items.len);
    try std.testing.expect(history.session.active_anims.items[0].kind == .damage_number);
    try std.testing.expect(history.session.active_anims.items[1].kind == .item_icon);

    // Open anchor: a material anim activates - then the panel closes
    // mid-animation (the next stamp call) and the ACTIVE entry is purged
    // (stop + clear, not merely hide - reopening shows no stale numbers).
    history.session.queueAnim(backing.allocator(), .{
        .event_index = 0,
        .kind = .{ .material_number = .{ .kind_index = 1, .delta = -2 } },
        .duration_us = 500_000,
    });
    history.session.stampPendingAnims(backing.allocator(), true, 5);
    // damage + item_icon (both survive) + the new material number.
    try std.testing.expectEqual(@as(usize, 3), history.session.active_anims.items.len);
    history.session.stampPendingAnims(backing.allocator(), false, 5);
    // The material number is purged again; damage + item_icon remain.
    try std.testing.expectEqual(@as(usize, 2), history.session.active_anims.items.len);
    try std.testing.expect(history.session.active_anims.items[0].kind == .damage_number);
    try std.testing.expect(history.session.active_anims.items[1].kind == .item_icon);

    // The purge releases the queue BY CONSTRUCTION now (the state is
    // derived from the active list): a reopen + fresh same-kind number
    // starts immediately at the canonical angle, inheriting nothing
    // from the pre-close stream.
    history.session.animation_clock = 2_000_000;
    history.session.queueAnim(backing.allocator(), .{
        .event_index = 0,
        .kind = .{ .material_number = .{ .kind_index = 1, .delta = 4 } },
        .duration_us = 500_000,
    });
    history.session.stampPendingAnims(backing.allocator(), true, 5);
    try std.testing.expectEqual(@as(usize, 3), history.session.active_anims.items.len);
    const reopened = history.session.active_anims.items[2];
    try std.testing.expectEqual(@as(u64, 2_000_000), reopened.start_clock);
    try std.testing.expectEqual(@as(i32, 0), reopened.fan_offset_degrees);
}
