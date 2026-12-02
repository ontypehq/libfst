const std = @import("std");
const Allocator = std.mem.Allocator;
const arc_mod = @import("../arc.zig");
const weight_mod = @import("../weight.zig");
const mutable_fst_mod = @import("../mutable-fst.zig");
const fst_mod = @import("../fst.zig");
const compose_mod = @import("compose.zig");
const sp_mod = @import("shortest-path.zig");

const Label = arc_mod.Label;
const StateId = arc_mod.StateId;
const epsilon = arc_mod.epsilon;
const no_state = arc_mod.no_state;

fn validateWeightType(comptime W: type) void {
    if (W != weight_mod.TropicalWeight and W != weight_mod.LogWeight) {
        @compileError("composeShortestPath: unsupported arc weight type");
    }
}

/// Fused lazy composition + single shortest path search.
///
/// Reuses `compose`'s uniform LHS/RHS accessors (using frozen CSR directly or
/// a temporary sorted RHS index) and exact matching epsilon filter:
/// - For non-negative arc weights, runs lazy product-space Dijkstra with early
///   termination as soon as the queue lower bound exceeds `best_final`.
/// - When negative arc weights are present, falls back to reachable `compose` +
///   co-accessible negative-cycle-safe SPFA so dead negative cycles never false-trigger.
pub fn composeShortestPath(
    comptime W: type,
    allocator: Allocator,
    fst1: anytype,
    fst2: anytype,
) sp_mod.ShortestPathError!mutable_fst_mod.MutableFst(W) {
    validateWeightType(W);

    const lhs = compose_mod.LhsAccessor(W, @TypeOf(fst1)).init(fst1);
    const lhs_info = try lhs.inspect();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch_alloc = arena.allocator();

    const rhs = try compose_mod.RhsAccessor(W, @TypeOf(fst2)).init(scratch_alloc, fst2);
    const rhs_info = try rhs.inspect();

    if (lhs.start() == no_state or rhs.start() == no_state) {
        return mutable_fst_mod.MutableFst(W).init(allocator);
    }

    if (lhs_info.has_negative_arc or rhs_info.has_negative_arc) {
        var composed = try compose_mod.compose(W, allocator, fst1, fst2);
        defer composed.deinit();
        return sp_mod.shortestPath(W, allocator, &composed);
    }

    const can_early_stop = lhs_info.min_final_weight >= 0.0 and rhs_info.min_final_weight >= 0.0;

    const Rank = sp_mod.PathRank(W);
    const FRank = sp_mod.FinalRank(W);
    const Node = sp_mod.BackNode(W);
    const ComposeKey = compose_mod.ComposeKey;

    const HeapItem = struct {
        rank: Rank,
        sid: StateId,
        node_idx: u32,
        key: ComposeKey,
    };

    const pq_cmp = struct {
        fn cmp(_: void, a: HeapItem, b: HeapItem) std.math.Order {
            const ro = Rank.compare(a.rank, b.rank);
            if (ro != .eq) return ro;
            return std.math.order(a.sid, b.sid);
        }
    }.cmp;

    const Map = std.HashMapUnmanaged(
        ComposeKey,
        StateId,
        compose_mod.ComposeKeyContext,
        std.hash_map.default_max_load_percentage,
    );

    var map: Map = .empty;
    var settled: std.ArrayList(bool) = .empty;
    var has_rank: std.ArrayList(bool) = .empty;
    var best_rank: std.ArrayList(Rank) = .empty;
    var best_node: std.ArrayList(u32) = .empty;
    var nodes: std.ArrayList(Node) = .empty;

    try nodes.append(scratch_alloc, .{
        .parent_node = sp_mod.no_back_node,
        .ilabel = 0,
        .olabel = 0,
        .weight = W.one,
    });

    const start_key = ComposeKey{
        .s1 = lhs.start(),
        .s2 = rhs.start(),
        .filter = 0,
    };
    const start_rank = Rank{
        .dist = W.one.canonicalize(),
        .arc_cnt = 0,
        .prev_state = 0,
        .arc_idx = 0,
    };

    try map.putContext(scratch_alloc, start_key, 0, .{});
    try settled.append(scratch_alloc, false);
    try has_rank.append(scratch_alloc, true);
    try best_rank.append(scratch_alloc, start_rank);
    try best_node.append(scratch_alloc, 0);

    var pq = std.PriorityQueue(HeapItem, void, pq_cmp).initContext({});
    try pq.push(scratch_alloc, .{
        .rank = start_rank,
        .sid = 0,
        .node_idx = 0,
        .key = start_key,
    });

    var has_best_final = false;
    var best_final: FRank = undefined;
    var best_final_node: u32 = sp_mod.no_back_node;
    var best_final_fw: W = W.zero;

    const RelaxCtx = struct {
        alloc: Allocator,
        map: *Map,
        settled: *std.ArrayList(bool),
        has_rank: *std.ArrayList(bool),
        best_rank: *std.ArrayList(Rank),
        best_node: *std.ArrayList(u32),
        nodes: *std.ArrayList(Node),
        pq: *std.PriorityQueue(HeapItem, void, pq_cmp),
        src_sid: StateId,
        src_rank: Rank,
        src_node: u32,
        local_arc_idx: u32 = 0,
        overflowed: bool = false,

        fn getOrCreateSid(self: *@This(), key: ComposeKey) !StateId {
            const gop = try self.map.getOrPutContext(self.alloc, key, .{});
            if (!gop.found_existing) {
                const sid: StateId = @intCast(self.settled.items.len);
                gop.value_ptr.* = sid;
                try self.settled.append(self.alloc, false);
                try self.has_rank.append(self.alloc, false);
                try self.best_rank.append(self.alloc, undefined);
                try self.best_node.append(self.alloc, sp_mod.no_back_node);
            }
            return gop.value_ptr.*;
        }

        fn onTransition(
            self: *@This(),
            ilabel: Label,
            olabel: Label,
            w: W,
            next_key: ComposeKey,
        ) compose_mod.ComposeError!void {
            const arc_idx = self.local_arc_idx;
            self.local_arc_idx += 1;

            const next_sid = try self.getOrCreateSid(next_key);
            if (self.settled.items[next_sid]) return;

            const ndist = (try self.src_rank.dist.timesChecked(w)).canonicalize();
            const ncnt = std.math.add(u32, self.src_rank.arc_cnt, 1) catch {
                self.overflowed = true;
                return;
            };
            const cand = Rank{
                .dist = ndist,
                .arc_cnt = ncnt,
                .prev_state = self.src_sid,
                .arc_idx = arc_idx,
            };

            if (!self.has_rank.items[next_sid] or cand.isBetterThan(self.best_rank.items[next_sid])) {
                const new_node: u32 = @intCast(self.nodes.items.len);
                try self.nodes.append(self.alloc, .{
                    .parent_node = self.src_node,
                    .ilabel = ilabel,
                    .olabel = olabel,
                    .weight = w,
                });
                self.has_rank.items[next_sid] = true;
                self.best_rank.items[next_sid] = cand;
                self.best_node.items[next_sid] = new_node;
                try self.pq.push(self.alloc, .{
                    .rank = cand,
                    .sid = next_sid,
                    .node_idx = new_node,
                    .key = next_key,
                });
            }
        }
    };

    while (pq.pop()) |item| {
        if (settled.items[item.sid] or item.node_idx != best_node.items[item.sid]) continue;
        if (has_best_final and can_early_stop and W.compare(item.rank.dist, best_final.total) == .gt) {
            break;
        }
        settled.items[item.sid] = true;

        const fw1 = lhs.finalWeight(item.key.s1);
        const fw2 = rhs.finalWeight(item.key.s2);
        if (!fw1.isValid() or !fw2.isValid()) return error.InvalidWeight;
        if (!fw1.isZero() and !fw2.isZero()) {
            const fw = (try fw1.timesChecked(fw2)).canonicalize();
            const total = (try item.rank.dist.timesChecked(fw)).canonicalize();
            const cand_final = FRank{
                .total = total,
                .arc_cnt = item.rank.arc_cnt,
                .final_state = item.sid,
            };
            if (!has_best_final or cand_final.isBetterThan(best_final)) {
                has_best_final = true;
                best_final = cand_final;
                best_final_node = item.node_idx;
                best_final_fw = fw;
            }
        }

        var rctx = RelaxCtx{
            .alloc = scratch_alloc,
            .map = &map,
            .settled = &settled,
            .has_rank = &has_rank,
            .best_rank = &best_rank,
            .best_node = &best_node,
            .nodes = &nodes,
            .pq = &pq,
            .src_sid = item.sid,
            .src_rank = item.rank,
            .src_node = item.node_idx,
        };
        try compose_mod.forEachComposedTransition(
            W,
            lhs,
            rhs,
            lhs_info.has_output_eps,
            item.key,
            &rctx,
            RelaxCtx.onTransition,
        );
        if (rctx.overflowed) return error.WeightOverflow;
    }

    if (!has_best_final) {
        return mutable_fst_mod.MutableFst(W).init(allocator);
    }
    return sp_mod.buildLinearPathFst(W, allocator, nodes.items, best_final_node, best_final_fw);
}

