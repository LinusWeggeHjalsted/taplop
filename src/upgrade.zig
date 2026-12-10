//! The upgrade price model (DESIGN → Gear Upgrading): the shared 10-slot
//! cost curve, the per-capacity rung slicing, the per-stat multiplier,
//! and the salvage-ratio split of a rung's cost across material wallets.
//! Pure integer/rational arithmetic over the session-resident
//! `types.UpgradeModel` + `SalvageDefinition` - no floats (the
//! gameplay-integers rule), no allocation. The design-time audit script
//! re-derives the demand curve for tuning (see TODO → Gear Upgrading).

const std = @import("std");
const types = @import("types.zig");

const UpgradeModel = types.UpgradeModel;
const ItemStatField = types.ItemStatField;
const SalvageDefinition = types.SalvageDefinition;

const material_type_count = @typeInfo(types.MaterialType).@"enum".field_names.len;

/// The curve's slot count - the c_1..c_10 ladder every stat's upgrade
/// cost is sliced from. Structural: the scale factor of the 10-max
/// capacities (`itemStatMax`); the slicing below assumes it.
const curve_slot_count: u32 = 10;

/// An inclusive 1-based curve slot range.
const RungSlotRange = struct {
    lo: u32,
    hi: u32,
};

/// The 1-based curve slots covered by rung `value` → value+1 of a stat
/// with capacity `maximum` (DESIGN → Gear Upgrading → The cost curve):
/// the FIRST rung takes slot 1 alone (every stat's 0→1 costs exactly
/// c_1 - the cheap first point), and the remaining 9 slots spread over
/// the remaining M−1 rungs as evenly as possible, the odd slots on the
/// LAST rungs (the tail premium). The three shipped capacities:
///
///   M=10: 1,1,1,1,1,1,1,1,1,1   (rung v→v+1 costs c_(v+1))
///   M=5:  1,2,2,2,3              (rung m→m+1 costs c_(2m+1)+c_(2m+2),
///                                 final rung the triple c_8+c_9+c_10)
///   M=2:  1,9                    (speed 0→1 trivial, 1→2 the rest)
///
/// Every capacity's rungs partition slots 1..10 exactly, so every stat
/// costs the same total (Σc_i) from 0 to max regardless of capacity -
/// the invariant the audit's demand curve leans on.
fn rungSlotRange(maximum: u32, value: u32) RungSlotRange {
    if (value == 0) return .{ .lo = 1, .hi = 1 };
    if (value >= maximum) @panic("upgrade rung beyond the stat max");
    var lo: u32 = 2;
    var rung: u32 = 1;
    while (rung < value) : (rung += 1) lo += tailRungSlotCount(maximum, rung);
    const count = tailRungSlotCount(maximum, value);
    return .{ .lo = lo, .hi = lo + count - 1 };
}

/// The slot count of tail rung `rung` (1..M−1): the 9 slots after the
/// first rung spread over M−1 rungs as evenly as possible, the odd
/// slots on the last rungs.
fn tailRungSlotCount(maximum: u32, rung: u32) u32 {
    const tail_rungs = maximum - 1;
    const base_count: u32 = 9 / tail_rungs;
    const extra_count: u32 = 9 % tail_rungs;
    return base_count + @intFromBool(rung > tail_rungs - extra_count);
}

/// The exact cost in parts of curve slots [lo, hi]: the stat's
/// multiplier applied to Σ c_i over the range, with c_i = base ·
/// g^(i−1) and g = growth thousandths / 1000. Computed as one exact
/// rational over the common denominator 1000^(curve_slot_count),
/// round-half-up - saturating multiplies throughout, so a degenerate
/// hand-built model saturates to an unaffordable price rather than
/// overflowing (bound-admissible growth keeps every term inside u128;
/// the saturation path only fires on deliberately extreme configs).
fn curveSlotRangeCostParts(
    model: UpgradeModel,
    stat: ItemStatField,
    range: RungSlotRange,
) u64 {
    const max_exponent: u32 = curve_slot_count - 1;

    // The common-denominator sum: slot i contributes
    // g^(i−1) · 1000^(max_exponent − (i−1)) over 1000^max_exponent, so
    // every slot's term is an exact u128 integer.
    var scaled_sum: u128 = 0;
    var slot: u32 = range.lo;
    while (slot <= range.hi) : (slot += 1) {
        const exponent: u32 = slot - 1;
        var growth_power: u128 = 1;
        var compoundings: u32 = 0;
        while (compoundings < exponent) : (compoundings += 1) {
            growth_power *|= model.curve_growth_thousandths;
        }
        var scale: u128 = 1;
        var scalings: u32 = 0;
        while (scalings < max_exponent - exponent) : (scalings += 1) {
            scale *|= 1000;
        }
        scaled_sum +|= growth_power *| scale;
    }

    // The multiplier's thousandths add one more 1000 to the denominator.
    const multiplier: u128 = model.stat_multiplier_thousandths[@backingInt(stat)];
    const raw_numerator: u128 = @as(u128, model.curve_base_parts) *| multiplier *| scaled_sum;
    var raw_denominator: u128 = 1;
    var denominator_scalings: u32 = 0;
    while (denominator_scalings <= max_exponent) : (denominator_scalings += 1) {
        raw_denominator *|= 1000;
    }

    // Round-half-up. The u64 clamp is checked BEFORE the doubling: a
    // saturated numerator is astronomically beyond any u64 price (the
    // raw rational is at most u128-scaled, the denominator 1000^10), so
    // it clamps straight to unaffordable rather than overflowing the
    // 2*raw arithmetic.
    if (raw_numerator >= std.math.maxInt(u128) / 2) {
        return std.math.maxInt(u64);
    }
    const total: u128 = (2 * raw_numerator + raw_denominator) / (2 * raw_denominator);
    return @intCast(total);
}

