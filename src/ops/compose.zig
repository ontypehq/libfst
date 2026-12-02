const std = @import("std");
const Allocator = std.mem.Allocator;
const arc_mod = @import("../arc.zig");
const weight_mod = @import("../weight.zig");
const mutable_fst_mod = @import("../mutable-fst.zig");
const fst_mod = @import("../fst.zig");

const Label = arc_mod.Label;
const StateId = arc_mod.StateId;
const epsilon = arc_mod.epsilon;
const no_state = arc_mod.no_state;

pub const ComposeError = error{
    OutOfMemory,
    InvalidWeight,
    WeightOverflow,
};

pub const ArcRange = struct {
    start: usize,
    end: usize,
};

pub const ComposeKey = struct {
    s1: StateId,
    s2: StateId,
    filter: u8,
};

pub const ComposeKeyContext = struct {
    pub fn hash(_: @This(), k: ComposeKey) u64 {
        var h: u64 = (@as(u64, k.s1) << 32) | @as(u64, k.s2);
        h ^= @as(u64, k.filter) *% 0x9e3779b97f4a7c15;
        h ^= h >> 30;
        h *%= 0xbf58476d1ce4e5b9;
        h ^= h >> 27;
        h *%= 0x94d049bb133111eb;
        h ^= h >> 31;
        return h;
    }

    pub fn eql(_: @This(), a: ComposeKey, b: ComposeKey) bool {
        return a.s1 == b.s1 and a.s2 == b.s2 and a.filter == b.filter;
    }
};

fn validateWeightType(comptime W: type) void {
    if (W != weight_mod.TropicalWeight and W != weight_mod.LogWeight) {
        @compileError("compose: unsupported arc weight type");
    }
}

pub fn isFrozenFstType(comptime FstPtr: type) bool {
    const Child = std.meta.Child(FstPtr);
    return @hasDecl(Child, "arcRangeByIlabel");
}

/// Uniform read-only view over the LHS FST (mutable or frozen).
pub fn LhsAccessor(comptime W: type, comptime Fst1Ptr: type) type {
    const is_frozen = isFrozenFstType(Fst1Ptr);

    return struct {
        const Self = @This();
        const A = arc_mod.Arc(W);

        fst: Fst1Ptr,

        pub fn init(fst: Fst1Ptr) Self {
            return .{ .fst = fst };
        }

        pub fn start(self: Self) StateId {
            return self.fst.start();
        }

        pub fn numStates(self: Self) usize {
            return self.fst.numStates();
        }

        pub fn finalWeight(self: Self, s: StateId) W {
            return self.fst.finalWeight(s);
        }

        pub fn stateArcCount(self: Self, s: StateId) usize {
            return self.fst.numArcs(s);
        }

        pub fn arcAt(self: Self, s: StateId, rel_idx: usize) A {
            if (is_frozen) {
                const range = self.fst.stateArcRange(s);
                return self.fst.arcAt(range.start + rel_idx);
            }
            return self.fst.arcs(s)[rel_idx];
        }

        /// Validate all weights in LHS and check whether any finite arc outputs epsilon.
        pub fn inspect(self: Self) ComposeError!struct {
            has_output_eps: bool,
            has_negative_arc: bool,
            min_final_weight: f64,
        } {
            var has_output_eps = false;
            var has_negative_arc = false;
            var min_final: f64 = 0.0;

            if (is_frozen) {
                for (self.fst.finalWeights()) |fw_raw| {
                    const fw = W.init(fw_raw);
                    if (!fw.isValid()) return error.InvalidWeight;
                    if (!fw.isZero() and fw.value < min_final) min_final = fw.value;
                }
                const olabels = self.fst.olabels();
                const weights = self.fst.weights();
                for (olabels, weights) |ol, w_raw| {
                    const w = W.init(w_raw);
                    if (!w.isValid()) return error.InvalidWeight;
                    if (w.isZero()) continue;
                    if (ol == epsilon) has_output_eps = true;
                    if (!w.isNonNegative()) has_negative_arc = true;
                }
            } else {
                const n_states = self.fst.numStates();
                for (0..n_states) |idx| {
                    const s: StateId = @intCast(idx);
                    const fw = self.fst.finalWeight(s);
                    if (!fw.isValid()) return error.InvalidWeight;
                    if (!fw.isZero() and fw.value < min_final) min_final = fw.value;
                    for (self.fst.arcs(s)) |a| {
                        if (!a.weight.isValid()) return error.InvalidWeight;
                        if (a.weight.isZero()) continue;
                        if (a.olabel == epsilon) has_output_eps = true;
                        if (!a.weight.isNonNegative()) has_negative_arc = true;
                    }
                }
            }

            return .{
                .has_output_eps = has_output_eps,
                .has_negative_arc = has_negative_arc,
                .min_final_weight = min_final,
            };
        }
    };
}