test "composeShortestPath: mutable and frozen RHS match compose + shortestPath" {
    const alloc = std.testing.allocator;
    const W = weight_mod.TropicalWeight;
    const Arc = arc_mod.Arc(W);

    var lhs = mutable_fst_mod.MutableFst(W).init(alloc);
    defer lhs.deinit();
    try lhs.addStates(3);
    lhs.setStart(0);
    lhs.setFinal(2, W.one);
    try lhs.addArc(0, Arc.init('a', 'a', W.one, 1));
    try lhs.addArc(0, Arc.init('a', 'b', W.init(0.5), 1));
    try lhs.addArc(1, Arc.init('c', 'c', W.one, 2));

    var rhs = mutable_fst_mod.MutableFst(W).init(alloc);
    defer rhs.deinit();
    try rhs.addStates(4);
    rhs.setStart(0);
    rhs.setFinal(3, W.init(0.5));
    try rhs.addArc(0, Arc.init('a', 'X', W.init(5.0), 1));
    try rhs.addArc(0, Arc.init('b', 'Y', W.init(1.0), 2));
    try rhs.addArc(1, Arc.init('c', 'Z', W.init(1.0), 3));
    try rhs.addArc(2, Arc.init(epsilon, 'E', W.init(0.25), 2)); // eps self-loop on RHS
    try rhs.addArc(2, Arc.init('c', 'W', W.init(1.0), 3));

    var rhs_frozen = try fst_mod.Fst(W).fromMutable(alloc, &rhs);
    defer rhs_frozen.deinit();

    var lazy_mut = try composeShortestPath(W, alloc, &lhs, &rhs);
    defer lazy_mut.deinit();

    var lazy_frozen = try composeShortestPath(W, alloc, &lhs, &rhs_frozen);
    defer lazy_frozen.deinit();

    var composed = try compose_mod.compose(W, alloc, &lhs, &rhs_frozen);
    defer composed.deinit();
    var eager = try sp_mod.shortestPath(W, alloc, &composed);
    defer eager.deinit();

    try std.testing.expectEqual(eager.numStates(), lazy_mut.numStates());
    try std.testing.expectEqual(eager.numStates(), lazy_frozen.numStates());
    try std.testing.expectEqual(eager.arcs(0)[0].olabel, lazy_frozen.arcs(0)[0].olabel);
    try std.testing.expectEqual(@as(Label, 'Y'), lazy_frozen.arcs(0)[0].olabel);
}

