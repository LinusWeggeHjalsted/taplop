//! The in-game bottom bar: inventory/gear/skills buttons, the health
//! globe, weapon skill slots 1-3, swap, utility skills 4-8, skip - plus
//! the momentum/turn-step/effect indicators.

const std = @import("std");
const types = @import("../types.zig");
const ui_element = @import("element.zig");
const emit = @import("emit.zig");
const tooltip = @import("tooltip.zig");
const state = @import("../state.zig");
const lookups = @import("../generated_lookups.zig");

const Action = types.Action;
const Rectangle = types.Rectangle;
const SkillId = types.SkillId;
const WeaponTypeDefinition = types.WeaponTypeDefinition;
const weapon_type_count = @typeInfo(types.WeaponType).@"enum".field_names.len;
const GameState = state.GameState;
const TooltipRow = ui_element.TooltipRow;
const text = ui_element.text;
const FontMetrics = ui_element.FontMetrics;
const UiElementList = ui_element.UiElementList;
const SlotRef = ui_element.SlotRef;
const Row = ui_element.Row;
const slot_size = ui_element.slot_size;
const ui_gap = ui_element.ui_gap;
const small_icon_size = ui_element.small_icon_size;
const health_globe_ball_size = ui_element.health_globe_ball_size;
const health_globe_border_width = ui_element.health_globe_border_width;
const health_globe_border_height = ui_element.health_globe_border_height;
const swap_button_size = ui_element.swap_button_size;
const bottom_bar_height = ui_element.bottom_bar_height;
const spanRow = tooltip.spanRow;
const emitCenteredNumber = emit.emitCenteredNumber;
const emitCornerNumber = emit.emitCornerNumber;
const emitIconButton = emit.emitIconButton;
const emitSkillButton = emit.emitSkillButton;
const effectIconSpriteId = emit.effectIconSpriteId;
const playerEntity = @import("panels.zig").playerEntity;
const button_background_sprite_id = emit.button_background_sprite_id;
const small_button_background_sprite_id = emit.small_button_background_sprite_id;
const overlay_font_size = emit.overlay_font_size;
const material_count_inset = emit.material_count_inset;
const negative_color = tooltip.negative_color;

/// The weapon-skills sub-bar width: three slots, packed flush (no gap).
const weapon_skills_width = 3 * slot_size;
/// The utility-skills sub-bar width: five slots, packed flush (no gap).
const utility_skills_width = 5 * slot_size;

/// The number of occupied inventory slots - the inventory button's
/// tooltip count.
fn occupiedInventorySlotCount(inventory: types.Inventory) u32 {
    var count: u32 = 0;
    for (inventory.slots) |slot| {
        if (slot != null) count += 1;
    }
    return count;
}

/// Every inventory slot occupied - the condition for the inventory
/// button's full marker.
fn inventoryIsFull(inventory: types.Inventory) bool {
    return occupiedInventorySlotCount(inventory) == types.inventory_slot_count;
}

/// The bottom bar's layout rect: one horizontally-centered row anchored
/// to the bottom edge of `screen`, `bottom_bar_height` tall. `in_level`
/// adds the skip button's slot to the width (levels are the only screen
/// with the skip button). SHARED - the bar build renders from it, and the
/// item-icon pickup anims anchor to its first cell (the inventory
/// button), so the anim and its anchor can't drift (the
/// `inventoryMaterialSidebarOrigin` precedent: one helper, two
/// consumers). See DESIGN → Animation.
pub fn bottomBarRect(screen: Rectangle, in_level: bool) Rectangle {
    // The health globe cell is wider than slot_size to fit its border at
    // native size (297 vs 256) - the border is authored wider than a slot, so
    // the cell matches it rather than letting the border overhang into the
    // gaps (which crowded the neighbors - see health_globe_border_width).
    const content_width = slot_size * 3 // inventory, gear, skills
    + health_globe_border_width // health (wider than a slot)
    + weapon_skills_width + swap_button_size + utility_skills_width + (if (in_level) slot_size else 0) // skip (levels only)
    + ui_gap * (if (in_level) @as(i32, 7) else @as(i32, 6)); // gaps between the 8 / 7 top-level cells
    return screen.placeBottomCenter(content_width, bottom_bar_height, 0);
}

