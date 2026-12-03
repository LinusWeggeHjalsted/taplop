//! Art asset overview generator - a build tool, never part of the game.
//! `zig build art-report` (wrapped by scripts/art_report.sh) enumerates every
//! sprite id the game can consume and writes art_report.md at the project
//! root: per-id status (shipped / shadowed / MISSING-draws-magenta) plus a
//! size annotation (the resolved art's actual pixel dims, or the expected
//! authoring size for a MISSING id - the artist's canvas number) plus
//! the shipped sprites no shipped content references - entity/decoration
//! sprites are editor palette stock BY DESIGN (every shipped sprite is
//! player-placeable), so unreferenced is not unused. Three machine-walked
//! sources, so new
//! consumption appears automatically - no hand-maintained list to drift:
//!   1. The engine's enums + derivation shapes (skills via ui's
//!      skillIconSpriteId, effect overlays via the definitions' effect_sprite,
//!      items via the Item/WeaponType tags - a mirror of ui's
//!      itemIconSpriteId closed set - and weapons via WeaponType - a mirror
//!      of view.zig's `weapons/{enemy_}?<type>` derivation).
//!   2. Every sprite-id string literal in shipped code under src/ (the
//!      tool's own file excluded; test blocks excluded - fixture ids are
//!      structure-asserted, never loaded, and would put phantom assets on
//!      the shopping list).
//!   3. Every `sprite <stem>` reference in shipped data (levels, hubs,
//!      decorations.txt, editor defaults), mapped by section: Entities ->
//!      entities/, Decorations -> decorations/. (NPCs author `npc_type`,
//!      never a sprite - the NpcType enum walk in Source 1 covers their
//!      art.)
//! Plus one hand-maintained note that is not machine-derivable today -
//! see `manual_notes`. See DESIGN → Testing for why enum/table walks beat
//! coverage matrices; the sound_report.zig pattern throughout.

const std = @import("std");
const types = @import("types.zig");
const lookups = @import("generated_lookups.zig");
const ui = @import("ui.zig");
const persistent_path = @import("persistent_path.zig");

/// The sprite namespaces the game consumes - the first path segment of a
/// sprite id. Everything else under assets/ (audio, fonts) is not a sprite.
const sprite_namespaces = [_][]const u8{
    "entities", "weapons", "items", "skills", "effects", "npcs", "decorations", "ui", "world",
};

/// One consumed sprite id + where the consumption comes from (the report's
/// description column).
const ConsumedEntry = struct {
    id: []const u8,
    description: []const u8,
};

/// Tally of the reported statuses (the tool's stdout summary line).
const ReportCounts = struct {
    shipped: usize = 0,
    shadowed: usize = 0,
    missing: usize = 0,
    orphaned: usize = 0,
};

