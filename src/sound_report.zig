//! Sound asset overview generator - a build tool, never part of the game.
//! `zig build sound-report` (wrapped by scripts/sound_report.sh) walks the
//! engine's own enums (SoundId / SkillId / Action / ItemActionSound) and
//! writes two artifacts at the project root, both from the SAME collected
//! walk so they can never disagree: `sound_report.md` (the human-facing
//! inventory - EVERY wired sound path, its status against the shipped
//! assets + the persistent-dir shadows, what triggers it) and
//! `sound_report.json` (a machine-readable mirror of the same list for
//! external tooling - the sound designer's Max/MSP patch consumes it).
//! Enum-keyed so new skills/actions/bases appear automatically - no
//! hand-maintained list to drift. See DESIGN → Audio (layered cues).

const std = @import("std");
const types = @import("types.zig");
const file_source = @import("file_source.zig");
const lookups = @import("generated_lookups.zig");
const persistent_path = @import("persistent_path.zig");

/// The report's sections - the markdown emitter walks the enum's field
/// order, so collection order and section order stay locked together.
const SoundCategory = enum {
    music,
    base,
    one_shot,
    skill_layer,
    button_layer,
    item_layer,
};

/// What actually plays for an asset: the persistent-dir shadow wins over a
/// shipped file at runtime, so `shadowed` outranks `shipped` when both
/// exist (the raw extensions stay available as separate fields).
const AssetPlayStatus = enum {
    shipped,
    shadowed,
    missing,
};

/// One reported sound asset, fully derived (statuses probed, stem cut
/// from the path) - both renderers read these fields, nothing recomputes
/// per output format.
const SoundAsset = struct {
    /// Project-relative, extension-less - `.wav`/`.ogg` both resolve at
    /// runtime (`.wav` tried first); the exact drop-in location for asset
    /// shadowing.
    path: []const u8,
    /// `path`'s basename (no directory, no extension) - the asset's name.
    stem: []const u8,
    category: SoundCategory,
    /// Which base cue this asset layers over (null for one-shots, the
    /// bases themselves, and music).
    base: ?[]const u8 = null,
    /// The human description (what triggers the sound).
    description: []const u8,
    status: AssetPlayStatus,
    /// Which extension resolved in the shipped `assets/` tree (null =
    /// not shipped).
    shipped_ext: ?[]const u8 = null,
    /// Which extension resolved in the persistent dir - a shadow that
    /// overrides the shipped copy at runtime (null = no shadow).
    shadowed_ext: ?[]const u8 = null,
};

/// The authored half of a SoundAsset: what the enum walks know before the
/// file probing happens. `appendAsset` derives the rest.
const SoundAssetSpec = struct {
    path: []const u8,
    category: SoundCategory,
    base: ?[]const u8 = null,
    description: []const u8,
};

/// Tally of the reported statuses (the tool's stdout summary line).
const ReportCounts = struct {
    shipped: usize = 0,
    shadowed: usize = 0,
    missing: usize = 0,
};

/// Where an asset's files were found: which extension resolved in the
/// shipped `assets/` tree and which in the persistent dir (`.wav`/`.ogg`;
/// null = no file there). A persistent-dir copy wins over a shipped one at
/// runtime - see DESIGN → File System & IO → Modding by shadowing.
const AssetStatus = struct {
    shipped_ext: ?[]const u8 = null,
    shadowed_ext: ?[]const u8 = null,
};