test "composeShortestPath: negative weights handle dead vs live negative cycle" {
    const alloc = std.testing.allocator;
    const W = weight_mod.TropicalWeight;
    const Arc = arc_mod.Arc(W);

    var lhs = mutable_fst_mod.MutableFst(W).init(alloc);
    defer lhs.deinit();
    try lhs.addStates(2);
    lhs.setStart(0);
    lhs.setFinal(1, W.one);
    try lhs.addArc(0, Arc.init('a', 'a', W.one, 1));
    try lhs.addArc(0, Arc.init('d', 'd', W.one, 1));

    var rhs = mutable_fst_mod.MutableFst(W).init(alloc);
    defer rhs.deinit();
    try rhs.addStates(4);
    rhs.setStart(0);
    rhs.setFinal(1, W.one);
    try rhs.addArc(0, Arc.init('a', 'A', W.init(-10.0), 1));
    // Dead negative cycle unreachable to final state 1.
    try rhs.addArc(0, Arc.init('d', 'D', W.init(1.0), 2));
    try rhs.addArc(2, Arc.init(epsilon, 'Z', W.init(-5.0), 3));
    try rhs.addArc(3, Arc.init(epsilon, 'Z', W.init(-5.0), 2));

    var sp = try composeShortestPath(W, alloc, &lhs, &rhs);
    defer sp.deinit();
    try std.testing.expectEqual(@as(Label, 'A'), sp.arcs(0)[0].olabel);

    // Connect cycle to final -> Unbounded.
    try rhs.addArc(3, Arc.init(epsilon, 'Q', W.one, 1));
    try std.testing.expectError(error.Unbounded, composeShortestPath(W, alloc, &lhs, &rhs));
}