/// Hand-maintained notes the scanners cannot derive. Each entry retires when
/// its condition lands (the note says which).
const manual_notes = [_][]const u8{
    \\`ui/icon_undo` serves double duty as the redo button's glyph (drawn
    \\flipped); a future `ui/icon_redo` replaces it, at which point this note
    \\and the code alias both retire. Until then `ui/icon_redo` correctly does
    \\not appear as consumed.
    ,
};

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

    // Deduped consumed-id table; first add wins, so the enum walks (run
    // first, with real descriptions) beat the raw literal scan.
    var consumed: std.StringArrayHashMapUnmanaged(ConsumedEntry) = .empty;

    // === Source 1: the engine's enums + derivation shapes ===
    for (std.meta.tags(types.SkillId)) |skill_id| {
        try addConsumed(&consumed, allocator, ui.skillIconSpriteId(skill_id), "skill icon (palette, buttons, tooltips)");
    }
    for (std.meta.tags(types.EffectId)) |effect_id| {
        const definition = lookups.getEffectDefinition(effect_id);
        if (definition.effect_sprite) |sprite| {
            const id = try std.fmt.allocPrint(allocator, "effects/{s}", .{sprite});
            try addConsumed(&consumed, allocator, id, "world overlay for the effect");
        }
        // The UI icon (ui.effectIconSpriteId) is either the caster skill's
        // icon (already covered by the SkillId walk), this same effects/<x>
        // overlay id, or the definition's display name (not a sprite id) -
        // nothing new to add, so it is not called.
    }
    const ItemTag = @typeInfo(types.Item).@"union".tag_type.?;
    for (std.meta.tags(ItemTag)) |item_tag| {
        if (item_tag == .weapon) {
            for (std.meta.tags(types.WeaponType)) |weapon_type| {
                const id = try std.fmt.allocPrint(allocator, "items/{s}", .{@tagName(weapon_type)});
                try addConsumed(&consumed, allocator, id, "weapon item icon");
            }
        } else {
            const id = try std.fmt.allocPrint(allocator, "items/{s}", .{@tagName(item_tag)});
            try addConsumed(&consumed, allocator, id, "item icon");
        }
    }
    for (std.meta.tags(types.WeaponType)) |weapon_type| {
        const id = try std.fmt.allocPrint(allocator, "weapons/{s}", .{@tagName(weapon_type)});
        try addConsumed(&consumed, allocator, id, "player body + weapon art (team 0 uses the plain art)");
        const enemy_id = try std.fmt.allocPrint(allocator, "weapons/enemy_{s}", .{@tagName(weapon_type)});
        try addConsumed(&consumed, allocator, enemy_id, "enemy weapon art (the enemy_ variant)");
    }
    for (std.meta.tags(types.NpcType)) |npc_type| {
        try addConsumed(&consumed, allocator, npc_type.spriteId(), "hub NPC sprite (derives from the type - hub files author npc_type, never a sprite)");
    }

    // === Source 2: sprite-id string literals under src/ ===
    {
        var zig_files: std.ArrayList([]const u8) = .empty;
        try walkFiles(allocator, io, cwd, "src", ".zig", &zig_files);
        for (zig_files.items) |path| {
            // The tool's own literals (manual_notes) would self-report.
            if (std.mem.eql(u8, path, "src/art_report.zig")) continue;
            const bytes = cwd.readFileAlloc(io, path, allocator, .limited(16 * 1024 * 1024)) catch continue;
            try scanSourceLiterals(&consumed, allocator, bytes, path);
        }
    }

    // === Source 3: `sprite <stem>` references in shipped data ===
    {
        var data_files: std.ArrayList([]const u8) = .empty;
        try walkFiles(allocator, io, cwd, "data", ".txt", &data_files);
        for (data_files.items) |path| {
            const bytes = cwd.readFileAlloc(io, path, allocator, .limited(16 * 1024 * 1024)) catch continue;
            try scanDataSpriteLines(&consumed, allocator, bytes, path);
        }
    }

    // === Shipped inventory (for the orphan pass) ===
    var shipped_ids: std.ArrayList([]const u8) = .empty;
    {
        var png_files: std.ArrayList([]const u8) = .empty;
        try walkFiles(allocator, io, cwd, "assets", ".png", &png_files);
        for (png_files.items) |path| {
            if (!std.mem.startsWith(u8, path, "assets/")) continue;
            const id = stripPrefixSuffix(path, "assets/", ".png") orelse continue;
            if (idNamespace(id) == null) continue;
            try shipped_ids.append(allocator, id);
        }
    }

    // === Report assembly ===
    var report: std.ArrayList(u8) = .empty;
    var counts: ReportCounts = .{};

    try report.print(allocator,
        \\# taplop art asset overview
        \\
        \\Auto-generated from the engine's enums, the source tree's sprite-id
        \\literals, and the shipped content's `sprite` references - every
        \\sprite id the game can consume, with status. Regenerate with
        \\`scripts/art_report.sh`.
        \\
        \\**How to add or replace art:** drop a PNG at
        \\`{s}/assets/<id>.png` - the persistent directory overrides the
        \\shipped copy (asset shadowing) and is checked at every launch. Or
        \\place it in the repo's `assets/` tree (shipped) - the game embeds
        \\assets at BUILD time, so a repo copy needs a rebuild to show up.
        \\
        \\**Missing = magenta.** A missing sprite draws a magenta placeholder
        \\at its destination rect (no fallbacks), so the status column is the
        \\complete truth about what is done and what is missing.
        \\
        \\Included consumption sources: engine enums + derivations (skills,
        \\effects, items, weapons), every sprite-id string literal in shipped
        \\code (test blocks excluded - fixture ids are not game consumption),
        \\and every `sprite <stem>` reference in shipped data (levels/hubs/
        \\decorations/editor defaults, mapped by section: Entities ->
        \\entities/, Decorations -> decorations/; NPC art derives from the
        \\NpcType enum walk above).
        \\
        \\Hand-maintained notes (each retires when its condition lands):
        \\
    , .{persistent_dir_path});
    for (manual_notes) |note| {
        try report.print(allocator, "- {s}\n", .{note});
    }

    // The authoring-size conventions (the size annotations' context):
    // the fixed specs the engine enforces on custom art + the icon
    // families' settled conventions, all formatted from the consuming
    // constants so the numbers cannot drift from the code.
    try report.print(allocator,
        \\
        \\## Authoring size conventions
        \\
        \\Sprite art scales to its destination rect at draw time, so a clean
        \\multiple of the listed size stays crisp. The per-id rows below
        \\carry each id's actual dims (shipped / shadowed) or its expected
        \\authoring size (missing - the canvas number).
        \\
        \\- `entities/` + `weapons/` + `npcs/`: exactly {d}x{d} - the fixed
        \\  entity sprite frame (`types.entity_sprite_frame_*`); custom art
        \\  that misses it draws magenta (the render-side dims gate).
        \\- `decorations/`: whole multiples of {d} in both axes (the sprite
        \\  grid tile, `types.sprite_grid_tile_pixels`); each type's dims are
        \\  authored as `pixel_dims` in `data/decorations.txt`.
        \\- `skills/`: {d}x{d} (the bottom bar's skill slot); `items/` +
        \\  `effects/` follow the shipped 128x128 icon convention.
        \\- `world/flag`: a strip of {d} frames at {d}x{d} each;
        \\  `world/flag_pole`: {d}x{d} (`types.flag_frame_*`).
        \\
    , .{
        types.entity_sprite_frame_width,
        types.entity_sprite_frame_height,
        types.sprite_grid_tile_pixels,
        ui.slot_size,
        ui.slot_size,
        types.flag_banner_frame_count,
        types.flag_frame_width,
        types.flag_frame_height,
        types.flag_frame_width,
        types.flag_frame_height,
    });

    // The shopping list first: every MISSING id across all namespaces.
    try report.print(allocator, "\n## MISSING - the shopping list\n\n", .{});
    var missing_count: usize = 0;
    for (sprite_namespaces) |namespace| {
        for (consumedIdsIn(&consumed, allocator, namespace)) |entry| {
            const status = assetStatus(io, cwd, persistent_dir, allocator, entry.id);
            if (status.shipped == null and status.shadowed == null) {
                counts.missing += 1;
                missing_count += 1;
                const size_text = try sizeAnnotation(allocator, entry.id, status);
                try report.print(allocator, "- `assets/{s}.png` - {s} **[MISSING (draws magenta)]** - {s}\n", .{
                    entry.id, entry.description, size_text,
                });
            }
        }
    }
    if (missing_count == 0) {
        try report.print(allocator, "- (nothing missing - every consumed id resolves)\n", .{});
    }

    // Per-namespace sections: every consumed id with its status.
    for (sprite_namespaces) |namespace| {
        const entries = consumedIdsIn(&consumed, allocator, namespace);
        if (entries.len == 0) continue;
        try report.print(allocator, "\n## {s} ({d} consumed)\n\n", .{ namespace, entries.len });
        for (entries) |entry| {
            try reportAsset(allocator, &report, io, cwd, persistent_dir, entry, &counts);
        }
    }

    // Shipped but unreferenced by shipped content: entity/decoration
    // sprites are editor palette stock BY DESIGN (every shipped sprite is
    // player-placeable), so unreferenced is not unused.
    try report.print(allocator, "\n## Shipped but unreferenced by shipped content\n\n", .{});
    try report.print(allocator,
        \\Entity + decoration sprites are editor palette stock BY DESIGN -
        \\every shipped sprite is player-placeable in the editor, so
        \\unreferenced is NOT unused: this section tracks what the official
        \\campaign does not use yet (real content authoring rides the campaign
        \\editor). Other namespaces here are genuinely unreferenced.
        \\
    , .{});
    var orphan_count: usize = 0;
    for (sprite_namespaces) |namespace| {
        var namespace_orphans: std.ArrayList([]const u8) = .empty;
        for (shipped_ids.items) |id| {
            if (!std.mem.eql(u8, idNamespace(id).?, namespace)) continue;
            if (consumed.contains(id)) continue;
            try namespace_orphans.append(allocator, id);
        }
        if (namespace_orphans.items.len == 0) continue;
        orphan_count += namespace_orphans.items.len;
        try report.print(allocator, "\n**{s}:**\n\n", .{namespace});
        for (namespace_orphans.items) |id| {
            try report.print(allocator, "- `assets/{s}.png` - shipped, not referenced by shipped content (editor palette stock)\n", .{id});
        }
    }
    if (orphan_count == 0) {
        try report.print(allocator, "- (every shipped sprite is referenced by shipped content)\n", .{});
    }

    // Stale size-note check (the manual_notes retirement posture,
    // machine-checked): an entry whose id has shipped or shadowed art has
    // nothing left to tell the artist - delete it.
    for (expected_size_notes) |note| {
        const status = assetStatus(io, cwd, persistent_dir, allocator, note.id);
        if (status.shipped != null or status.shadowed != null) {
            std.debug.print("stale size note (art shipped - delete the entry): {s}\n", .{note.id});
        }
    }

    counts.orphaned = orphan_count;
    try cwd.writeFile(io, .{
        .sub_path = "art_report.md",
        .data = report.items,
    });
    std.debug.print(
        "art_report.md written: {d} shipped, {d} shadowed, {d} missing, {d} unreferenced (editor palette stock)\n",
        .{ counts.shipped, counts.shadowed, counts.missing, counts.orphaned },
    );
}