/// Temporary sorted CSR index for a mutable RHS FST so composition lookups run
/// in O(log deg2) instead of scanning all outgoing arcs linearly.
pub fn SortedRhsIndex(comptime W: type) type {
    const A = arc_mod.Arc(W);

    return struct {
        const Self = @This();

        offsets: []u32,
        eps_ends: []u32,
        arcs: []A,

        pub fn build(alloc: Allocator, fst: *const mutable_fst_mod.MutableFst(W)) ComposeError!Self {
            const n_states = fst.numStates();
            const total_arcs = fst.totalArcs();

            const offsets = try alloc.alloc(u32, n_states + 1);
            errdefer alloc.free(offsets);
            const eps_ends = try alloc.alloc(u32, n_states);
            errdefer alloc.free(eps_ends);
            const flat_arcs = try alloc.alloc(A, total_arcs);
            errdefer alloc.free(flat_arcs);

            var write_idx: usize = 0;
            for (0..n_states) |idx| {
                const s: StateId = @intCast(idx);
                const state_start = write_idx;
                offsets[idx] = @intCast(state_start);

                var prev_label: Label = 0;
                var is_sorted = true;
                for (fst.arcs(s)) |a| {
                    if (!a.weight.isValid()) return error.InvalidWeight;
                    if (a.weight.isZero()) continue;
                    if (write_idx > state_start and a.ilabel < prev_label) {
                        is_sorted = false;
                    }
                    prev_label = a.ilabel;
                    flat_arcs[write_idx] = a;
                    write_idx += 1;
                }

                if (!is_sorted) {
                    std.mem.sort(A, flat_arcs[state_start..write_idx], {}, A.compareByIlabel);
                }

                var eps_end = state_start;
                while (eps_end < write_idx and flat_arcs[eps_end].ilabel == epsilon) : (eps_end += 1) {}
                eps_ends[idx] = @intCast(eps_end);
            }
            offsets[n_states] = @intCast(write_idx);

            return .{
                .offsets = offsets,
                .eps_ends = eps_ends,
                .arcs = flat_arcs[0..write_idx],
            };
        }

        pub fn rangeByIlabel(self: Self, s: StateId, ilabel: Label) ArcRange {
            const state_start: usize = self.offsets[s];
            const eps_end: usize = self.eps_ends[s];
            if (ilabel == epsilon) {
                return .{ .start = state_start, .end = eps_end };
            }
            const state_end: usize = self.offsets[s + 1];
            const len = state_end - eps_end;
            if (len == 0) return .{ .start = 0, .end = 0 };

            if (len <= 16) {
                var i = eps_end;
                while (i < state_end and self.arcs[i].ilabel < ilabel) : (i += 1) {}
                if (i == state_end or self.arcs[i].ilabel != ilabel) {
                    return .{ .start = 0, .end = 0 };
                }
                const first = i;
                while (i < state_end and self.arcs[i].ilabel == ilabel) : (i += 1) {}
                return .{ .start = first, .end = i };
            }

            // Binary search lower_bound for `ilabel`, then upper_bound in [lo..state_end].
            var lo: usize = eps_end;
            var hi: usize = state_end;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (self.arcs[mid].ilabel < ilabel) {
                    lo = mid + 1;
                } else {
                    hi = mid;
                }
            }
            if (lo == state_end or self.arcs[lo].ilabel != ilabel) {
                return .{ .start = 0, .end = 0 };
            }

            const first = lo;
            var u_lo = first + 1;
            var u_hi = state_end;
            while (u_lo < u_hi) {
                const mid = u_lo + (u_hi - u_lo) / 2;
                if (self.arcs[mid].ilabel == ilabel) {
                    u_lo = mid + 1;
                } else {
                    u_hi = mid;
                }
            }
            return .{ .start = first, .end = u_lo };
        }
    };
}

