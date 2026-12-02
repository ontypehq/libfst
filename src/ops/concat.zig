const std = @import("std");
const arc_mod = @import("../arc.zig");
const mutable_fst_mod = @import("../mutable-fst.zig");

const StateId = arc_mod.StateId;
const epsilon = arc_mod.epsilon;
const no_state = arc_mod.no_state;

/// Concatenate two FSTs: L(fst1) · L(fst2).
/// Modifies `fst1` in-place by connecting all final states of `fst1`
/// to the start state of `fst2` via epsilon arcs. Safe even when `fst1 == fst2` (aliased).
pub fn concat(comptime W: type, fst1: *mutable_fst_mod.MutableFst(W), fst2: *const mutable_fst_mod.MutableFst(W)) !void {
    const A = arc_mod.Arc(W);

    if (fst2.start() == no_state) return;
    if (fst1.start() == no_state) return;

    var aliased_copy: ?mutable_fst_mod.MutableFst(W) = null;
    defer if (aliased_copy) |*c| c.deinit();
    const src_fst: *const mutable_fst_mod.MutableFst(W) = if (@intFromPtr(fst1) == @intFromPtr(fst2)) blk: {
        aliased_copy = try fst2.clone(fst1.allocator);
        break :blk &aliased_copy.?;
    } else fst2;

    const offset: StateId = @intCast(fst1.numStates());
    const n2 = src_fst.numStates();

    try fst1.states.ensureUnusedCapacity(fst1.allocator, n2);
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

    const fst2_start = src_fst.start() + offset;
    for (0..offset) |i| {
        const s: StateId = @intCast(i);
        const fw = fst1.finalWeight(s);
        if (!fw.isZero()) {
            try fst1.addArc(s, A.initEpsilon(fw, fst2_start));
            fst1.setFinal(s, W.zero);
        }
    }
}

// ── Tests ──

test "concat: simple" {
    const W = @import("../weight.zig").TropicalWeight;
    const string = @import("../string.zig");
    const allocator = std.testing.allocator;

    var fst1 = try string.compileString(W, allocator, "a");
    defer fst1.deinit();

    var fst2 = try string.compileString(W, allocator, "b");
    defer fst2.deinit();

    const orig_states = fst1.numStates() + fst2.numStates();
    try concat(W, &fst1, &fst2);

    try std.testing.expectEqual(orig_states, fst1.numStates());
    try std.testing.expect(!fst1.isFinal(1));
    const last: StateId = @intCast(fst1.numStates() - 1);
    try std.testing.expect(fst1.isFinal(last));
}

test "concat: self aliasing" {
    const W = @import("../weight.zig").TropicalWeight;
    const string = @import("../string.zig");
    const allocator = std.testing.allocator;

    var fst = try string.compileString(W, allocator, "ab");
    defer fst.deinit();
    const orig_states = fst.numStates();

    try concat(W, &fst, &fst);
    try std.testing.expectEqual(orig_states * 2, fst.numStates());
}