/// Expected authoring size for a MISSING id whose size is not kind-
/// derivable - the ui/world icon families, drawn scaled to their
/// destination rects (no engine spec exists for them). `width`/`height`
/// reference the consuming code constants (via ui's re-exports), so a
/// constant change updates the report; `source` names the constant for
/// the reader's check. Each entry retires when its id ships - the tool
/// warns on stdout when one lingers (the manual_notes retirement posture,
/// made machine-checked).
const ExpectedSizeNote = struct {
    id: []const u8,
    width: i32,
    height: i32,
    source: []const u8,
};

const expected_size_notes = [_]ExpectedSizeNote{
    .{ .id = "ui/close_button", .width = ui.close_button_size, .height = ui.close_button_size, .source = "close_button_size (drawn at the middle-panel header height)" },
    .{ .id = "ui/icon_playtest", .width = ui.top_bar_slot_size, .height = ui.top_bar_slot_size, .source = "top_bar_slot_size (the editor's primary-action cell)" },
    .{ .id = "ui/icon_swap", .width = ui.swap_button_size, .height = ui.swap_button_size, .source = "swap_button_size (the bottom-bar swap button)" },
    .{ .id = "ui/icon_validate", .width = ui.top_bar_slot_size, .height = ui.top_bar_slot_size, .source = "top_bar_slot_size (the editor's primary-action cell)" },
    .{ .id = "ui/icon_world_map", .width = ui.top_bar_slot_size, .height = ui.top_bar_slot_size, .source = "top_bar_slot_size (the top-bar map slot)" },
    .{ .id = "ui/momentum", .width = ui.small_icon_size, .height = ui.small_icon_size, .source = "small_icon_size (the bottom-bar indicator strip)" },
    .{ .id = "world/hub_icon", .width = ui.hub_icon_size, .height = ui.hub_icon_size, .source = "hub_icon_size (the world-map hub marker)" },
};