/// Uniform read-only view over the RHS FST. Uses CSR directly when frozen,
/// or a temporary `SortedRhsIndex` built in `scratch_alloc` when mutable.
pub fn RhsAccessor(comptime W: type, comptime Fst2Ptr: type) type {
    const is_frozen = isFrozenFstType(Fst2Ptr);

    return struct {
        const Self = @This();

        fst: Fst2Ptr,
        sorted: if (is_frozen) void else SortedRhsIndex(W),

        pub fn init(scratch_alloc: Allocator, fst: Fst2Ptr) ComposeError!Self {
            if (is_frozen) {
                return .{ .fst = fst, .sorted = {} };
            }
            return .{
                .fst = fst,
                .sorted = try SortedRhsIndex(W).build(scratch_alloc, fst),
            };
        }

        pub fn start(self: Self) StateId {
            return self.fst.start();
        }

        pub fn numStates(self: Self) usize {
            return self.fst.numStates();
        }

        pub fn finalWeight(self: Self, s: StateId) W {
            return self.fst.finalWeight(s);
        }

        /// Validate all RHS final and arc weights and collect range statistics.
        /// Frozen FSTs are already validated on construction, so this is O(1).
        pub fn inspect(self: Self) ComposeError!struct {
            has_negative_arc: bool,
            min_final_weight: f64,
        } {
            if (is_frozen) {
                const neg = self.fst.hasNegativeWeights();
                return .{
                    .has_negative_arc = neg,
                    .min_final_weight = if (neg) -1.0 else 0.0,
                };
            }

            var has_negative_arc = false;
            var min_final: f64 = 0.0;
            const n_states = self.fst.numStates();
            for (0..n_states) |idx| {
                const fw = self.fst.finalWeight(@intCast(idx));
                if (!fw.isValid()) return error.InvalidWeight;
                if (!fw.isZero() and fw.value < min_final) min_final = fw.value;
            }
            for (self.sorted.arcs) |a| {
                if (!a.weight.isNonNegative()) has_negative_arc = true;
            }

            return .{
                .has_negative_arc = has_negative_arc,
                .min_final_weight = min_final,
            };
        }

        pub fn rangeByIlabel(self: Self, s: StateId, ilabel: Label) ArcRange {
            if (is_frozen) {
                const r = self.fst.arcRangeByIlabel(s, ilabel);
                return .{ .start = r.start, .end = r.end };
            }
            return self.sorted.rangeByIlabel(s, ilabel);
        }

        pub fn arcOlabel(self: Self, idx: usize) Label {
            if (is_frozen) return self.fst.olabels()[idx];
            return self.sorted.arcs[idx].olabel;
        }

        pub fn arcNextstate(self: Self, idx: usize) StateId {
            if (is_frozen) return self.fst.nextstates()[idx];
            return self.sorted.arcs[idx].nextstate;
        }

        pub fn arcWeight(self: Self, idx: usize) W {
            if (is_frozen) return W.init(self.fst.weights()[idx]);
            return self.sorted.arcs[idx].weight;
        }
    };
}