/// The audio extensions in runtime lookup order - shared with the
/// FileSource (the single source of the `.wav`-first policy).
const audio_extensions = file_source.FileSource.audio_file_extensions;

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var threaded_io = std.Io.Threaded.init(allocator, .{});
    defer threaded_io.deinit();
    const io = threaded_io.io();
    const cwd = std.Io.Dir.cwd();

    const persistent_dir_path = try resolvePersistentPath(allocator);
    const persistent_dir: ?std.Io.Dir = cwd.openDir(io, persistent_dir_path, .{
        .access_sub_paths = true,
    }) catch null;
    defer if (persistent_dir) |dir| std.Io.Dir.close(dir, io);

    var assets: std.ArrayList(SoundAsset) = .empty;
    try collectAssets(allocator, &assets, cwd, persistent_dir, io);

    var report: std.ArrayList(u8) = .empty;
    try renderMarkdown(allocator, &report, assets.items, persistent_dir_path);
    try cwd.writeFile(io, .{
        .sub_path = "sound_report.md",
        .data = report.items,
    });

    const json = try renderJson(allocator, assets.items);
    try cwd.writeFile(io, .{
        .sub_path = "sound_report.json",
        .data = json,
    });

    var counts: ReportCounts = .{};
    for (assets.items) |asset| {
        if (asset.shipped_ext != null) counts.shipped += 1;
        if (asset.shadowed_ext != null) counts.shadowed += 1;
        if (asset.status == .missing) counts.missing += 1;
    }
    std.debug.print(
        "sound_report.md + sound_report.json written: {d} shipped, {d} shadowed, {d} missing\n",
        .{ counts.shipped, counts.shadowed, counts.missing },
    );
}

/// The one walk both artifacts render from: every wired sound, in section
/// order (music stack, SoundId bases + one-shots, skill layers, button
/// layers, item layers).
fn collectAssets(
    allocator: std.mem.Allocator,
    assets: *std.ArrayList(SoundAsset),
    cwd: std.Io.Dir,
    persistent_dir: ?std.Io.Dir,
    io: std.Io,
) !void {
    try appendAsset(allocator, assets, cwd, persistent_dir, io, .{
        .path = "assets/audio/music/ambient",
        .category = .music,
        .description = "the always-on base track, plays everywhere",
    });
    var layer_index: usize = 1;
    while (layer_index <= types.max_music_layers) : (layer_index += 1) {
        try appendAsset(allocator, assets, cwd, persistent_dir, io, .{
            .path = try std.fmt.allocPrint(
                allocator,
                "assets/audio/music/ambient_layer_{d}",
                .{layer_index},
            ),
            .category = .music,
            .description = try std.fmt.allocPrint(
                allocator,
                "intensity layer {d} - on while {d}+ enemies are aggro'd",
                .{ layer_index, layer_index },
            ),
        });
    }

    for (std.meta.tags(types.SoundId)) |sound| {
        const is_base = isBase(sound);
        try appendAsset(allocator, assets, cwd, persistent_dir, io, .{
            .path = try std.fmt.allocPrint(allocator, "assets/audio/sfx/{s}", .{@tagName(sound)}),
            .category = if (is_base) .base else .one_shot,
            .description = if (is_base) baseDescription(sound) else oneShotDescription(sound),
        });
    }

    for (std.meta.tags(types.SkillId)) |skill_id| {
        const base_name = if (lookups.getSkillDefinition(skill_id)) |definition|
            @tagName(types.skillTypeBaseSound(definition.skill_type))
        else
            "<unknown base>";
        try appendAsset(allocator, assets, cwd, persistent_dir, io, .{
            .path = try std.fmt.allocPrint(allocator, "assets/audio/sfx/skills/{s}_layer", .{@tagName(skill_id)}),
            .category = .skill_layer,
            .base = base_name,
            .description = try std.fmt.allocPrint(allocator, "the {s} skill - plays over {s}", .{ @tagName(skill_id), base_name }),
        });
    }

    for (std.meta.tags(types.Action)) |action| {
        if (types.actionSoundUnwired(action)) continue;
        const note: []const u8 = if (types.actionIsSkillSlot(action))
            "skill slot - prepare/unprepare feedback (the cast itself plays the skill cue)"
        else
            "fires on the button release + the keybind, when the action does something";
        try appendAsset(allocator, assets, cwd, persistent_dir, io, .{
            .path = try std.fmt.allocPrint(allocator, "assets/audio/sfx/buttons/{s}_layer", .{@tagName(action)}),
            .category = .button_layer,
            .base = "button_base_up",
            .description = try std.fmt.allocPrint(allocator, "`{s}` - {s}", .{ @tagName(action), note }),
        });
    }

    for (std.meta.tags(types.ItemActionSound)) |item_action| {
        try appendAsset(allocator, assets, cwd, persistent_dir, io, .{
            .path = try std.fmt.allocPrint(allocator, "assets/audio/sfx/items/{s}_layer", .{@tagName(item_action)}),
            .category = .item_layer,
            .base = "item_base",
            .description = itemActionDescription(item_action),
        });
    }
}