/// The bottom bar: one horizontally-centered row anchored to the bottom
/// of `screen`, laid out left-to-right as
///   inventory, gear, skills, health, weapon-skills, swap, utility-skills, skip
/// with `ui_gap` between top-level items. The two skill sub-bars pack
/// their buttons flush (no gap). Skip appears only in levels. The bar has
/// no background of its own - it is purely a layout region.
pub fn buildBottomBar(
    elements: *UiElementList,
    allocator: std.mem.Allocator,
    font_metrics: FontMetrics,
    screen: Rectangle,
    game_state: *const GameState,
    weapon_type_definitions: *const [weapon_type_count]WeaponTypeDefinition,
    active_theme: types.ActiveColorTheme,
    player_color_index: u32,
    /// The slot currently being dragged from, if any. Suppresses the source
    /// skill's render so it reads as "in flight". Passed to `emitSkillButton`.
    drag_source: ?SlotRef,
) !void {
    const player = playerEntity(game_state) orelse return;
    const in_level = game_state.screen == .level;
    // The skill awaiting target confirmation (player_prepare_skill set it;
    // confirm/cancel/clear_prepared_skill clears it). Null in a hub (no
    // level) or when no skill is prepared. Used to highlight its slot.
    const prepared_skill: ?SkillId = if (in_level) blk: {
        if (game_state.level) |level| break :blk level.prepared_skill;
        break :blk null;
    } else null;

    // Player-gradient colors for the bottom bar elements.
    const p = active_theme.player_gradient.colors;
    const c_btn = p[@min(@as(u32, 4), types.gradient_color_count - 1)]; // inventory/gear/skills: 4
    const c_globe_bg = p[@min(@as(u32, 5), types.gradient_color_count - 1)]; // health bg: 5
    const c_globe_fill = p[@min(@as(u32, 1), types.gradient_color_count - 1)]; // health fill: 1
    const c_border = p[@min(@as(u32, 3), types.gradient_color_count - 1)]; // border/skill bg/turn/momentum: 3
    const c_icon = p[@min(@as(u32, 1), types.gradient_color_count - 1)]; // skill/skip/swap icon: 1
    const c_button_bg = p[@min(@as(u32, 5), types.gradient_color_count - 1)]; // skip + swap button bg: 5
    _ = player_color_index; // UI uses fixed indices, not the player's chosen index

    const bar = bottomBarRect(screen, in_level);
    var row = Row.init(bar.position(), bottom_bar_height, ui_gap);

    // Panel toggle buttons. The inventory button additionally wears a
    // red outlined "!" in its bottom-left corner while the inventory is
    // FULL - the at-a-glance "pickup will leave loot behind" warning
    // (the unlearned-tome "!" is the marker precedent; drawn after the
    // button so it sits on top, non-blocking so hover reaches the
    // button's own tooltip).
    const toggles = [_]struct { sprite: []const u8, action: Action, label: []const u8 }{
        .{ .sprite = "ui/icon_inventory", .action = .toggle_inventory, .label = "Inventory" },
        .{ .sprite = "ui/icon_gear", .action = .toggle_gear, .label = "Gear" },
        .{ .sprite = "ui/icon_skills", .action = .toggle_skills, .label = "Skills" },
    };
    for (toggles) |toggle| {
        const cell = row.next(slot_size);
        // The inventory button's header carries the item count (n/total,
        // the total DERIVED from the slot-count constant, not hand-written).
        const header_text: []const u8 = if (toggle.action == .toggle_inventory)
            try std.fmt.allocPrint(
                allocator,
                "Inventory {d}/{d}",
                .{ occupiedInventorySlotCount(player.inventory), types.inventory_slot_count },
            )
        else
            toggle.label;
        try elements.append(allocator, .{ .button = .{
            .sprite_id = toggle.sprite,
            .screen_position = cell.position(),
            .action = toggle.action,
            .color = c_btn,
            .tooltip = .{ .header = try spanRow(allocator, text(header_text)) },
        } });
        if (toggle.action == .toggle_inventory and inventoryIsFull(player.inventory)) {
            try elements.append(allocator, .{
                .text_label = .{
                    .text = "!",
                    // Bottom-left corner, the corner-label convention - inset
                    // from the edges, bottom-aligned (statNumberPosition's
                    // shape; computed inline because that helper hardcodes
                    // the 48px material-count font size).
                    .screen_position = .{
                        .x = cell.x + material_count_inset,
                        .y = cell.y + slot_size - overlay_font_size - material_count_inset,
                    },
                    .color = negative_color,
                    .font_size = overlay_font_size,
                    .outlined = true,
                    .blocks_input = false,
                },
            });
        }
    }

    // Health globe (vertical fill).
    const health_cell = row.next(health_globe_border_width);
    // One flat white ball serves as both background and fill; tint reads
    // them as depleted vs current health. Rendered at the ball's native
    // (downscaled) size, centered in the cell so it sits inside the border.
    const ball = health_cell.placeCenter(health_globe_ball_size, health_globe_ball_size);
    try elements.append(allocator, .{ .fill_sprite = .{
        .background_sprite_id = "ui/health_globe",
        .fill_sprite_id = "ui/health_globe",
        .screen_position = ball.position(),
        .width = health_globe_ball_size,
        .height = health_globe_ball_size,
        .fill_fraction = if (player.getEffectiveMaxHealth() == 0)
            0
        else
            @as(f32, @floatFromInt(player.current_health)) /
                @as(f32, @floatFromInt(player.getEffectiveMaxHealth())),
        .fill_direction = .up,
        .background_color = c_globe_bg,
        .fill_color = c_globe_fill,
        .tooltip = .{ .header = try spanRow(allocator, text(
            try std.fmt.allocPrint(allocator, "{d} / {d} health", .{ player.current_health, player.getEffectiveMaxHealth() }),
        )) },
    } });
    // Stylized border drawn over the globe at its native size, centered on the
    // cell (co-registered with the ball). Slightly wider than the cell, so it
    // overhangs horizontally. Hover passes through to the globe.
    const border = health_cell.placeCenter(health_globe_border_width, health_globe_border_height);
    try elements.append(allocator, .{ .image = .{
        .sprite_id = "ui/health_globe_border",
        .screen_position = border.position(),
        .width = health_globe_border_width,
        .height = health_globe_border_height,
        .color = c_border,
        .blocks_input = false,
    } });

    // Current-health number centered on the ball, outlined for readability
    // over the fill. Passes hover through to the globe (the tooltip shows
    // `current / max`). Drawn AFTER the border so it sits on top of both.
    {
        const health_text = try std.fmt.allocPrint(allocator, "{d}", .{player.current_health});
        const label_width = font_metrics.measureSpanWidth(text(health_text), overlay_font_size);
        const label_box = ball.placeCenter(label_width, overlay_font_size);
        try elements.append(allocator, .{ .text_label = .{
            .text = health_text,
            .screen_position = label_box.position(),
            .font_size = overlay_font_size,
            .outlined = true,
            .blocks_input = false,
        } });
    }

    // Weapon skills sub-bar (slots 1-3, packed flush).
    const weapon_sub_bar = row.next(weapon_skills_width);
    {
        var inner = Row.init(weapon_sub_bar.position(), bottom_bar_height, 0);
        var slot: u8 = 1;
        while (slot <= 3) : (slot += 1) {
            // Weapon-skill slots are derived from the equipped weapon - not
            // reorderable, so no drag ref.
            try emitSkillButton(elements, allocator, font_metrics, inner.next(slot_size), slot, player, weapon_type_definitions, c_border, c_icon, prepared_skill, active_theme.darkest, null, drag_source);
        }
    }

    // Weapon swap button (128, centered vertically in its cell) - the
    // layered icon-button treatment: small-button background + the swap
    // icon on top (the small-button class migration; was the bare icon as
    // the button, border-tinted).
    {
        const cell = row.next(swap_button_size);
        try emitIconButton(
            elements,
            allocator,
            cell.placeCenter(swap_button_size, swap_button_size),
            small_button_background_sprite_id,
            "ui/icon_swap",
            .swap_weapons,
            .{ .header = try spanRow(allocator, text("Swap weapons")) },
            c_button_bg,
            c_icon,
            false,
            null,
        );
    }

    // Utility skills sub-bar (slots 4-8, packed flush).
    const utility_sub_bar = row.next(utility_skills_width);
    {
        var inner = Row.init(utility_sub_bar.position(), bottom_bar_height, 0);
        var slot: u8 = 4;
        while (slot <= 8) : (slot += 1) {
            // Utility-skill slots are reorderable by drag: ref = skill_bar
            // index 0-4 (slot 4 → index 0, ..., slot 8 → index 4).
            try emitSkillButton(elements, allocator, font_metrics, inner.next(slot_size), slot, player, weapon_type_definitions, c_border, c_icon, prepared_skill, active_theme.darkest, .{ .skill_bar = @as(u32, slot - 4) }, drag_source);
        }
    }

    // Skip button - levels only.
    var skip_cell: ?Rectangle = null;
    if (in_level) {
        const cell = row.next(slot_size);
        skip_cell = cell;
        try emitIconButton(
            elements,
            allocator,
            cell,
            button_background_sprite_id,
            "ui/icon_skip",
            .skip,
            .{ .header = try spanRow(allocator, text("Skip turn step")) },
            c_button_bg,
            c_icon,
            false,
            null,
        );
    }

    // --- Indicators above the bar (flush, 128×128) - the dedicated strip
    // between the middle panels' bottom edge and the bar top (the panels
    // are top-anchored with the inventory grid's exact-fit height; see
    // `middle_panel_height`). Flush, not gapped: the strip is exactly one
    // icon tall. ---

    // Momentum: centered above the health globe (levels only).
    if (in_level) {
        const momentum_cell = health_cell
            .placeTopCenter(small_icon_size, small_icon_size, 0)
            .translate(0, -small_icon_size);
        try elements.append(allocator, .{ .image = .{
            .sprite_id = "ui/momentum",
            .screen_position = momentum_cell.position(),
            .width = small_icon_size,
            .height = small_icon_size,
            .color = c_border,
            .tooltip = .{
                .header = try spanRow(allocator, text(
                    try std.fmt.allocPrint(allocator, "{d} momentum", .{player.momentum}),
                )),
                .body = try allocator.dupe(TooltipRow, &.{
                    try spanRow(allocator, text(
                        try std.fmt.allocPrint(allocator, "+{d} damage", .{player.getConvertedMomentum()}),
                    )),
                }),
            },
        } });
        try emitCenteredNumber(elements, allocator, font_metrics, momentum_cell, player.momentum, overlay_font_size);
    }

    // Active effects: flush 128 grid spanning the skill bars, filling
    // right-to-left (oldest rightmost) then wrapping upward.
    if (player.active_effects.len > 0) {
        const span_right = utility_sub_bar.right();
        const span_width = utility_sub_bar.right() - weapon_sub_bar.x;
        const columns = @max(1, @divFloor(span_width, small_icon_size));
        const bottom_row_top = bar.y - small_icon_size;
        for (player.active_effects, 0..) |effect, index| {
            const ordinal: i32 = @intCast(index);
            const column = @mod(ordinal, columns);
            const grid_row = @divFloor(ordinal, columns);
            const cell: Rectangle = .{
                .x = span_right - (column + 1) * small_icon_size,
                .y = bottom_row_top - grid_row * small_icon_size,
                .width = small_icon_size,
                .height = small_icon_size,
            };
            const definition = lookups.getEffectDefinition(effect.effect_id);
            try elements.append(allocator, .{ .image = .{
                .sprite_id = effectIconSpriteId(effect.effect_id, definition),
                .screen_position = cell.position(),
                .width = small_icon_size,
                .height = small_icon_size,
                .color = c_icon,
                .tooltip = .{
                    .header = try spanRow(allocator, text(definition.name)),
                    .body = try allocator.dupe(TooltipRow, &.{
                        try spanRow(allocator, text(definition.description)),
                        try spanRow(allocator, text(
                            try std.fmt.allocPrint(allocator, "Current duration {d}", .{effect.duration}),
                        )),
                    }),
                },
            } });
            try emitCornerNumber(elements, allocator, font_metrics, cell, effect.duration, null);
        }
    }

    // Turn-step icons: move + attack above the skip button (levels only),
    // combined width equal to the skip button. The current phase is
    // highlighted; neither is highlighted during enemy turns.
    if (skip_cell) |skip| {
        const turn_phase = if (game_state.level) |level| level.turn_phase else null;
        const strip: Rectangle = .{
            .x = skip.x,
            .y = bar.y - small_icon_size,
            .width = skip.width,
            .height = small_icon_size,
        };
        var inner = Row.init(strip.position(), small_icon_size, 0);
        const move_cell = inner.next(small_icon_size);
        const attack_cell = inner.next(small_icon_size);
        try elements.append(allocator, .{ .image = .{
            .sprite_id = "ui/turn_move",
            .screen_position = move_cell.position(),
            .width = small_icon_size,
            .height = small_icon_size,
            .color = c_border,
            .highlighted = turn_phase == .player_move,
            .tooltip = .{ .header = try spanRow(allocator, text("Move step")) },
        } });
        try elements.append(allocator, .{ .image = .{
            .sprite_id = "ui/turn_attack",
            .screen_position = attack_cell.position(),
            .width = small_icon_size,
            .height = small_icon_size,
            .color = c_border,
            .highlighted = turn_phase == .player_attack,
            .tooltip = .{ .header = try spanRow(allocator, text("Attack step")) },
        } });
    }
}