/// The per-rung cost of v → v+1 in parts: the curve slots the rung
/// covers at the stat's capacity, times the stat's multiplier
/// (DESIGN → Gear Upgrading → The cost curve). Prices key on the current
/// value ALONE - starter gear and drops pre-pay the slots below where
/// they sit (found gear is pre-bought rungs).
pub fn rungCostTotalParts(
    model: UpgradeModel,
    stat: ItemStatField,
    current_value: u32,
) u64 {
    const range = rungSlotRange(types.itemStatMax(stat), current_value);
    return curveSlotRangeCostParts(model, stat, range);
}

/// The rung cost split across wallets in the salvage ratio: floor each
/// material's exact share of the (integer) budget, then hand the
/// difference to the largest fractional remainders, ties broken by
/// `MaterialType` order (deterministic - DESIGN → Gear Upgrading → The
/// cost curve, the integer-rounding rule). Materials absent from the
/// salvage split cost nothing.
pub fn rungCostSplit(
    model: UpgradeModel,
    stat: ItemStatField,
    salvage: SalvageDefinition,
    current_value: u32,
) types.Materials {
    var cost: types.Materials = .{};
    const budget = rungCostTotalParts(model, stat, current_value);
    if (budget == 0 or salvage.splits.len == 0) return cost;

    // Aggregate the split entries per material (a duplicated material
    // line in a salvage definition just adds to that material's share).
    var per_material_parts: [material_type_count]u64 = @splat(0);
    var ratio_total: u64 = 0;
    for (salvage.splits) |split| {
        per_material_parts[@backingInt(split.material)] += split.parts;
        ratio_total += split.parts;
    }
    if (ratio_total == 0) return cost;

    // Floor each carrying material's exact share of the budget (u128:
    // the budget and the per-material ratio parts are both u64, so the
    // product can exceed it).
    var parts: [material_type_count]u64 = @splat(0);
    var distributed: u64 = 0;
    for (0..material_type_count) |ordinal| {
        const share: u128 = @as(u128, budget) * per_material_parts[ordinal];
        parts[ordinal] = @intCast(share / ratio_total);
        distributed += parts[ordinal];
    }

    // The remainder count is always below the number of carrying
    // materials (each floor loses under one part), so one extra per
    // material suffices. Award by largest fractional remainder
    // (budget·parts mod ratio_total), ties by material order - the
    // first ordinal with a strictly greater remainder wins a tie, and
    // the scan visits ordinals in order.
    var awarded: [material_type_count]bool = @splat(false);
    var remaining = budget - distributed;
    while (remaining > 0) : (remaining -= 1) {
        var best_ordinal: usize = 0;
        var best_remainder: u64 = 0;
        var found = false;
        for (0..material_type_count) |ordinal| {
            if (awarded[ordinal] or per_material_parts[ordinal] == 0) continue;
            const remainder: u128 = (@as(u128, budget) * per_material_parts[ordinal]) % ratio_total;
            if (!found or remainder > best_remainder) {
                found = true;
                best_ordinal = ordinal;
                best_remainder = @intCast(remainder);
            }
        }
        if (!found) break;
        awarded[best_ordinal] = true;
        parts[best_ordinal] += 1;
    }

    for (0..material_type_count) |ordinal| {
        const bounded = std.math.cast(u32, parts[ordinal]) orelse std.math.maxInt(u32);
        switch (@as(types.MaterialType, @fromBackingInt(@intCast(ordinal)))) {
            .wood => cost.wood +|= bounded,
            .metal => cost.metal +|= bounded,
            .leather => cost.leather +|= bounded,
            .cloth => cost.cloth +|= bounded,
            .knowledge => cost.knowledge +|= bounded,
        }
    }
    return cost;
}

