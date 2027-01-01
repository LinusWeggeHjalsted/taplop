//! Utility-skill policy - the single source for which skills are legal on
//! the utility bar: anything but weapon skills (spells, cantrips,
//! enchantments, curses). Weapon skills belong to the equipped weapon's
//! three slots, never the bar. Read by the parsers (a weapon skill in
//! slot_4..8, inside a skill tome, or in UnlockedSkills is warned +
//! dropped), the editor (the picker's option list + commit validation),
//! and the player equip path. Also the bar's no-duplicate machinery:
//! `findUtilitySkillSlot` is the shared duplicate search (the live drag +
//! editor commit convert a found duplicate into a swap; the loaders clear
//! later duplicates keep-first; the picker marks on-bar cells with it).
//! See DESIGN → Architecture (the equipped_utility_skills invariants) and
//! DESIGN → Architecture → Level Editor → Editor UI layout → Inspector
//! fields.

const std = @import("std");
const types = @import("types.zig");
const lookups = @import("generated_lookups.zig");

/// Whether `skill_id` may occupy a utility bar slot. A skill without a
/// definition is not offerable (false).
pub fn isUtilitySkill(skill_id: types.SkillId) bool {
    const definition = lookups.getSkillDefinition(skill_id) orelse return false;
    return definition.skill_type != .weapon_skill;
}

/// Every utility-eligible skill, in enum order - the picker's option list
/// (and any future "what can be a tome" check). Comptime-evaluated: the
/// skill definitions are comptime-known, so new skills join automatically.
pub const utility_skill_ids: []const types.SkillId = build: {
    var ids: []const types.SkillId = &.{};
    for (@typeInfo(types.SkillId).@"enum".field_names) |field_name| {
        const skill_id: types.SkillId = @field(types.SkillId, field_name);
        if (isUtilitySkill(skill_id)) {
            ids = ids ++ [_]types.SkillId{skill_id};
        }
    }
    break :build ids;
};

/// The first bar slot already holding `skill_id`, if any - the duplicate
/// search shared by every no-duplicate enforcement site: the live drag
/// path + the editor commit (both convert the found duplicate into a
/// swap), the load repairs (keep-first dedup: a match at a lower index
/// than the slot under repair is an earlier occurrence to keep), and the
/// editor picker's on-bar marking. Returns the lowest matching index.
pub fn findUtilitySkillSlot(
    slots: []const ?types.SkillId,
    skill_id: types.SkillId,
) ?u32 {
    for (slots, 0..) |slot, index| {
        if (slot) |slot_skill| if (slot_skill == skill_id) return @intCast(index);
    }
    return null;
}

/// Whether `slots[index]` holds a skill that already appears at a LOWER
/// index - the later occurrence a keep-first load repair clears (the
/// live drag path + the editor commit convert duplicates to swaps, so
/// only hand-authored files can reach the repair).
pub fn isLaterDuplicateUtilityBarSlot(
    slots: []const ?types.SkillId,
    index: usize,
) bool {
    const skill_id = slots[index] orelse return false;
    const first_index = findUtilitySkillSlot(slots, skill_id) orelse return false;
    return first_index < index;
}

test "utility-skill policy: weapon skills excluded, the rest eligible" {
    try std.testing.expect(!isUtilitySkill(.slice));
    try std.testing.expect(!isUtilitySkill(.spinblade));
    try std.testing.expect(isUtilitySkill(.blink));
    try std.testing.expect(isUtilitySkill(.stone_form));
    // No snapshot count - the list grows with every new spell/cantrip/
    // enchantment/curse, and a hardcoded number was churn on every landing.
    // The structural coverage (one picker cell per offered skill) lives in
    // the editor skill-picker test, derived from this same list.
    for (utility_skill_ids) |skill_id| {
        try std.testing.expect(isUtilitySkill(skill_id));
    }
}

test "findUtilitySkillSlot: lowest match wins, nulls skipped, absent is null" {
    // The two-blink input is illegal bar state - deliberately so: the
    // load dedup consumes exactly this shape (a later slot whose skill
    // has an earlier occurrence), and lowest-index-wins is the contract.
    const slots = [types.utility_skill_count]?types.SkillId{
        null, .blink, null, .stone_form, .blink,
    };
    try std.testing.expectEqual(@as(?u32, 1), findUtilitySkillSlot(&slots, .blink));
    try std.testing.expectEqual(@as(?u32, 3), findUtilitySkillSlot(&slots, .stone_form));
    try std.testing.expectEqual(@as(?u32, null), findUtilitySkillSlot(&slots, .meditate));
}

test "isLaterDuplicateUtilityBarSlot: only later occurrences are duplicates" {
    const slots = [types.utility_skill_count]?types.SkillId{
        .blink, .blink, null, .stone_form, .blink,
    };
    try std.testing.expect(!isLaterDuplicateUtilityBarSlot(&slots, 0));
    try std.testing.expect(isLaterDuplicateUtilityBarSlot(&slots, 1));
    try std.testing.expect(!isLaterDuplicateUtilityBarSlot(&slots, 2)); // null
    try std.testing.expect(!isLaterDuplicateUtilityBarSlot(&slots, 3));
    try std.testing.expect(isLaterDuplicateUtilityBarSlot(&slots, 4));
}
