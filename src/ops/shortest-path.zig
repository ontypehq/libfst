const std = @import("std");
const Allocator = std.mem.Allocator;
const arc_mod = @import("../arc.zig");
const weight_mod = @import("../weight.zig");
const mutable_fst_mod = @import("../mutable-fst.zig");

const Label = arc_mod.Label;
const StateId = arc_mod.StateId;
const no_state = arc_mod.no_state;

pub const ShortestPathError = error{
    OutOfMemory,
    InvalidWeight,
    WeightOverflow,
    Unbounded,
};

fn validateWeightType(comptime W: type) void {
    if (W != weight_mod.TropicalWeight and W != weight_mod.LogWeight) {
        @compileError("shortestPath: unsupported arc weight type");
    }
}

/// Canonical lexicographic path rank:
///   (dist, arc_cnt, prev_state, arc_idx)
/// Breaking equal-weight ties by `arc_cnt` ensures zero-weight cycles never
/// improve an existing path and guarantees deterministic results.
pub fn PathRank(comptime W: type) type {
    return struct {
        const Self = @This();

        dist: W,
        arc_cnt: u32,
        prev_state: StateId,
        arc_idx: u32,

        pub fn compare(a: Self, b: Self) std.math.Order {
            const wo = W.compare(a.dist, b.dist);
            if (wo != .eq) return wo;
            if (a.arc_cnt != b.arc_cnt) return std.math.order(a.arc_cnt, b.arc_cnt);
            if (a.prev_state != b.prev_state) return std.math.order(a.prev_state, b.prev_state);
            return std.math.order(a.arc_idx, b.arc_idx);
        }

        pub fn isBetterThan(a: Self, b: Self) bool {
            return Self.compare(a, b) == .lt;
        }
    };
}

/// Canonical comparison across distinct accepting final states.
pub fn FinalRank(comptime W: type) type {
    return struct {
        const Self = @This();

        total: W,
        arc_cnt: u32,
        final_state: StateId,

        pub fn isBetterThan(a: Self, b: Self) bool {
            const wo = W.compare(a.total, b.total);
            if (wo != .eq) return wo == .lt;
            if (a.arc_cnt != b.arc_cnt) return a.arc_cnt < b.arc_cnt;
            return a.final_state < b.final_state;
        }
    };
}

/// Immutable backtrace node; prevents parent-pointer cycles and supports path recovery.
pub fn BackNode(comptime W: type) type {
    return struct {
        parent_node: u32,
        ilabel: Label,
        olabel: Label,
        weight: W,
    };
}

pub const no_back_node: u32 = std.math.maxInt(u32);

/// Reconstruct a linear single-path `MutableFst(W)` from an immutable `BackNode` chain.
pub fn buildLinearPathFst(
    comptime W: type,
    allocator: Allocator,
    nodes: []const BackNode(W),
    end_node: u32,
    final_weight: W,
) ShortestPathError!mutable_fst_mod.MutableFst(W) {
    var path_len: usize = 0;
    var cur = end_node;
    while (cur != no_back_node and nodes[cur].parent_node != no_back_node) {
        path_len += 1;
        cur = nodes[cur].parent_node;
    }

    var out = mutable_fst_mod.MutableFst(W).init(allocator);
    errdefer out.deinit();

    try out.addStates(path_len + 1);
    out.setStart(0);
    out.setFinal(@intCast(path_len), final_weight.canonicalize());

    // Pre-allocate 1 arc slot per state 0..path_len-1, then populate in reverse.
    var pos: usize = path_len;
    cur = end_node;
    while (pos > 0) {
        pos -= 1;
        const n = nodes[cur];
        const s: StateId = @intCast(pos);
        try out.addArc(s, arc_mod.Arc(W).init(n.ilabel, n.olabel, n.weight, s + 1));
        cur = n.parent_node;
    }

    return out;
}

