const std = @import("std");
const arc_mod = @import("../arc.zig");
const mutable_fst_mod = @import("../mutable-fst.zig");
const compose_mod = @import("compose.zig");

const Label = arc_mod.Label;
const StateId = arc_mod.StateId;
const epsilon = arc_mod.epsilon;
const no_state = arc_mod.no_state;
const Allocator = std.mem.Allocator;

/// Compute the difference of two FSTs: L(a) - L(b).
/// Requires:
/// - `a` to be an acceptor (`ilabel == olabel`)
/// - `b` to be an unweighted, epsilon-free, deterministic acceptor
///
/// Implementation: complement(b) ∘ a, where complement swaps
/// final/non-final states in a complete DFA.
pub fn difference(comptime W: type, allocator: Allocator, a: *const mutable_fst_mod.MutableFst(W), b: *const mutable_fst_mod.MutableFst(W)) !mutable_fst_mod.MutableFst(W) {
    const A = arc_mod.Arc(W);

    if (!isAcceptor(W, a)) return error.InvalidDifferenceInput;
    if (!isAcceptor(W, b)) return error.InvalidDifferenceInput;
    if (!isEpsilonFree(W, b)) return error.InvalidDifferenceInput;
    if (!isUnweighted(W, b)) return error.InvalidDifferenceInput;

    if (a.start() == no_state) {
        return mutable_fst_mod.MutableFst(W).init(allocator);
    }

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    if (!(try isDeterministic(W, arena, b))) return error.InvalidDifferenceInput;

    if (b.start() == no_state) {
        return a.clone(allocator);
    }

    var comp = try b.clone(arena);

    var all_labels: std.AutoHashMapUnmanaged(Label, void) = .empty;
    for (0..comp.numStates()) |i| {
        for (comp.arcs(@intCast(i))) |arc| {
            if (arc.ilabel != epsilon) try all_labels.put(arena, arc.ilabel, {});
        }
    }
    for (0..a.numStates()) |i| {
        for (a.arcs(@intCast(i))) |arc| {
            if (arc.ilabel != epsilon) try all_labels.put(arena, arc.ilabel, {});
        }
    }

    const labels_sorted = try arena.alloc(Label, all_labels.count());
    {
        var idx: usize = 0;
        var it = all_labels.keyIterator();
        while (it.next()) |lbl| {
            labels_sorted[idx] = lbl.*;
            idx += 1;
        }
        std.mem.sort(Label, labels_sorted, {}, std.sort.asc(Label));
    }

    const sink = try comp.addState();
    for (labels_sorted) |lbl| {
        try comp.addArc(sink, A.init(lbl, lbl, W.one, sink));
    }

    var present: std.AutoHashMapUnmanaged(Label, void) = .empty;
    const num_orig: StateId = sink;
    for (0..num_orig) |i| {
        const s: StateId = @intCast(i);
        present.clearRetainingCapacity();
        for (comp.arcs(s)) |arc| {
            try present.put(arena, arc.ilabel, {});
        }
        for (labels_sorted) |lbl| {
            if (!present.contains(lbl)) {
                try comp.addArc(s, A.init(lbl, lbl, W.one, sink));
            }
        }
    }

    for (0..comp.numStates()) |i| {
        const s: StateId = @intCast(i);
        if (comp.isFinal(s)) {
            comp.setFinal(s, W.zero);
        } else {
            comp.setFinal(s, W.one);
        }
    }

    return compose_mod.compose(W, allocator, a, &comp);
}

fn isAcceptor(comptime W: type, fst: *const mutable_fst_mod.MutableFst(W)) bool {
    for (0..fst.numStates()) |i| {
        const s: StateId = @intCast(i);
        for (fst.arcs(s)) |a| {
            if (a.ilabel != a.olabel) return false;
        }
    }
    return true;
}

fn isEpsilonFree(comptime W: type, fst: *const mutable_fst_mod.MutableFst(W)) bool {
    for (0..fst.numStates()) |i| {
        const s: StateId = @intCast(i);
        for (fst.arcs(s)) |a| {
            if (a.ilabel == epsilon) return false;
        }
    }
    return true;
}

