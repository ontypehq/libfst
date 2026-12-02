const std = @import("std");
const arc_mod = @import("../arc.zig");
const mutable_fst_mod = @import("../mutable-fst.zig");

const Label = arc_mod.Label;
const StateId = arc_mod.StateId;
const epsilon = arc_mod.epsilon;
const no_state = arc_mod.no_state;

/// Compute the union of two FSTs: L(fst1) ∪ L(fst2).
/// Modifies `fst1` in-place by adding a new start state with epsilon arcs
/// to both original start states. Safe even when `fst1 == fst2` (aliased).
pub fn union_(comptime W: type, fst1: *mutable_fst_mod.MutableFst(W), fst2: *const mutable_fst_mod.MutableFst(W)) !void {
    const A = arc_mod.Arc(W);

    if (fst2.start() == no_state) return;

    var aliased_copy: ?mutable_fst_mod.MutableFst(W) = null;
    defer if (aliased_copy) |*c| c.deinit();
    const src_fst: *const mutable_fst_mod.MutableFst(W) = if (@intFromPtr(fst1) == @intFromPtr(fst2)) blk: {
        aliased_copy = try fst2.clone(fst1.allocator);
        break :blk &aliased_copy.?;
    } else fst2;

    const old_start1 = fst1.start();
    const offset: StateId = @intCast(fst1.numStates());
    const n2 = src_fst.numStates();

    // Reserve capacity upfront so states slice growth cannot fail mid-mutation.
    try fst1.states.ensureUnusedCapacity(fst1.allocator, n2 + 1);

    try fst1.addStates(n2);
    for (0..n2) |i| {
        const src: StateId = @intCast(i);
        const dst: StateId = src + offset;

        const fw = src_fst.finalWeight(src);
        if (!fw.isZero()) {
            fst1.setFinal(dst, fw);
        }

        for (src_fst.arcs(src)) |a| {
            try fst1.addArc(dst, A.init(a.ilabel, a.olabel, a.weight, a.nextstate + offset));
        }
    }

    const new_start = try fst1.addState();
    if (old_start1 != no_state) {
        try fst1.addArc(new_start, A.initEpsilon(W.one, old_start1));
    }
    try fst1.addArc(new_start, A.initEpsilon(W.one, src_fst.start() + offset));
    fst1.setStart(new_start);
}

// ── Tests ──

test "union: simple" {
    const W = @import("../weight.zig").TropicalWeight;
    const A = arc_mod.Arc(W);
    const string = @import("../string.zig");
    const allocator = std.testing.allocator;

    var fst1 = try string.compileString(W, allocator, "a");
    defer fst1.deinit();

    var fst2 = try string.compileString(W, allocator, "b");
    defer fst2.deinit();

    try union_(W, &fst1, &fst2);

    const start_s = fst1.start();
    try std.testing.expect(start_s != no_state);
    const start_arcs = fst1.arcs(start_s);
    try std.testing.expectEqual(2, start_arcs.len);
    try std.testing.expect(start_arcs[0].isEpsilon());
    try std.testing.expect(start_arcs[1].isEpsilon());
    _ = A;
}

test "union: empty fst2" {
    const W = @import("../weight.zig").TropicalWeight;
    const string = @import("../string.zig");
    const allocator = std.testing.allocator;

    var fst1 = try string.compileString(W, allocator, "a");
    defer fst1.deinit();

    var fst2 = mutable_fst_mod.MutableFst(W).init(allocator);
    defer fst2.deinit();

    const old_num = fst1.numStates();
    try union_(W, &fst1, &fst2);
    try std.testing.expectEqual(old_num, fst1.numStates());
}

test "union: self aliasing" {
    const W = @import("../weight.zig").TropicalWeight;
    const string = @import("../string.zig");
    const allocator = std.testing.allocator;

    var fst = try string.compileString(W, allocator, "ab");
    defer fst.deinit();
    const orig_states = fst.numStates();

    try union_(W, &fst, &fst);
    try std.testing.expectEqual(orig_states * 2 + 1, fst.numStates());
}