/// Probe one spec's statuses + derive its stem, appending the complete
/// asset. The single derivation site for the values both renderers read.
fn appendAsset(
    allocator: std.mem.Allocator,
    assets: *std.ArrayList(SoundAsset),
    cwd: std.Io.Dir,
    persistent_dir: ?std.Io.Dir,
    io: std.Io,
    spec: SoundAssetSpec,
) !void {
    const probed = assetStatus(io, cwd, persistent_dir, spec.path);
    const stem = if (std.mem.lastIndexOfScalar(u8, spec.path, '/')) |slash|
        spec.path[slash + 1 ..]
    else
        spec.path;
    try assets.append(allocator, .{
        .path = spec.path,
        .stem = stem,
        .category = spec.category,
        .base = spec.base,
        .description = spec.description,
        .status = playStatus(probed),
        .shipped_ext = probed.shipped_ext,
        .shadowed_ext = probed.shadowed_ext,
    });
}

/// Render the human-facing markdown inventory from the collected walk.
fn renderMarkdown(
    allocator: std.mem.Allocator,
    report: *std.ArrayList(u8),
    assets: []const SoundAsset,
    persistent_dir_path: []const u8,
) !void {
    try report.print(allocator,
        \\# taplop sound asset overview
        \\
        \\Auto-generated from the engine's enums - every wired sound is listed,
        \\and new skills/actions appear here automatically. Regenerate with
        \\`scripts/sound_report.sh` (the same walk also writes
        \\`sound_report.json`, a machine-readable mirror of this list for
        \\tooling - paths, categories, statuses, layer bases).
        \\
        \\**How to add or replace a sound:** place a file at
        \\`{s}/<path>` - the persistent directory overrides the shipped copy
        \\(asset shadowing). Both `.wav` and `.ogg` are accepted (`.wav` is
        \\looked up first). A layer file dropped mid-session plays on the next
        \\cast/click without relaunching; bases and music load at launch.
        \\
        \\**Silence = not authored yet.** There are NO fallbacks: a missing
        \\base or layer plays nothing, so this file's status column is the
        \\complete truth about what is done and what is missing.
        \\
        \\Every layered trigger plays TWO files at once: a category `_base`
        \\plus a specific `_layer`. Which half is percussive vs ambient is a
        \\per-family authoring choice - the names don't presume it.
        \\
    , .{persistent_dir_path});
    for (std.meta.tags(SoundCategory)) |category| {
        try report.print(allocator, "\n## {s}\n", .{markdownSectionTitle(category)});
        if (try markdownSectionProse(allocator, category)) |prose| {
            try report.appendSlice(allocator, prose);
        }
        for (assets) |asset| {
            if (asset.category != category) continue;
            const status_text = try statusString(allocator, asset);
            try report.print(allocator, "- `{s}` - {s} **[{s}]**\n", .{
                asset.path,
                asset.description,
                status_text,
            });
        }
    }
}

/// The JSON rendering of one asset. The mirror's consumer (the sound
/// designer's Max/MSP tooling) wants plain strings everywhere - no JSON
/// nulls (his patch chokes on them, so optionals render as "blank") and
/// every asset carries a `working_path` slot he fills in himself while
/// working.
const JsonAsset = struct {
    path: []const u8,
    stem: []const u8,
    category: SoundCategory,
    base: []const u8,
    description: []const u8,
    status: AssetPlayStatus,
    shipped_ext: []const u8,
    shadowed_ext: []const u8,
    working_path: []const u8 = "blank",
};