/// The expected authoring size for a MISSING id: the hand table first
/// (the ui/world icons), then the kind specs the engine itself enforces
/// or the icon families' settled conventions - machine-derived from the
/// consuming constants. Null when nothing knows (the row says so).
fn expectedSizeText(
    allocator: std.mem.Allocator,
    id: []const u8,
) !?[]const u8 {
    for (expected_size_notes) |note| {
        if (std.mem.eql(u8, note.id, id)) {
            return try std.fmt.allocPrint(allocator, "expected {d}x{d} - {s}", .{ note.width, note.height, note.source });
        }
    }
    const namespace = idNamespace(id) orelse return null;
    if (std.mem.eql(u8, namespace, "entities") or
        std.mem.eql(u8, namespace, "weapons") or
        std.mem.eql(u8, namespace, "npcs"))
    {
        return try std.fmt.allocPrint(
            allocator,
            "expected exactly {d}x{d} - the fixed entity sprite frame (types.entity_sprite_frame_*; custom art that misses it draws magenta)",
            .{ types.entity_sprite_frame_width, types.entity_sprite_frame_height },
        );
    }
    if (std.mem.eql(u8, namespace, "decorations")) {
        return try std.fmt.allocPrint(
            allocator,
            "expected a whole multiple of {d} in both axes - the sprite grid tile (types.sprite_grid_tile_pixels); the type's dims are authored as pixel_dims in data/decorations.txt",
            .{types.sprite_grid_tile_pixels},
        );
    }
    if (std.mem.eql(u8, namespace, "skills")) {
        return try std.fmt.allocPrint(
            allocator,
            "expected {d}x{d} - the bottom bar's skill slot (ui.slot_size)",
            .{ ui.slot_size, ui.slot_size },
        );
    }
    return null;
}