/// Enumerate all outgoing composed transitions from `(key.s1, key.s2, key.filter)`
/// using the exact 3-state matching epsilon filter (collapsing to filter=0 only
/// when `lhs_has_output_eps == false`).
pub fn forEachComposedTransition(
    comptime W: type,
    lhs: anytype,
    rhs: anytype,
    lhs_has_output_eps: bool,
    key: ComposeKey,
    ctx: anytype,
    comptime emit: fn (@TypeOf(ctx), Label, Label, W, ComposeKey) ComposeError!void,
) ComposeError!void {
    const n_lhs = lhs.stateArcCount(key.s1);
    for (0..n_lhs) |i| {
        const a1 = lhs.arcAt(key.s1, i);
        if (!a1.weight.isValid()) return error.InvalidWeight;
        if (a1.weight.isZero()) continue;

        if (lhs_has_output_eps and a1.olabel == epsilon) {
            // Filter 1 allows sequential LHS epsilon; filter 2 forbids switching back to LHS eps.
            if (key.filter != 2) {
                try emit(ctx, a1.ilabel, epsilon, a1.weight, .{
                    .s1 = a1.nextstate,
                    .s2 = key.s2,
                    .filter = 1,
                });
            }
            // Simultaneous epsilon match is only permitted from filter 0.
            if (key.filter == 0) {
                const rhs_eps = rhs.rangeByIlabel(key.s2, epsilon);
                for (rhs_eps.start..rhs_eps.end) |r_idx| {
                    const rw = rhs.arcWeight(r_idx);
                    if (!rw.isValid()) return error.InvalidWeight;
                    if (rw.isZero()) continue;
                    const w = try a1.weight.timesChecked(rw);
                    try emit(ctx, a1.ilabel, rhs.arcOlabel(r_idx), w, .{
                        .s1 = a1.nextstate,
                        .s2 = rhs.arcNextstate(r_idx),
                        .filter = 0,
                    });
                }
            }
        } else {
            const rhs_match = rhs.rangeByIlabel(key.s2, a1.olabel);
            for (rhs_match.start..rhs_match.end) |r_idx| {
                const rw = rhs.arcWeight(r_idx);
                if (!rw.isValid()) return error.InvalidWeight;
                if (rw.isZero()) continue;
                const w = try a1.weight.timesChecked(rw);
                try emit(ctx, a1.ilabel, rhs.arcOlabel(r_idx), w, .{
                    .s1 = a1.nextstate,
                    .s2 = rhs.arcNextstate(r_idx),
                    .filter = 0,
                });
            }
        }
    }

    // Sequential RHS input-epsilon moves: unconstrained when LHS has no output epsilons.
    if (!lhs_has_output_eps or key.filter != 1) {
        const next_filter: u8 = if (lhs_has_output_eps) 2 else 0;
        const rhs_eps = rhs.rangeByIlabel(key.s2, epsilon);
        for (rhs_eps.start..rhs_eps.end) |r_idx| {
            const rw = rhs.arcWeight(r_idx);
            if (!rw.isValid()) return error.InvalidWeight;
            if (rw.isZero()) continue;
            try emit(ctx, epsilon, rhs.arcOlabel(r_idx), rw, .{
                .s1 = key.s1,
                .s2 = rhs.arcNextstate(r_idx),
                .filter = next_filter,
            });
        }
    }
}

