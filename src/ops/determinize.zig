const std = @import("std");
const arc_mod = @import("../arc.zig");
const mutable_fst_mod = @import("../mutable-fst.zig");

const Label = arc_mod.Label;
const StateId = arc_mod.StateId;
const epsilon = arc_mod.epsilon;
const no_state = arc_mod.no_state;
const Allocator = std.mem.Allocator;

pub const max_det_states: usize = 1_000_000;

/// Determinize a weighted FST using weighted subset construction.
/// Requires an epsilon-free acceptor (`ilabel == olabel` and `ilabel != 0` on all arcs).
pub fn determinize(comptime W: type, allocator: Allocator, fst: *const mutable_fst_mod.MutableFst(W)) !mutable_fst_mod.MutableFst(W) {
    const A = arc_mod.Arc(W);

    if (fst.start() == no_state or fst.numStates() == 0) {
        return mutable_fst_mod.MutableFst(W).init(allocator);
    }
    try validateAcceptorNoEpsilon(W, fst);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var result = mutable_fst_mod.MutableFst(W).init(allocator);
    errdefer result.deinit();

    const Candidate = struct {
        ilabel: Label,
        nextstate: StateId,
        weight: W,

        fn lessThan(_: void, a: @This(), b: @This()) bool {
            if (a.ilabel != b.ilabel) return a.ilabel < b.ilabel;
            return a.nextstate < b.nextstate;
        }
    };

    var subset_states: std.ArrayList([]const SubsetElem(W)) = .empty;
    var subset_map: std.StringHashMapUnmanaged(StateId) = .empty;
    var queue: std.ArrayList(StateId) = .empty;

    var candidates: std.ArrayList(Candidate) = .empty;
    var next_buf: std.ArrayList(SubsetElem(W)) = .empty;
    var key_buf: std.ArrayList(u8) = .empty;

    const init_slice = try arena.alloc(SubsetElem(W), 1);
    init_slice[0] = .{ .state = fst.start(), .weight = W.one };
    try buildSubsetKey(W, arena, &key_buf, init_slice);
    const init_key = try arena.dupe(u8, key_buf.items);

    try subset_states.append(arena, init_slice);
    const init_id = try result.addState();
    result.setStart(init_id);
    try subset_map.put(arena, init_key, init_id);
    try queue.append(arena, init_id);

    var qi: usize = 0;
    while (qi < queue.items.len) : (qi += 1) {
        const current_id = queue.items[qi];
        const current_items = subset_states.items[current_id];

        var final_w = W.zero;
        for (current_items) |elem| {
            const fw = fst.finalWeight(elem.state);
            if (!fw.isZero()) {
                final_w = W.plus(final_w, W.times(elem.weight, fw));
            }
        }
        if (!final_w.isZero()) {
            result.setFinal(current_id, final_w.canonicalize());
        }

        // Single-pass candidate collection, sorted by (ilabel, nextstate)
        candidates.clearRetainingCapacity();
        for (current_items) |elem| {
            for (fst.arcs(elem.state)) |a| {
                if (a.weight.isZero()) continue;
                try candidates.append(arena, .{
                    .ilabel = a.ilabel,
                    .nextstate = a.nextstate,
                    .weight = (try W.timesChecked(elem.weight, a.weight)).canonicalize(),
                });
            }
        }
        if (candidates.items.len == 0) continue;

        std.mem.sort(Candidate, candidates.items, {}, Candidate.lessThan);

        var ci: usize = 0;
        while (ci < candidates.items.len) {
            const label = candidates.items[ci].ilabel;
            next_buf.clearRetainingCapacity();

            while (ci < candidates.items.len and candidates.items[ci].ilabel == label) {
                const ns = candidates.items[ci].nextstate;
                var merged_w = candidates.items[ci].weight;
                ci += 1;
                while (ci < candidates.items.len and
                    candidates.items[ci].ilabel == label and
                    candidates.items[ci].nextstate == ns)
                {
                    merged_w = W.plus(merged_w, candidates.items[ci].weight);
                    ci += 1;
                }
                if (!merged_w.isZero()) {
                    try next_buf.append(arena, .{ .state = ns, .weight = merged_w.canonicalize() });
                }
            }

            if (next_buf.items.len == 0) continue;

            // Factor out common weight (min for tropical, log-add for log)
            var common = next_buf.items[0].weight;
            for (next_buf.items[1..]) |elem| {
                common = W.plus(common, elem.weight);
            }
            common = common.canonicalize();
            for (next_buf.items) |*elem| {
                elem.weight = W.init(elem.weight.value - common.value).canonicalize();
            }

            // `next_buf` is already sorted by `state` ascending from `Candidate.lessThan`.
            try buildSubsetKey(W, arena, &key_buf, next_buf.items);

            const next_state = if (subset_map.get(key_buf.items)) |existing|
                existing
            else blk: {
                if (result.numStates() >= max_det_states) return error.DeterminizeLimitExceeded;
                const next_copy = try arena.dupe(SubsetElem(W), next_buf.items);
                const key_copy = try arena.dupe(u8, key_buf.items);
                try subset_states.append(arena, next_copy);
                const ns = try result.addState();
                try subset_map.put(arena, key_copy, ns);
                try queue.append(arena, ns);
                break :blk ns;
            };

            try result.addArc(current_id, A.init(label, label, common, next_state));
        }
    }

    return result;
}