/// Render the machine-readable mirror (std.json, indent_2): the same
/// collected walk with statuses as clean enums and paths relative to the
/// repo root. Repo-relative BY DESIGN - the musician's persistent-dir
/// path differs per machine/OS, and human prose lives in the markdown.
/// Optional fields render as the string "blank" (not JSON null) and each
/// asset carries a `working_path` placeholder the designer fills in -
/// see `JsonAsset`.
fn renderJson(allocator: std.mem.Allocator, assets: []const SoundAsset) ![]u8 {
    var json_assets: std.ArrayList(JsonAsset) = .empty;
    defer json_assets.deinit(allocator);
    for (assets) |asset| {
        try json_assets.append(allocator, .{
            .path = asset.path,
            .stem = asset.stem,
            .category = asset.category,
            .base = asset.base orelse "blank",
            .description = asset.description,
            .status = asset.status,
            .shipped_ext = asset.shipped_ext orelse "blank",
            .shadowed_ext = asset.shadowed_ext orelse "blank",
        });
    }
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const document = .{
        .accepted_formats = audio_extensions,
        .max_music_layers = types.max_music_layers,
        .assets = json_assets.items,
    };
    try std.json.Stringify.value(document, .{ .whitespace = .indent_2 }, &out.writer);
    try out.writer.writeByte('\n');
    return out.toOwnedSlice();
}

/// The runtime play status of a probed asset: a persistent-dir shadow
/// overrides the shipped file, so `shadowed` wins when both exist.
fn playStatus(probed: AssetStatus) AssetPlayStatus {
    if (probed.shadowed_ext != null) return .shadowed;
    if (probed.shipped_ext != null) return .shipped;
    return .missing;
}

/// The report row's status text: `shipped (.ogg)`, `shadowed (.wav)`,
/// both (shadow wins), or `MISSING (silent)` - the extensions show WHICH
/// file resolves, since `.wav` and `.ogg` are both accepted.
fn statusString(allocator: std.mem.Allocator, asset: SoundAsset) ![]const u8 {
    if (asset.shipped_ext == null and asset.shadowed_ext == null)
        return "MISSING (silent)";
    if (asset.shipped_ext) |shipped_ext| {
        if (asset.shadowed_ext) |shadowed_ext| {
            return std.fmt.allocPrint(
                allocator,
                "shipped ({s}) + shadowed ({s}) - shadow wins",
                .{ shipped_ext, shadowed_ext },
            );
        }
        return std.fmt.allocPrint(allocator, "shipped ({s})", .{shipped_ext});
    }
    return std.fmt.allocPrint(
        allocator,
        "shadowed ({s})",
        .{asset.shadowed_ext.?},
    );
}

/// The markdown section heading text per category.
fn markdownSectionTitle(category: SoundCategory) []const u8 {
    return switch (category) {
        .music => "Music (looping streams)",
        .base => "Bases (the category layer of a layered cue)",
        .one_shot => "One-shot event sounds (played alone, no layer)",
        .skill_layer => "Skill layers (played over the skill-type base on every cast)",
        .button_layer => "Button layers (played over button_base_up when the action fires)",
        .item_layer => "Item layers (played over item_base)",
    };
}