/// The row's size annotation: the resolved art's actual pixel dims, or
/// (when MISSING) the expected authoring size - the canvas number the
/// artist draws at.
fn sizeAnnotation(
    allocator: std.mem.Allocator,
    id: []const u8,
    status: AssetStatus,
) ![]const u8 {
    if (status.shipped_dims) |dims| {
        return try std.fmt.allocPrint(allocator, "{d}x{d}", .{ dims.x, dims.y });
    }
    if (status.shadowed_dims) |dims| {
        return try std.fmt.allocPrint(allocator, "{d}x{d} (the shadow copy)", .{ dims.x, dims.y });
    }
    if (try expectedSizeText(allocator, id)) |expected| return expected;
    return "(no recorded size - see the id's draw sites)";
}

/// A PNG's pixel dims from its IHDR (big-endian width/height at byte
/// offset 16/20), or null when unreadable or not a PNG (the report
/// degrades, never crashes). The tool-side twin of loaders' file-private
/// parsePngDimensions - kept local so the tool imports only the surfaces
/// it already reads.
fn pngDims(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    path: []const u8,
) ?types.Vector2 {
    const bytes = dir.readFileAlloc(io, path, allocator, .limited(16 * 1024 * 1024)) catch return null;
    defer allocator.free(bytes);
    if (bytes.len < 24) return null;
    const signature = [_]u8{ 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A };
    if (!std.mem.eql(u8, bytes[0..8], &signature)) return null;
    if (!std.mem.eql(u8, bytes[12..16], "IHDR")) return null;
    return .{
        .x = @intCast(std.mem.readInt(u32, bytes[16..20], .big)),
        .y = @intCast(std.mem.readInt(u32, bytes[20..24], .big)),
    };
}

/// Add a consumed id unless it is already in the table (first add wins -
/// the enum walks run first so their descriptions beat the raw scans).
fn addConsumed(
    consumed: *std.StringArrayHashMapUnmanaged(ConsumedEntry),
    allocator: std.mem.Allocator,
    id: []const u8,
    description: []const u8,
) !void {
    if (consumed.contains(id)) return;
    try consumed.put(allocator, id, .{
        .id = id,
        .description = description,
    });
}

/// Append one asset row with its resolved status + size annotation,
/// bumping the counters.
fn reportAsset(
    allocator: std.mem.Allocator,
    report: *std.ArrayList(u8),
    io: std.Io,
    cwd: std.Io.Dir,
    persistent_dir: ?std.Io.Dir,
    entry: ConsumedEntry,
    counts: *ReportCounts,
) !void {
    const status = assetStatus(io, cwd, persistent_dir, allocator, entry.id);
    const status_text: []const u8 = if (status.shipped != null and status.shadowed != null)
        "shipped + shadowed - shadow wins"
    else if (status.shipped != null)
        "shipped"
    else if (status.shadowed != null)
        "shadowed (persistent-dir override)"
    else
        "MISSING (draws magenta)";
    if (status.shipped != null) counts.shipped += 1;
    if (status.shadowed != null) counts.shadowed += 1;
    const size_text = try sizeAnnotation(allocator, entry.id, status);
    try report.print(allocator, "- `assets/{s}.png` - {s} **[{s}]** - {s}\n", .{
        entry.id, entry.description, status_text, size_text,
    });
}