test "buildBottomBar: red outlined \"!\" on the inventory button while the inventory is full" {
    // The full-inventory warning marker: the unlearned-tome "!" is the
    // precedent (a corner marker, outlined, non-blocking so the button's
    // own tooltip survives). Style contract: the health globe's font
    // size, the shared negative (red) color, drawn AFTER the button so
    // it sits on top. Expected position DERIVED from the emitted button
    // element's own cell (not re-derived layout math). The inverse: any
    // free slot and no label in the whole bar reads "!".
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const black: types.Color = .{ .r = 0, .g = 0, .b = 0 };
    const theme: types.ActiveColorTheme = .{
        .lightest = black,
        .darkest = black,
        .world_gradient = .{ .colors = @splat(black) },
        .enemy_gradient = .{ .colors = @splat(black) },
        .player_gradient = .{ .colors = @splat(black) },
    };
    const metrics = FontMetrics{ .base_size = 100, .advances = @as([95]i32, @splat(50)) };
    const weapon_definitions: [weapon_type_count]types.WeaponTypeDefinition = @splat(.{
        .skill_1 = .slice,
        .skill_2 = .slice,
        .skill_3 = .slice,
    });
    const screen = Rectangle{
        .x = 0,
        .y = 0,
        .width = types.reference_width,
        .height = types.reference_height,
    };

    // Build the bar once per inventory state; returns the element list
    // (allocated in the arena) for assertion.
    const buildForInventory = struct {
        fn call(
            test_allocator: std.mem.Allocator,
            test_theme: types.ActiveColorTheme,
            test_metrics: FontMetrics,
            test_screen: Rectangle,
            definitions: *const [weapon_type_count]types.WeaponTypeDefinition,
            slots: [types.inventory_slot_count]?types.Item,
        ) !UiElementList {
            const entities = try test_allocator.dupe(types.Entity, &.{
                .{ .inventory = .{ .slots = slots } },
            });
            const game_state: GameState = .{
                .screen = .level,
                .event_stack = &.{},
                .player_data = .{},
                .camera = null,
                .editor = null,
                .replay_viewer = null,
                .campaign = null,
                .mission = null,
                .level = .{ .level_tiles = &.{}, .entities = entities },
                .hub = null,
            };
            var elements: UiElementList = .empty;
            try buildBottomBar(
                &elements,
                test_allocator,
                test_metrics,
                test_screen,
                &game_state,
                definitions,
                test_theme,
                0,
                null,
            );
            return elements;
        }
    }.call;

    // Full inventory: every slot carries an item.
    const full_slots: [types.inventory_slot_count]?types.Item = @splat(.{ .amulet = .{} });
    const elements = try buildForInventory(
        allocator,
        theme,
        metrics,
        screen,
        &weapon_definitions,
        full_slots,
    );

    // The inventory button's own cell - the first toggle button emitted.
    var inventory_button: ?ui_element.Button = null;
    var inventory_button_index: usize = 0;
    for (elements.items, 0..) |element, index| switch (element) {
        .button => |button| {
            if (button.action == .toggle_inventory) {
                inventory_button = button;
                inventory_button_index = index;
            }
        },
        else => {},
    };
    try std.testing.expect(inventory_button != null);

    // The header carries the count (total DERIVED from the slot-count
    // constant - the tooltip can't drift from a grid resize).
    const full_header = try std.fmt.allocPrint(
        allocator,
        "Inventory {d}/{d}",
        .{ types.inventory_slot_count, types.inventory_slot_count },
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        inventory_button.?.tooltip.?.header.?.len,
    );
    try std.testing.expectEqualStrings(full_header, inventory_button.?.tooltip.?.header.?[0].text);

    // Exactly one "!" label, styled + placed per the marker contract.
    var marker_count: usize = 0;
    for (elements.items, 0..) |element, index| switch (element) {
        .text_label => |label| {
            if (!std.mem.eql(u8, label.text, "!")) continue;
            marker_count += 1;
            try std.testing.expectEqual(negative_color, label.color);
            try std.testing.expectEqual(overlay_font_size, label.font_size);
            try std.testing.expect(label.outlined);
            try std.testing.expect(!label.blocks_input);
            const expected_position = types.ScreenPosition{
                .x = inventory_button.?.screen_position.x + material_count_inset,
                .y = inventory_button.?.screen_position.y + inventory_button.?.height - overlay_font_size - material_count_inset,
            };
            try std.testing.expectEqual(expected_position, label.screen_position);
            // Drawn after the button so the marker sits on top.
            try std.testing.expect(index > inventory_button_index);
        },
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 1), marker_count);

    // One free slot: no label in the whole bar reads "!", and the header
    // count reflects the vacancy.
    var not_full_slots = full_slots;
    not_full_slots[0] = null;
    const empty_marker_elements = try buildForInventory(
        allocator,
        theme,
        metrics,
        screen,
        &weapon_definitions,
        not_full_slots,
    );
    var not_full_button: ?ui_element.Button = null;
    for (empty_marker_elements.items) |element| switch (element) {
        .text_label => |label| try std.testing.expect(!std.mem.eql(u8, label.text, "!")),
        .button => |button| {
            if (button.action == .toggle_inventory) not_full_button = button;
        },
        else => {},
    };
    const not_full_header = try std.fmt.allocPrint(
        allocator,
        "Inventory {d}/{d}",
        .{ types.inventory_slot_count - 1, types.inventory_slot_count },
    );
    try std.testing.expectEqualStrings(
        not_full_header,
        not_full_button.?.tooltip.?.header.?[0].text,
    );
}