/// The per-section prose between heading and rows (null = none). Each
/// non-null result opens with a blank line after the heading and ends
/// with a single newline - rows follow directly.
fn markdownSectionProse(allocator: std.mem.Allocator, category: SoundCategory) !?[]const u8 {
    return switch (category) {
        .music => try std.fmt.allocPrint(allocator,
            \\
            \\One layer fades in per aggro'd enemy (~1s crossfade), in order -
            \\write as many as you like, up to {d}. ALL stems (base included)
            \\must be identical-length, sample-aligned loops (one DAW session).
            \\
        , .{types.max_music_layers}),
        .button_layer =>
        \\
        \\Keyboard-triggered actions play the layer alone (no click sounds).
        \\Skill-slot actions fire their layer on prepare/unprepare only - the
        \\auto-fire cast plays the full skill cue instead.
        \\
        \\NOT listed (deliberately unwired - a dropped layer file would not
        \\play): the zoom keys + cursor keys (the wheel/mouse paths carry no
        \\sound; keys shouldn't be noisier), error-scroll ticks,
        \\`dump_event_log` + `skip_level` (dev tools), `confirm` (the
        \\simulated tile click plays the move/skill sounds instead).
        \\
        ,
        else => null,
    };
}

/// Probe each source for `path_without_extension` in the runtime lookup
/// order (`.wav` first) and record which extension resolved where.
fn assetStatus(
    io: std.Io,
    cwd: std.Io.Dir,
    persistent_dir: ?std.Io.Dir,
    path_without_extension: []const u8,
) AssetStatus {
    var status: AssetStatus = .{};
    if (foundExtension(io, cwd, path_without_extension)) |extension| {
        status.shipped_ext = extension;
    }
    if (persistent_dir) |dir| {
        if (foundExtension(io, dir, path_without_extension)) |extension| {
            status.shadowed_ext = extension;
        }
    }
    return status;
}

/// The first accepted extension of `path_without_extension` that exists in
/// `dir`, or null. Any stat error counts as "not there" (the report
/// degrades, never crashes - the `fileExists` discipline).
fn foundExtension(
    io: std.Io,
    dir: std.Io.Dir,
    path_without_extension: []const u8,
) ?[]const u8 {
    for (audio_extensions) |extension| {
        var buffer: [512]u8 = undefined;
        const path = std.fmt.bufPrint(&buffer, "{s}{s}", .{
            path_without_extension,
            extension,
        }) catch continue;
        _ = dir.statFile(io, path, .{}) catch continue;
        return extension;
    }
    return null;
}

/// The per-OS persistent data directory: the SHARED resolution site
/// (persistent_path.zig - the same fn native.zig rides, so the default
/// exists once), fed from the environment. The tool reads `$TAPLOP_DATA`
/// or the platform default. libc is linked (see build.zig), so
/// `std.c.getenv` is available - the native.zig discipline.
fn resolvePersistentPath(allocator: std.mem.Allocator) ![]u8 {
    return persistent_path.resolvePersistentPath(
        allocator,
        @import("builtin").target.os.tag,
        .{
            .taplop_data = getenvSlice("TAPLOP_DATA"),
            .home = getenvSlice("HOME"),
            .xdg_data_home = getenvSlice("XDG_DATA_HOME"),
            .localappdata = getenvSlice("LOCALAPPDATA"),
            .userprofile = getenvSlice("USERPROFILE"),
        },
    );
}

/// getenv as a proper slice (NUL stripped); null when unset.
fn getenvSlice(name: [*:0]const u8) ?[]const u8 {
    const value = std.c.getenv(name) orelse return null;
    return std.mem.sliceTo(value, 0);
}

/// Whether a `SoundId` is a layered-cue BASE (vs a plain one-shot) - splits
/// the report's SoundId walk into the two sections.
fn isBase(sound: types.SoundId) bool {
    return switch (sound) {
        .weapon_base,
        .spell_base,
        .cantrip_base,
        .enchantment_base,
        .curse_base,
        .item_base,
        .button_base_down,
        .button_base_up,
        => true,
        else => false,
    };
}

/// What each base plays on. THE doc for base semantics (single place).
fn baseDescription(sound: types.SoundId) []const u8 {
    return switch (sound) {
        .weapon_base => "every weapon-skill cast",
        .spell_base => "every spell cast",
        .cantrip_base => "every cantrip cast",
        .enchantment_base => "every enchantment cast",
        .curse_base => "every curse cast",
        .item_base => "every equip / salvage / learn / upgrade action",
        .button_base_down => "every button press (never layered)",
        .button_base_up => "every button release, except skill slots",
        else => "",
    };
}

/// What each one-shot plays on. THE doc for one-shot semantics (single
/// place).
fn oneShotDescription(sound: types.SoundId) []const u8 {
    return switch (sound) {
        .move => "every entity move (player + enemies)",
        .damage => "every attack that lands (per hit)",
        .collision => "a knockback slams the target into something",
        .pickup => "items picked up from the ground",
        .swap_skill => "utility-skill slot drag-swap (the skills panel)",
        .defeat => "the player dies",
        .mission_completion => "the final level of a mission completes",
        .heal => "a heal is applied",
        .stun => "a stun takes effect",
        .knockback => "a knockback pushes the target",
        .retreat => "a forced retreat pushes the target back",
        .death => "an enemy dies",
        .level_complete => "a non-final level completes",
        .aggro => "an enemy notices you (per newly-aggro'd enemy)",
        else => "",
    };
}

/// What each item-action layer plays on.
fn itemActionDescription(item_action: types.ItemActionSound) []const u8 {
    return switch (item_action) {
        .equip => "an item is equipped",
        .salvage => "an item is salvaged",
        .learn_skill => "a skill tome is learned",
        .upgrade => "an item stat is upgraded (hub vendor purchase)",
    };
}