/// Whether `assets/<id>.png` exists in the shipped tree and/or the
/// persistent-dir shadow (which mirrors the full project-relative path),
/// with the pixel dims of each resolved copy.
const AssetStatus = struct {
    shipped: ?void,
    shadowed: ?void,
    shipped_dims: ?types.Vector2,
    shadowed_dims: ?types.Vector2,
};

fn assetStatus(
    io: std.Io,
    cwd: std.Io.Dir,
    persistent_dir: ?std.Io.Dir,
    allocator: std.mem.Allocator,
    id: []const u8,
) AssetStatus {
    var buffer: [512]u8 = undefined;
    const shipped_path = std.fmt.bufPrint(&buffer, "assets/{s}.png", .{id}) catch unreachable;
    const shipped: ?void = if (isFile(io, cwd, shipped_path)) {} else null;
    const shipped_dims: ?types.Vector2 = if (shipped != null)
        pngDims(io, cwd, allocator, shipped_path)
    else
        null;
    var shadowed: ?void = null;
    var shadowed_dims: ?types.Vector2 = null;
    if (persistent_dir) |dir| {
        if (isFile(io, dir, shipped_path)) shadowed = {};
        if (shadowed != null) shadowed_dims = pngDims(io, dir, allocator, shipped_path);
    }
    return .{ .shipped = shipped, .shadowed = shadowed, .shipped_dims = shipped_dims, .shadowed_dims = shadowed_dims };
}

fn isFile(io: std.Io, dir: std.Io.Dir, path: []const u8) bool {
    const stat = dir.statFile(io, path, .{}) catch return false;
    return stat.kind == .file;
}

/// Scan source bytes for quoted string literals that are sprite ids (a
/// namespace prefix + [a-z0-9_] stem). Literal consumption is the truth for
/// the UI/world icon set - there is no enum to walk. Test blocks are
/// EXCLUDED (they are not game consumption: a test's fixture ids are
/// structure-asserted, never loaded - reporting them would put phantom
/// assets on the shopping list, the custom_fighter/moss_vine class). Zig
/// source is zig-fmt'd, so the exclusion is exact: test declarations are
/// top-level (`test ...` at column 0) and their block closes with a lone
/// `}` at column 0.
fn scanSourceLiterals(
    consumed: *std.StringArrayHashMapUnmanaged(ConsumedEntry),
    allocator: std.mem.Allocator,
    bytes: []const u8,
    path: []const u8,
) !void {
    var skipping_test_block = false;
    var line_iterator = std.mem.splitScalar(u8, bytes, '\n');
    while (line_iterator.next()) |line| {
        if (skipping_test_block) {
            if (std.mem.eql(u8, line, "}")) skipping_test_block = false;
            continue;
        }
        if (std.mem.startsWith(u8, line, "test ")) {
            skipping_test_block = true;
            continue;
        }
        try scanLineLiterals(consumed, allocator, line, path);
    }
}

fn scanLineLiterals(
    consumed: *std.StringArrayHashMapUnmanaged(ConsumedEntry),
    allocator: std.mem.Allocator,
    line: []const u8,
    path: []const u8,
) !void {
    var i: usize = 0;
    while (i < line.len) {
        if (line[i] != '"') {
            i += 1;
            continue;
        }
        const start = i + 1;
        var end = start;
        while (end < line.len and line[end] != '"' and line[end] != '\n') end += 1;
        if (end >= line.len or line[end] != '"') {
            i = start;
            continue;
        }
        const literal = line[start..end];
        if (idNamespace(literal) != null) {
            const description = try std.fmt.allocPrint(allocator, "code-referenced ({s})", .{path});
            try addConsumed(consumed, allocator, literal, description);
        }
        i = end + 1;
    }
}