/// Whether `materials` covers `cost` wallet by wallet.
pub fn canAffordMaterials(
    materials: types.Materials,
    cost: types.Materials,
) bool {
    return materials.wood >= cost.wood and
        materials.metal >= cost.metal and
        materials.leather >= cost.leather and
        materials.cloth >= cost.cloth and
        materials.knowledge >= cost.knowledge;
}

// ============================================================
// Tests
// ============================================================

/// The shipped model: c_1 = 2, doubling (c = 2, 4, 8, ..., 1024, Σ =
/// 2046), every stat unmultiplied.
const test_model: UpgradeModel = .{
    .curve_base_parts = 2,
    .curve_growth_thousandths = 2000,
    .stat_multiplier_thousandths = @splat(1000),
};

const sword_salvage = SalvageDefinition{ .splits = &.{
    .{ .material = .wood, .parts = 1 },
    .{ .material = .metal, .parts = 3 },
} };

test "upgrade rung slicing: first rung is slot 1; the 9 tail slots spread evenly, odd slots last" {
    // M=10: each rung is exactly one slot (the direct translation).
    try std.testing.expectEqual(RungSlotRange{ .lo = 1, .hi = 1 }, rungSlotRange(10, 0));
    try std.testing.expectEqual(RungSlotRange{ .lo = 2, .hi = 2 }, rungSlotRange(10, 1));
    try std.testing.expectEqual(RungSlotRange{ .lo = 5, .hi = 5 }, rungSlotRange(10, 4));
    try std.testing.expectEqual(RungSlotRange{ .lo = 10, .hi = 10 }, rungSlotRange(10, 9));
    // M=5: sizes 1,2,2,2,3 - the odd slot lands on the final rung.
    try std.testing.expectEqual(RungSlotRange{ .lo = 1, .hi = 1 }, rungSlotRange(5, 0));
    try std.testing.expectEqual(RungSlotRange{ .lo = 2, .hi = 3 }, rungSlotRange(5, 1));
    try std.testing.expectEqual(RungSlotRange{ .lo = 4, .hi = 5 }, rungSlotRange(5, 2));
    try std.testing.expectEqual(RungSlotRange{ .lo = 6, .hi = 7 }, rungSlotRange(5, 3));
    try std.testing.expectEqual(RungSlotRange{ .lo = 8, .hi = 10 }, rungSlotRange(5, 4));
    // M=2: the trivial first point, then everything else.
    try std.testing.expectEqual(RungSlotRange{ .lo = 1, .hi = 1 }, rungSlotRange(2, 0));
    try std.testing.expectEqual(RungSlotRange{ .lo = 2, .hi = 10 }, rungSlotRange(2, 1));

    // The invariant: every capacity's rungs partition slots 1..10
    // exactly - the totals property the pricing leans on.
    for ([_]u32{ 10, 5, 2 }) |maximum| {
        var covered: u32 = 0;
        var value: u32 = 0;
        while (value < maximum) : (value += 1) {
            const range = rungSlotRange(maximum, value);
            covered += range.hi - range.lo + 1;
        }
        try std.testing.expectEqual(curve_slot_count, covered);
    }
}