fn validateAcceptorNoEpsilon(comptime W: type, fst: *const mutable_fst_mod.MutableFst(W)) !void {
    for (0..fst.numStates()) |i| {
        const s: StateId = @intCast(i);
        const fw = fst.finalWeight(s);
        if (!fw.isValid()) return error.InvalidFormat;
        for (fst.arcs(s)) |a| {
            if (!a.weight.isValid()) return error.InvalidFormat;
            if (a.ilabel != a.olabel) return error.UnsupportedTransducerDeterminize;
            if (a.ilabel == epsilon) return error.EpsilonNotAllowed;
        }
    }
}

fn SubsetElem(comptime W: type) type {
    return struct {
        state: StateId,
        weight: W,
    };
}

fn buildSubsetKey(comptime W: type, allocator: Allocator, key_buf: *std.ArrayList(u8), subset: []const SubsetElem(W)) !void {
    const elem_size = 4 + 8;
    key_buf.clearRetainingCapacity();
    try key_buf.ensureUnusedCapacity(allocator, subset.len * elem_size);
    for (subset) |elem| {
        const wbits: u64 = @bitCast(elem.weight.canonicalize().value);
        key_buf.appendSliceAssumeCapacity(std.mem.asBytes(&std.mem.nativeToLittle(u32, elem.state)));
        key_buf.appendSliceAssumeCapacity(std.mem.asBytes(&std.mem.nativeToLittle(u64, wbits)));
    }
}

// ── Tests ──

test "determinize: already deterministic" {
    const W = @import("../weight.zig").TropicalWeight;
    const string = @import("../string.zig");
    const allocator = std.testing.allocator;

    var fst = try string.compileString(W, allocator, "abc");
    defer fst.deinit();

    var result = try determinize(W, allocator, &fst);
    defer result.deinit();

    try std.testing.expectEqual(fst.numStates(), result.numStates());
    try std.testing.expectEqual(fst.totalArcs(), result.totalArcs());
}

test "determinize: simple nondeterministic" {
    const W = @import("../weight.zig").TropicalWeight;
    const A = arc_mod.Arc(W);
    const allocator = std.testing.allocator;

    var fst = mutable_fst_mod.MutableFst(W).init(allocator);
    defer fst.deinit();

    const s0 = try fst.addState();
    const s1 = try fst.addState();
    const s2 = try fst.addState();
    fst.setStart(s0);
    fst.setFinal(s1, W.one);
    fst.setFinal(s2, W.one);
    try fst.addArc(s0, A.init('a' + 1, 'a' + 1, W.init(1.0), s1));
    try fst.addArc(s0, A.init('a' + 1, 'a' + 1, W.init(2.0), s2));

    var result = try determinize(W, allocator, &fst);
    defer result.deinit();

    const start_arcs = result.arcs(result.start());
    try std.testing.expectEqual(@as(usize, 1), start_arcs.len);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), start_arcs[0].weight.value, 0.001);
}

test "determinize: idempotent" {
    const W = @import("../weight.zig").TropicalWeight;
    const A = arc_mod.Arc(W);
    const allocator = std.testing.allocator;

    var fst = mutable_fst_mod.MutableFst(W).init(allocator);
    defer fst.deinit();

    const s0 = try fst.addState();
    const s1 = try fst.addState();
    const s2 = try fst.addState();
    fst.setStart(s0);
    fst.setFinal(s1, W.one);
    fst.setFinal(s2, W.one);
    try fst.addArc(s0, A.init(1, 1, W.init(1.0), s1));
    try fst.addArc(s0, A.init(1, 1, W.init(2.0), s2));

    var det1 = try determinize(W, allocator, &fst);
    defer det1.deinit();

    var det2 = try determinize(W, allocator, &det1);
    defer det2.deinit();

    try std.testing.expectEqual(det1.numStates(), det2.numStates());
    try std.testing.expectEqual(det1.totalArcs(), det2.totalArcs());
}

test "determinize: rejects transducer and epsilon inputs" {
    const W = @import("../weight.zig").TropicalWeight;
    const A = arc_mod.Arc(W);
    const allocator = std.testing.allocator;

    var trans = mutable_fst_mod.MutableFst(W).init(allocator);
    defer trans.deinit();
    _ = try trans.addState();
    _ = try trans.addState();
    trans.setStart(0);
    trans.setFinal(1, W.one);
    try trans.addArc(0, A.init('a' + 1, 'b' + 1, W.one, 1));
    try std.testing.expectError(error.UnsupportedTransducerDeterminize, determinize(W, allocator, &trans));

    var eps_fst = mutable_fst_mod.MutableFst(W).init(allocator);
    defer eps_fst.deinit();
    _ = try eps_fst.addState();
    _ = try eps_fst.addState();
    eps_fst.setStart(0);
    eps_fst.setFinal(1, W.one);
    try eps_fst.addArc(0, A.initEpsilon(W.one, 1));
    try std.testing.expectError(error.EpsilonNotAllowed, determinize(W, allocator, &eps_fst));
}