/// Scan data bytes for `sprite <stem>` lines, mapping the stem to its
/// namespace by the current section header (Entities/Decorations - the
/// parser's section model). Mirrors the loaders' namespace derivation.
fn scanDataSpriteLines(
    consumed: *std.StringArrayHashMapUnmanaged(ConsumedEntry),
    allocator: std.mem.Allocator,
    bytes: []const u8,
    path: []const u8,
) !void {
    var section: []const u8 = "";
    var line_iterator = std.mem.splitScalar(u8, bytes, '\n');
    while (line_iterator.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, "\r\n");
        if (isSectionHeader(line)) {
            section = line;
            continue;
        }
        if (!std.mem.startsWith(u8, line, "sprite ")) continue;
        const stem = std.mem.trim(u8, line["sprite ".len..], " ");
        if (stem.len == 0 or !isStem(stem)) continue;
        const namespace: ?[]const u8 = if (std.mem.eql(u8, section, "Entities"))
            "entities"
        else if (std.mem.eql(u8, section, "Decorations"))
            "decorations"
        else
            null;
        if (namespace == null) continue;
        const id = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ namespace.?, stem });
        const description = try std.fmt.allocPrint(allocator, "content-referenced ({s})", .{path});
        try addConsumed(consumed, allocator, id, description);
    }
}

/// A section header line: a single CamelCase word (the config format - see
/// parser.zig). Length-gated so a lone grid letter can't pose as one.
fn isSectionHeader(line: []const u8) bool {
    if (line.len < 4) return false;
    for (line, 0..) |char, index| {
        if (char < 'A' or char > 'z' or (char > 'Z' and char < 'a')) return false;
        if (index == 0 and char >= 'a') return false;
    }
    return true;
}

fn isStem(stem: []const u8) bool {
    for (stem) |char| {
        if ((char < 'a' or char > 'z') and (char < '0' or char > '9') and char != '_') return false;
    }
    return true;
}

/// The namespace (first path segment) of a sprite id, or null if `id` is
/// not in a sprite namespace or is not id-shaped.
fn idNamespace(id: []const u8) ?[]const u8 {
    const slash = std.mem.indexOfScalar(u8, id, '/') orelse return null;
    const namespace = id[0..slash];
    const stem = id[slash + 1 ..];
    if (stem.len == 0 or !isStem(stem)) return null;
    for (sprite_namespaces) |candidate| {
        if (std.mem.eql(u8, namespace, candidate)) return candidate;
    }
    return null;
}

/// All consumed entries whose id starts with `<namespace>/`, sorted by id -
/// the per-namespace report section + the MISSING walk.
fn consumedIdsIn(
    consumed: *std.StringArrayHashMapUnmanaged(ConsumedEntry),
    allocator: std.mem.Allocator,
    namespace: []const u8,
) []ConsumedEntry {
    var entries: std.ArrayList(ConsumedEntry) = .empty;
    var iterator = consumed.iterator();
    while (iterator.next()) |entry| {
        if (std.mem.startsWith(u8, entry.value_ptr.id, namespace) and
            entry.value_ptr.id.len > namespace.len and
            entry.value_ptr.id[namespace.len] == '/')
        {
            entries.append(allocator, entry.value_ptr.*) catch @panic("OOM");
        }
    }
    std.mem.sort(ConsumedEntry, entries.items, {}, struct {
        fn lessThan(_: void, a: ConsumedEntry, b: ConsumedEntry) bool {
            return std.mem.order(u8, a.id, b.id) == .lt;
        }
    }.lessThan);
    return entries.items;
}

/// Recursively collect file paths under `dir_path` ending with `extension`.
/// Missing/unreadable directories are skipped (the report degrades, never
/// crashes - the `fileExists` discipline).
fn walkFiles(
    allocator: std.mem.Allocator,
    io: std.Io,
    cwd: std.Io.Dir,
    dir_path: []const u8,
    extension: []const u8,
    out: *std.ArrayList([]const u8),
) !void {
    var dir = cwd.openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var iterator = dir.iterate();
    while (iterator.next(io) catch return) |entry| {
        // entry.name dies at the next iteration - allocPrint copies it.
        const child_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir_path, entry.name });
        switch (entry.kind) {
            .directory => try walkFiles(allocator, io, cwd, child_path, extension, out),
            .file => {
                if (std.mem.endsWith(u8, entry.name, extension)) {
                    try out.append(allocator, child_path);
                }
            },
            else => {},
        }
    }
}

/// `path` minus `prefix` and `suffix`, or null if it doesn't carry both.
fn stripPrefixSuffix(path: []const u8, prefix: []const u8, suffix: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, path, prefix)) return null;
    if (!std.mem.endsWith(u8, path, suffix)) return null;
    const inner = path[prefix.len .. path.len - suffix.len];
    if (inner.len == 0) return null;
    return inner;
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