/// Compose two FSTs (either mutable or frozen), returning a new `MutableFst(W)`.
pub fn compose(
    comptime W: type,
    allocator: Allocator,
    fst1: anytype,
    fst2: anytype,
) ComposeError!mutable_fst_mod.MutableFst(W) {
    validateWeightType(W);

    var out = mutable_fst_mod.MutableFst(W).init(allocator);
    errdefer out.deinit();

    const lhs = LhsAccessor(W, @TypeOf(fst1)).init(fst1);
    const lhs_info = try lhs.inspect();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch_alloc = arena.allocator();

    const rhs = try RhsAccessor(W, @TypeOf(fst2)).init(scratch_alloc, fst2);
    if (comptime !isFrozenFstType(@TypeOf(fst2))) {
        _ = try rhs.inspect();
    }

    if (lhs.start() == no_state or rhs.start() == no_state) {
        return out;
    }

    const QueueEntry = struct {
        key: ComposeKey,
        sid: StateId,
    };

    const Map = std.HashMapUnmanaged(
        ComposeKey,
        StateId,
        ComposeKeyContext,
        std.hash_map.default_max_load_percentage,
    );

    const State = struct {
        out: *mutable_fst_mod.MutableFst(W),
        lhs: @TypeOf(lhs),
        rhs: @TypeOf(rhs),
        map: Map = .empty,
        queue: std.ArrayList(QueueEntry) = .empty,
        scratch_alloc: Allocator,

        fn getOrCreate(self: *@This(), key: ComposeKey) ComposeError!StateId {
            const gop = try self.map.getOrPutContext(self.scratch_alloc, key, .{});
            if (!gop.found_existing) {
                const sid = try self.out.addState();
                gop.value_ptr.* = sid;

                const fw1 = self.lhs.finalWeight(key.s1);
                const fw2 = self.rhs.finalWeight(key.s2);
                if (!fw1.isValid() or !fw2.isValid()) return error.InvalidWeight;
                if (!fw1.isZero() and !fw2.isZero()) {
                    self.out.setFinal(sid, try fw1.timesChecked(fw2));
                }

                try self.queue.append(self.scratch_alloc, .{ .key = key, .sid = sid });
            }
            return gop.value_ptr.*;
        }
    };

    var st = State{
        .out = &out,
        .lhs = lhs,
        .rhs = rhs,
        .scratch_alloc = scratch_alloc,
    };

    const start_sid = try st.getOrCreate(.{
        .s1 = lhs.start(),
        .s2 = rhs.start(),
        .filter = 0,
    });
    out.setStart(start_sid);

    const EmitCtx = struct {
        st: *State,
        src_sid: StateId,

        fn onTransition(c: @This(), ilabel: Label, olabel: Label, w: W, next_key: ComposeKey) ComposeError!void {
            const next_sid = try c.st.getOrCreate(next_key);
            try c.st.out.addArc(c.src_sid, arc_mod.Arc(W).init(ilabel, olabel, w, next_sid));
        }
    };

    var head: usize = 0;
    while (head < st.queue.items.len) : (head += 1) {
        const cur = st.queue.items[head];
        try forEachComposedTransition(
            W,
            lhs,
            rhs,
            lhs_info.has_output_eps,
            cur.key,
            EmitCtx{ .st = &st, .src_sid = cur.sid },
            EmitCtx.onTransition,
        );
    }

    return out;
}

test "compose: basic transducer composition" {
    const alloc = std.testing.allocator;
    const W = weight_mod.TropicalWeight;
    const Arc = arc_mod.Arc(W);

    var a = mutable_fst_mod.MutableFst(W).init(alloc);
    defer a.deinit();
    try a.addStates(2);
    a.setStart(0);
    a.setFinal(1, W.init(0.5));
    try a.addArc(0, Arc.init('x', 'y', W.init(1.0), 1));

    var b = mutable_fst_mod.MutableFst(W).init(alloc);
    defer b.deinit();
    try b.addStates(2);
    b.setStart(0);
    b.setFinal(1, W.init(0.25));
    try b.addArc(0, Arc.init('y', 'z', W.init(2.0), 1));

    var c = try compose(W, alloc, &a, &b);
    defer c.deinit();

    try std.testing.expectEqual(@as(usize, 2), c.numStates());
    try std.testing.expectEqual(@as(usize, 1), c.numArcs(0));
    const arc = c.arcs(0)[0];
    try std.testing.expectEqual(@as(Label, 'x'), arc.ilabel);
    try std.testing.expectEqual(@as(Label, 'z'), arc.olabel);
    try std.testing.expectEqual(@as(f64, 3.0), arc.weight.value);
    try std.testing.expectEqual(@as(f64, 0.75), c.finalWeight(arc.nextstate).value);
}