test "upgrade prices: the doubling curve sliced per capacity (the three shipped shapes)" {
    // A 10-max stat: direct translation - rung v→v+1 costs c_(v+1).
    try std.testing.expectEqual(@as(u64, 2), rungCostTotalParts(test_model, .weapon_damage, 0));
    try std.testing.expectEqual(@as(u64, 16), rungCostTotalParts(test_model, .weapon_damage, 3));
    try std.testing.expectEqual(@as(u64, 128), rungCostTotalParts(test_model, .weapon_damage, 6));
    try std.testing.expectEqual(@as(u64, 1024), rungCostTotalParts(test_model, .weapon_damage, 9));

    // A 5-max stat: 2, 12, 48, 192, 1792 (the pairs of adjacent slots,
    // final rung the triple).
    try std.testing.expectEqual(@as(u64, 2), rungCostTotalParts(test_model, .defense_bonus, 0));
    try std.testing.expectEqual(@as(u64, 12), rungCostTotalParts(test_model, .defense_bonus, 1));
    try std.testing.expectEqual(@as(u64, 48), rungCostTotalParts(test_model, .defense_bonus, 2));
    try std.testing.expectEqual(@as(u64, 192), rungCostTotalParts(test_model, .defense_bonus, 3));
    try std.testing.expectEqual(@as(u64, 1792), rungCostTotalParts(test_model, .defense_bonus, 4));

    // Speed (max 2): 0→1 trivial (c_1 alone); 1→2 the rest of the
    // curve - the single biggest purchase in the game, by design.
    try std.testing.expectEqual(@as(u64, 2), rungCostTotalParts(test_model, .speed_bonus, 0));
    try std.testing.expectEqual(@as(u64, 2044), rungCostTotalParts(test_model, .speed_bonus, 1));

    // The totals invariant against a self-derived curve total: every
    // stat, any capacity, costs Σc_i from 0 to max.
    const curve_total = curveSlotRangeCostParts(test_model, .weapon_damage, .{ .lo = 1, .hi = curve_slot_count });
    for ([_]ItemStatField{ .weapon_damage, .defense_bonus, .speed_bonus }) |stat| {
        var total: u64 = 0;
        var value: u32 = 0;
        while (value < types.itemStatMax(stat)) : (value += 1) {
            total +|= rungCostTotalParts(test_model, stat, value);
        }
        try std.testing.expectEqual(curve_total, total);
    }

    // Strict escalation across every ladder (growth above 1000).
    var previous: u64 = 0;
    var value: u32 = 0;
    while (value < types.itemStatMax(.defense_bonus)) : (value += 1) {
        const parts = rungCostTotalParts(test_model, .defense_bonus, value);
        try std.testing.expect(parts > previous);
        previous = parts;
    }
}

test "upgrade prices: the stat multiplier scales the curve; the split keeps its rounding rule" {
    // A doubled multiplier doubles every rung.
    var doubled_model = test_model;
    doubled_model.stat_multiplier_thousandths[@backingInt(ItemStatField.spell_damage)] = 2000;
    try std.testing.expectEqual(@as(u64, 32), rungCostTotalParts(doubled_model, .spell_damage, 3));
    try std.testing.expectEqual(@as(u64, 16), rungCostTotalParts(test_model, .weapon_damage, 3));

    // The split floors + remainder-awards: sword 1 wood : 3 metal at a
    // 16-part rung is exact (4 + 12).
    try std.testing.expectEqual(
        types.Materials{ .wood = 4, .metal = 12 },
        rungCostSplit(test_model, .weapon_damage, sword_salvage, 3),
    );
    // A remainder tie (both fractional remainders 2 at a 2-part rung on
    // a 1:1 split) goes to the earlier MaterialType - leather.
    const boots_salvage = SalvageDefinition{ .splits = &.{
        .{ .material = .cloth, .parts = 1 },
        .{ .material = .leather, .parts = 1 },
    } };
    try std.testing.expectEqual(
        types.Materials{ .leather = 1, .cloth = 1 },
        rungCostSplit(test_model, .speed_bonus, boots_salvage, 0),
    );
    // Speed 1→2 on the same 1:1 split splits evenly (2044 parts).
    try std.testing.expectEqual(
        types.Materials{ .leather = 1022, .cloth = 1022 },
        rungCostSplit(test_model, .speed_bonus, boots_salvage, 1),
    );
}

test "upgrade prices: degenerate model prices at zero; extreme configs saturate, never overflow" {
    // The all-zero default is the legal free model.
    try std.testing.expectEqual(@as(u64, 0), rungCostTotalParts(.{}, .weapon_damage, 3));
    try std.testing.expectEqual(
        types.Materials{},
        rungCostSplit(.{}, .weapon_damage, sword_salvage, 3),
    );

    // An empty salvage split prices at zero (no wallets to pay).
    const empty_salvage = SalvageDefinition{ .splits = &.{} };
    try std.testing.expectEqual(
        types.Materials{},
        rungCostSplit(test_model, .weapon_damage, empty_salvage, 3),
    );

    // The extreme corner of every bound saturates to an unaffordable
    // price instead of overflowing.
    const extreme_model: UpgradeModel = .{
        .curve_base_parts = types.max_upgrade_curve_base_parts,
        .curve_growth_thousandths = types.max_upgrade_curve_growth_thousandths,
        .stat_multiplier_thousandths = @splat(types.max_upgrade_stat_multiplier_thousandths),
    };
    try std.testing.expectEqual(
        std.math.maxInt(u64),
        rungCostTotalParts(extreme_model, .weapon_damage, 9),
    );

    // Affordability is wallet-by-wallet.
    const cost = rungCostSplit(test_model, .weapon_damage, sword_salvage, 3);
    try std.testing.expect(canAffordMaterials(cost, cost));
    try std.testing.expect(!canAffordMaterials(.{ .wood = 4, .metal = 11 }, cost));
}