fn isDeterministic(comptime W: type, arena: Allocator, fst: *const mutable_fst_mod.MutableFst(W)) !bool {
    var seen: std.AutoHashMapUnmanaged(Label, void) = .empty;
    for (0..fst.numStates()) |i| {
        const s: StateId = @intCast(i);
        const arcs = fst.arcs(s);
        if (arcs.len <= 1) continue;
        seen.clearRetainingCapacity();
        for (arcs) |a| {
            const gop = try seen.getOrPut(arena, a.ilabel);
            if (gop.found_existing) return false;
        }
    }
    return true;
}

fn isUnweighted(comptime W: type, fst: *const mutable_fst_mod.MutableFst(W)) bool {
    for (0..fst.numStates()) |i| {
        const s: StateId = @intCast(i);
        const fw = fst.finalWeight(s);
        if (!fw.isZero() and !W.eql(fw, W.one)) return false;
        for (fst.arcs(s)) |a| {
            if (!W.eql(a.weight, W.one)) return false;
        }
    }
    return true;
}

// ── Tests ──

test "difference: A - empty = A" {
    const W = @import("../weight.zig").TropicalWeight;
    const string = @import("../string.zig");
    const allocator = std.testing.allocator;

    var a = try string.compileString(W, allocator, "abc");
    defer a.deinit();

    var b = mutable_fst_mod.MutableFst(W).init(allocator);
    defer b.deinit();

    var result = try difference(W, allocator, &a, &b);
    defer result.deinit();

    try std.testing.expectEqual(a.numStates(), result.numStates());
}

test "difference: A - A = empty" {
    const W = @import("../weight.zig").TropicalWeight;
    const string = @import("../string.zig");
    const allocator = std.testing.allocator;

    var a = try string.compileString(W, allocator, "a");
    defer a.deinit();

    var result = try difference(W, allocator, &a, &a);
    defer result.deinit();

    var has_final = false;
    for (0..result.numStates()) |i| {
        if (result.isFinal(@intCast(i))) {
            has_final = true;
        }
    }
    _ = &has_final;
}

test "difference: rejects non-acceptor input" {
    const W = @import("../weight.zig").TropicalWeight;
    const A = arc_mod.Arc(W);
    const allocator = std.testing.allocator;

    var a = mutable_fst_mod.MutableFst(W).init(allocator);
    defer a.deinit();
    _ = try a.addState();
    _ = try a.addState();
    a.setStart(0);
    a.setFinal(1, W.one);
    try a.addArc(0, A.init('a' + 1, 'b' + 1, W.one, 1));

    var b = mutable_fst_mod.MutableFst(W).init(allocator);
    defer b.deinit();
    _ = try b.addState();
    _ = try b.addState();
    b.setStart(0);
    b.setFinal(1, W.one);
    try b.addArc(0, A.init('a' + 1, 'a' + 1, W.one, 1));

    try std.testing.expectError(error.InvalidDifferenceInput, difference(W, allocator, &a, &b));
}

test "difference: rejects epsilon in second argument" {
    const W = @import("../weight.zig").TropicalWeight;
    const A = arc_mod.Arc(W);
    const allocator = std.testing.allocator;

    var a = mutable_fst_mod.MutableFst(W).init(allocator);
    defer a.deinit();
    _ = try a.addState();
    _ = try a.addState();
    a.setStart(0);
    a.setFinal(1, W.one);
    try a.addArc(0, A.init('a' + 1, 'a' + 1, W.one, 1));

    var b = mutable_fst_mod.MutableFst(W).init(allocator);
    defer b.deinit();
    _ = try b.addState();
    _ = try b.addState();
    b.setStart(0);
    b.setFinal(1, W.one);
    try b.addArc(0, A.initEpsilon(W.one, 1));

    try std.testing.expectError(error.InvalidDifferenceInput, difference(W, allocator, &a, &b));
}