test "compose: frozen RHS vs unsorted mutable RHS with >16 arcs" {
    const alloc = std.testing.allocator;
    const W = weight_mod.TropicalWeight;
    const Arc = arc_mod.Arc(W);

    var lhs = mutable_fst_mod.MutableFst(W).init(alloc);
    defer lhs.deinit();
    try lhs.addStates(3);
    lhs.setStart(0);
    lhs.setFinal(2, W.one);
    try lhs.addArc(0, Arc.init(10, 20, W.init(1.0), 1));
    try lhs.addArc(1, Arc.init(11, 25, W.init(2.0), 2));

    var rhs = mutable_fst_mod.MutableFst(W).init(alloc);
    defer rhs.deinit();
    try rhs.addStates(3);
    rhs.setStart(0);
    rhs.setFinal(2, W.init(0.5));
    // Insert >16 arcs in descending order to trigger binary search and sorting in SortedRhsIndex.
    var k: Label = 40;
    while (k >= 1) : (k -= 1) {
        if (k == 20) {
            try rhs.addArc(0, Arc.init(20, 100, W.init(3.0), 1));
            try rhs.addArc(0, Arc.init(20, 101, W.init(4.0), 1));
        } else {
            try rhs.addArc(0, Arc.init(k, k + 200, W.init(9.0), 1));
        }
    }
    try rhs.addArc(1, Arc.init(25, 102, W.init(5.0), 2));
    try rhs.addArc(1, Arc.init(99, 99, W.zero, 2)); // +inf arc skipped

    var comp_mut = try compose(W, alloc, &lhs, &rhs);
    defer comp_mut.deinit();

    var rhs_frozen = try fst_mod.Fst(W).fromMutable(alloc, &rhs);
    defer rhs_frozen.deinit();

    var comp_frozen = try compose(W, alloc, &lhs, &rhs_frozen);
    defer comp_frozen.deinit();

    try std.testing.expectEqual(comp_mut.numStates(), comp_frozen.numStates());
    try std.testing.expectEqual(comp_mut.totalArcs(), comp_frozen.totalArcs());
    try std.testing.expectEqual(@as(usize, 3), comp_frozen.totalArcs());
    try std.testing.expectEqual(@as(usize, 2), comp_frozen.numArcs(0));
}

test "compose: epsilon filter matches sequential and simultaneous epsilons without duplicates" {
    const alloc = std.testing.allocator;
    const W = weight_mod.LogWeight;
    const Arc = arc_mod.Arc(W);

    // LHS: 0 --(a:0 / 1)--> 1 --(b:c / 2)--> 2 (final 0)
    var lhs = mutable_fst_mod.MutableFst(W).init(alloc);
    defer lhs.deinit();
    try lhs.addStates(3);
    lhs.setStart(0);
    lhs.setFinal(2, W.one);
    try lhs.addArc(0, Arc.init('a', epsilon, W.init(1.0), 1));
    try lhs.addArc(1, Arc.init('b', 'c', W.init(2.0), 2));

    // RHS: 0 --(0:d / 3)--> 1 --(c:e / 4)--> 2 (final 0)
    var rhs = mutable_fst_mod.MutableFst(W).init(alloc);
    defer rhs.deinit();
    try rhs.addStates(3);
    rhs.setStart(0);
    rhs.setFinal(2, W.one);
    try rhs.addArc(0, Arc.init(epsilon, 'd', W.init(3.0), 1));
    try rhs.addArc(1, Arc.init('c', 'e', W.init(4.0), 2));

    var c = try compose(W, alloc, &lhs, &rhs);
    defer c.deinit();

    // Only one derivation path through final state (either via simultaneous (0,0) or RHS eps first),
    // wait: with simultaneous filter at 0, (a:0, 0:d) -> (a:d, 4.0) to (1,1,0), then (b:c, c:e) -> (b:e, 6.0) to (2,2,0).
    // Verify exact final reachable count = 1.
    var finals: usize = 0;
    for (0..c.numStates()) |idx| {
        if (c.isFinal(@intCast(idx))) finals += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), finals);
}

test "compose: invalid weight rejected" {
    const alloc = std.testing.allocator;
    const W = weight_mod.TropicalWeight;
    const Arc = arc_mod.Arc(W);

    var lhs = mutable_fst_mod.MutableFst(W).init(alloc);
    defer lhs.deinit();
    try lhs.addStates(2);
    lhs.setStart(0);
    lhs.setFinal(1, W.one);
    try lhs.addArc(0, Arc.init('a', 'a', W.init(std.math.nan(f64)), 1));

    var rhs = mutable_fst_mod.MutableFst(W).init(alloc);
    defer rhs.deinit();
    try rhs.addStates(2);
    rhs.setStart(0);
    rhs.setFinal(1, W.one);
    try rhs.addArc(0, Arc.init('a', 'b', W.one, 1));

    try std.testing.expectError(error.InvalidWeight, compose(W, alloc, &lhs, &rhs));
}