/// Single best path in `fst` under semiring `W`.
///
/// - When all finite arc weights are non-negative, runs Dijkstra with early
///   termination (when all final weights are also non-negative).
/// - When negative arc weights are present, restricts to forward-reachable and
///   co-accessible states first so unreachable/dead negative cycles are ignored,
///   then runs cycle-checked SPFA (`error.Unbounded` on live negative cycles).
pub fn shortestPath(
    comptime W: type,
    allocator: Allocator,
    fst: *const mutable_fst_mod.MutableFst(W),
) ShortestPathError!mutable_fst_mod.MutableFst(W) {
    validateWeightType(W);

    const n_states = fst.numStates();
    if (n_states == 0 or fst.start() == no_state) {
        return mutable_fst_mod.MutableFst(W).init(allocator);
    }

    var has_negative_arc = false;
    var min_final: f64 = 0.0;
    for (0..n_states) |idx| {
        const s: StateId = @intCast(idx);
        const fw = fst.finalWeight(s);
        if (!fw.isValid()) return error.InvalidWeight;
        if (!fw.isZero() and fw.value < min_final) min_final = fw.value;

        for (fst.arcs(s)) |a| {
            if (!a.weight.isValid()) return error.InvalidWeight;
            if (a.weight.isZero()) continue;
            if (!a.weight.isNonNegative()) has_negative_arc = true;
        }
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch_alloc = arena.allocator();

    if (!has_negative_arc) {
        return runDijkstra(W, allocator, scratch_alloc, fst, min_final);
    }
    return runNegativeSpfa(W, allocator, scratch_alloc, fst);
}

fn runDijkstra(
    comptime W: type,
    out_alloc: Allocator,
    scratch_alloc: Allocator,
    fst: *const mutable_fst_mod.MutableFst(W),
    min_final: f64,
) ShortestPathError!mutable_fst_mod.MutableFst(W) {
    const Rank = PathRank(W);
    const FRank = FinalRank(W);
    const Node = BackNode(W);
    const n_states = fst.numStates();

    const HeapItem = struct {
        rank: Rank,
        state: StateId,
        node_idx: u32,
    };

    const pq_cmp = struct {
        fn cmp(_: void, a: HeapItem, b: HeapItem) std.math.Order {
            const ro = Rank.compare(a.rank, b.rank);
            if (ro != .eq) return ro;
            return std.math.order(a.state, b.state);
        }
    }.cmp;

    const settled = try scratch_alloc.alloc(bool, n_states);
    @memset(settled, false);
    const has_rank = try scratch_alloc.alloc(bool, n_states);
    @memset(has_rank, false);
    const best_rank = try scratch_alloc.alloc(Rank, n_states);
    const best_node = try scratch_alloc.alloc(u32, n_states);

    var nodes: std.ArrayList(Node) = .empty;
    try nodes.append(scratch_alloc, .{
        .parent_node = no_back_node,
        .ilabel = 0,
        .olabel = 0,
        .weight = W.one,
    });

    var pq = std.PriorityQueue(HeapItem, void, pq_cmp).initContext({});
    const start_s = fst.start();
    const start_rank = Rank{
        .dist = W.one.canonicalize(),
        .arc_cnt = 0,
        .prev_state = 0,
        .arc_idx = 0,
    };
    has_rank[start_s] = true;
    best_rank[start_s] = start_rank;
    best_node[start_s] = 0;
    try pq.push(scratch_alloc, .{ .rank = start_rank, .state = start_s, .node_idx = 0 });

    var has_best_final = false;
    var best_final: FRank = undefined;
    var best_final_node: u32 = no_back_node;

    while (pq.pop()) |item| {
        if (settled[item.state] or item.node_idx != best_node[item.state]) continue;
        if (has_best_final and min_final >= 0.0 and W.compare(item.rank.dist, best_final.total) == .gt) {
            break;
        }
        settled[item.state] = true;

        const fw = fst.finalWeight(item.state);
        if (!fw.isZero()) {
            const total = (try item.rank.dist.timesChecked(fw)).canonicalize();
            const cand_final = FRank{
                .total = total,
                .arc_cnt = item.rank.arc_cnt,
                .final_state = item.state,
            };
            if (!has_best_final or cand_final.isBetterThan(best_final)) {
                has_best_final = true;
                best_final = cand_final;
                best_final_node = item.node_idx;
            }
        }

        for (fst.arcs(item.state), 0..) |a, arc_idx| {
            if (a.weight.isZero()) continue;
            if (settled[a.nextstate]) continue;

            const ndist = (try item.rank.dist.timesChecked(a.weight)).canonicalize();
            const ncnt = std.math.add(u32, item.rank.arc_cnt, 1) catch return error.WeightOverflow;
            const cand = Rank{
                .dist = ndist,
                .arc_cnt = ncnt,
                .prev_state = item.state,
                .arc_idx = @intCast(arc_idx),
            };
            if (!has_rank[a.nextstate] or cand.isBetterThan(best_rank[a.nextstate])) {
                const new_node: u32 = @intCast(nodes.items.len);
                try nodes.append(scratch_alloc, .{
                    .parent_node = item.node_idx,
                    .ilabel = a.ilabel,
                    .olabel = a.olabel,
                    .weight = a.weight,
                });
                has_rank[a.nextstate] = true;
                best_rank[a.nextstate] = cand;
                best_node[a.nextstate] = new_node;
                try pq.push(scratch_alloc, .{ .rank = cand, .state = a.nextstate, .node_idx = new_node });
            }
        }
    }

    if (!has_best_final) {
        return mutable_fst_mod.MutableFst(W).init(out_alloc);
    }
    return buildLinearPathFst(W, out_alloc, nodes.items, best_final_node, fst.finalWeight(best_final.final_state));
}

fn runNegativeSpfa(
    comptime W: type,
    out_alloc: Allocator,
    scratch_alloc: Allocator,
    fst: *const mutable_fst_mod.MutableFst(W),
) ShortestPathError!mutable_fst_mod.MutableFst(W) {
    const Rank = PathRank(W);
    const FRank = FinalRank(W);
    const Node = BackNode(W);
    const n_states = fst.numStates();
    const start_s = fst.start();

    // 1. Forward reachability from `start`.
    const reachable = try scratch_alloc.alloc(bool, n_states);
    @memset(reachable, false);
    const bfs_q = try scratch_alloc.alloc(StateId, n_states);

    reachable[start_s] = true;
    bfs_q[0] = start_s;
    var q_head: usize = 0;
    var q_tail: usize = 1;
    var reach_edges: usize = 0;
    while (q_head < q_tail) : (q_head += 1) {
        const u = bfs_q[q_head];
        for (fst.arcs(u)) |a| {
            if (a.weight.isZero()) continue;
            reach_edges += 1;
            if (!reachable[a.nextstate]) {
                reachable[a.nextstate] = true;
                bfs_q[q_tail] = a.nextstate;
                q_tail += 1;
            }
        }
    }

    // 2. Build reverse CSR over reachable edges and compute co-accessibility.
    const rev_offsets = try scratch_alloc.alloc(u32, n_states + 1);
    @memset(rev_offsets, 0);
    for (0..q_tail) |qi| {
        const u = bfs_q[qi];
        for (fst.arcs(u)) |a| {
            if (a.weight.isZero()) continue;
            rev_offsets[a.nextstate + 1] += 1;
        }
    }
    for (1..n_states + 1) |i| {
        rev_offsets[i] += rev_offsets[i - 1];
    }
    const rev_cursor = try scratch_alloc.alloc(u32, n_states);
    @memcpy(rev_cursor, rev_offsets[0..n_states]);
    const rev_srcs = try scratch_alloc.alloc(StateId, reach_edges);
    for (0..q_tail) |qi| {
        const u = bfs_q[qi];
        for (fst.arcs(u)) |a| {
            if (a.weight.isZero()) continue;
            const pos = rev_cursor[a.nextstate];
            rev_cursor[a.nextstate] = pos + 1;
            rev_srcs[pos] = u;
        }
    }

    const coaccessible = try scratch_alloc.alloc(bool, n_states);
    @memset(coaccessible, false);
    q_head = 0;
    q_tail = 0;
    for (0..n_states) |idx| {
        const s: StateId = @intCast(idx);
        if (reachable[s] and !fst.finalWeight(s).isZero()) {
            coaccessible[s] = true;
            bfs_q[q_tail] = s;
            q_tail += 1;
        }
    }
    while (q_head < q_tail) : (q_head += 1) {
        const v = bfs_q[q_head];
        for (rev_srcs[rev_offsets[v]..rev_offsets[v + 1]]) |u| {
            if (!coaccessible[u]) {
                coaccessible[u] = true;
                bfs_q[q_tail] = u;
                q_tail += 1;
            }
        }
    }

    if (!coaccessible[start_s]) {
        return mutable_fst_mod.MutableFst(W).init(out_alloc);
    }
    // `q_tail` equals the exact number of states that are both reachable and co-accessible (`live`).
    const n_live: u32 = @intCast(q_tail);

    // 3. Cycle-checked SPFA over `live` subgraph only (dead negative cycles excluded).
    const has_rank = try scratch_alloc.alloc(bool, n_states);
    @memset(has_rank, false);
    const best_rank = try scratch_alloc.alloc(Rank, n_states);
    const best_node = try scratch_alloc.alloc(u32, n_states);
    const in_queue = try scratch_alloc.alloc(bool, n_states);
    @memset(in_queue, false);

    var nodes: std.ArrayList(Node) = .empty;
    try nodes.append(scratch_alloc, .{
        .parent_node = no_back_node,
        .ilabel = 0,
        .olabel = 0,
        .weight = W.one,
    });

    // Ring buffer of capacity `n_states` (no state enters twice simultaneously).
    const ring = bfs_q;
    var r_head: usize = 0;
    var r_tail: usize = 0;
    var r_len: usize = 0;

    has_rank[start_s] = true;
    best_rank[start_s] = .{
        .dist = W.one.canonicalize(),
        .arc_cnt = 0,
        .prev_state = 0,
        .arc_idx = 0,
    };
    best_node[start_s] = 0;
    in_queue[start_s] = true;
    ring[r_tail] = start_s;
    r_tail = (r_tail + 1) % n_states;
    r_len = 1;

    while (r_len > 0) {
        const u = ring[r_head];
        r_head = (r_head + 1) % n_states;
        r_len -= 1;
        in_queue[u] = false;

        const u_rank = best_rank[u];
        const u_node = best_node[u];

        for (fst.arcs(u), 0..) |a, arc_idx| {
            if (a.weight.isZero()) continue;
            const v = a.nextstate;
            if (!coaccessible[v]) continue; // `unreachable` states already cannot have `coaccessible == true`

            const ndist = (try u_rank.dist.timesChecked(a.weight)).canonicalize();
            const ncnt = std.math.add(u32, u_rank.arc_cnt, 1) catch return error.WeightOverflow;
            const cand = Rank{
                .dist = ndist,
                .arc_cnt = ncnt,
                .prev_state = u,
                .arc_idx = @intCast(arc_idx),
            };
            if (!has_rank[v] or cand.isBetterThan(best_rank[v])) {
                // Any simple path in `live` has at most `n_live - 1` arcs; reaching
                // `n_live` under canonical zero-cycle-rejecting order witnesses a live negative cycle.
                if (ncnt >= n_live) return error.Unbounded;

                const new_node: u32 = @intCast(nodes.items.len);
                try nodes.append(scratch_alloc, .{
                    .parent_node = u_node,
                    .ilabel = a.ilabel,
                    .olabel = a.olabel,
                    .weight = a.weight,
                });
                has_rank[v] = true;
                best_rank[v] = cand;
                best_node[v] = new_node;

                if (!in_queue[v]) {
                    in_queue[v] = true;
                    ring[r_tail] = v;
                    r_tail = (r_tail + 1) % n_states;
                    r_len += 1;
                }
            }
        }
    }

    var has_best_final = false;
    var best_final: FRank = undefined;
    var best_final_node: u32 = no_back_node;
    for (0..n_states) |idx| {
        const s: StateId = @intCast(idx);
        if (!coaccessible[s] or !has_rank[s]) continue;
        const fw = fst.finalWeight(s);
        if (fw.isZero()) continue;
        const total = (try best_rank[s].dist.timesChecked(fw)).canonicalize();
        const cand_final = FRank{
            .total = total,
            .arc_cnt = best_rank[s].arc_cnt,
            .final_state = s,
        };
        if (!has_best_final or cand_final.isBetterThan(best_final)) {
            has_best_final = true;
            best_final = cand_final;
            best_final_node = best_node[s];
        }
    }

    if (!has_best_final) {
        return mutable_fst_mod.MutableFst(W).init(out_alloc);
    }
    return buildLinearPathFst(W, out_alloc, nodes.items, best_final_node, fst.finalWeight(best_final.final_state));
}

test "shortestPath: empty and unreachable final" {
    const alloc = std.testing.allocator;
    const W = weight_mod.TropicalWeight;
    const Arc = arc_mod.Arc(W);

    var empty = mutable_fst_mod.MutableFst(W).init(alloc);
    defer empty.deinit();
    var r0 = try shortestPath(W, alloc, &empty);
    defer r0.deinit();
    try std.testing.expectEqual(@as(usize, 0), r0.numStates());

    var no_final = mutable_fst_mod.MutableFst(W).init(alloc);
    defer no_final.deinit();
    try no_final.addStates(2);
    no_final.setStart(0);
    try no_final.addArc(0, Arc.init('a', 'b', W.init(1.0), 1));
    var r1 = try shortestPath(W, alloc, &no_final);
    defer r1.deinit();
    try std.testing.expectEqual(@as(usize, 0), r1.numStates());
}

test "shortestPath: selects minimum weight diamond path" {
    const alloc = std.testing.allocator;
    const W = weight_mod.TropicalWeight;
    const Arc = arc_mod.Arc(W);

    var fst = mutable_fst_mod.MutableFst(W).init(alloc);
    defer fst.deinit();
    try fst.addStates(4);
    fst.setStart(0);
    fst.setFinal(3, W.init(0.5));
    try fst.addArc(0, Arc.init('a', 'x', W.init(5.0), 1));
    try fst.addArc(1, Arc.init('b', 'y', W.init(5.0), 3));
    try fst.addArc(0, Arc.init('c', 'z', W.init(1.0), 2));
    try fst.addArc(2, Arc.init('d', 'w', W.init(2.0), 3));

    var sp = try shortestPath(W, alloc, &fst);
    defer sp.deinit();

    try std.testing.expectEqual(@as(usize, 3), sp.numStates());
    try std.testing.expectEqual(@as(Label, 'c'), sp.arcs(0)[0].ilabel);
    try std.testing.expectEqual(@as(Label, 'd'), sp.arcs(1)[0].ilabel);
    try std.testing.expectEqual(@as(f64, 0.5), sp.finalWeight(2).value);
}

test "shortestPath: terminates cleanly on zero-weight self-loop with canonical tie-break" {
    const alloc = std.testing.allocator;
    const W = weight_mod.TropicalWeight;
    const Arc = arc_mod.Arc(W);

    var fst = mutable_fst_mod.MutableFst(W).init(alloc);
    defer fst.deinit();
    try fst.addStates(3);
    fst.setStart(0);
    fst.setFinal(2, W.one);
    try fst.addArc(0, Arc.init(0, 0, W.one, 1));
    try fst.addArc(1, Arc.init(0, 0, W.one, 1)); // zero-weight self-loop
    try fst.addArc(1, Arc.init('a', 'b', W.one, 2));

    var sp = try shortestPath(W, alloc, &fst);
    defer sp.deinit();

    try std.testing.expectEqual(@as(usize, 3), sp.numStates());
    try std.testing.expectEqual(@as(Label, 0), sp.arcs(0)[0].ilabel);
    try std.testing.expectEqual(@as(Label, 'a'), sp.arcs(1)[0].ilabel);
    try std.testing.expectEqual(@as(Label, 'b'), sp.arcs(1)[0].olabel);
}

test "shortestPath: negative DAG and dead negative cycle vs live negative cycle" {
    const alloc = std.testing.allocator;
    const W = weight_mod.TropicalWeight;
    const Arc = arc_mod.Arc(W);

    // Negative DAG + dead negative cycle (3 <-> 4 cannot reach final state 2).
    var dead_neg = mutable_fst_mod.MutableFst(W).init(alloc);
    defer dead_neg.deinit();
    try dead_neg.addStates(5);
    dead_neg.setStart(0);
    dead_neg.setFinal(2, W.one);
    try dead_neg.addArc(0, Arc.init(0, 'i', W.init(-200.0), 1));
    try dead_neg.addArc(1, Arc.init('1', '1', W.init(10.0), 2));
    try dead_neg.addArc(0, Arc.init('d', 'd', W.init(1.0), 3));
    try dead_neg.addArc(3, Arc.init('e', 'e', W.init(-5.0), 4));
    try dead_neg.addArc(4, Arc.init('f', 'f', W.init(-5.0), 3));

    var sp = try shortestPath(W, alloc, &dead_neg);
    defer sp.deinit();
    try std.testing.expectEqual(@as(usize, 3), sp.numStates());
    try std.testing.expectEqual(@as(Label, 'i'), sp.arcs(0)[0].olabel);
    try std.testing.expectEqual(@as(f64, -200.0), sp.arcs(0)[0].weight.value);

    // Now make the negative cycle co-accessible to final state 2 -> error.Unbounded.
    try dead_neg.addArc(4, Arc.init('x', 'x', W.init(1000.0), 2));
    try std.testing.expectError(error.Unbounded, shortestPath(W, alloc, &dead_neg));
}

test "shortestPath: non-negative arcs with negative final weight picks true minimum" {
    const alloc = std.testing.allocator;
    const W = weight_mod.TropicalWeight;
    const Arc = arc_mod.Arc(W);

    var fst = mutable_fst_mod.MutableFst(W).init(alloc);
    defer fst.deinit();
    try fst.addStates(3);
    fst.setStart(0);
    fst.setFinal(1, W.one); // total 1.0
    fst.setFinal(2, W.init(-100.0)); // total 10.0 - 100.0 = -90.0
    try fst.addArc(0, Arc.init('a', 'a', W.init(1.0), 1));
    try fst.addArc(0, Arc.init('b', 'b', W.init(10.0), 2));

    var sp = try shortestPath(W, alloc, &fst);
    defer sp.deinit();
    try std.testing.expectEqual(@as(usize, 2), sp.numStates());
    try std.testing.expectEqual(@as(Label, 'b'), sp.arcs(0)[0].ilabel);
    try std.testing.expectEqual(@as(f64, -100.0), sp.finalWeight(1).value);
}
