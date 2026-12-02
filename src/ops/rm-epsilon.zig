const std = @import("std");
const arc_mod = @import("../arc.zig");
const weight_mod = @import("../weight.zig");
const mutable_fst_mod = @import("../mutable-fst.zig");

const Label = arc_mod.Label;
const StateId = arc_mod.StateId;
const epsilon = arc_mod.epsilon;
const no_state = arc_mod.no_state;
const Allocator = std.mem.Allocator;

/// Remove double-epsilon (`0:0`) transitions from an FST.
/// Preserves single-tape epsilon transitions (`0:x` and `x:0`).
/// Computes exact semiring epsilon closure `E*` including parallel paths and cycles.
pub fn rmEpsilon(comptime W: type, allocator: Allocator, fst: *const mutable_fst_mod.MutableFst(W)) !mutable_fst_mod.MutableFst(W) {
    const A = arc_mod.Arc(W);
    const num_states = fst.numStates();
    const start_s = fst.start();
    if (num_states == 0 or start_s == no_state or start_s >= num_states) {
        return mutable_fst_mod.MutableFst(W).init(allocator);
    }

    var has_any_eps = false;
    outer: for (0..num_states) |i| {
        for (fst.arcs(@intCast(i))) |a| {
            if (a.isEpsilon()) {
                has_any_eps = true;
                break :outer;
            }
        }
    }
    if (!has_any_eps) {
        return fst.clone(allocator);
    }

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Build flat CSR of finite-weight double-epsilon (0:0) transitions.
    const eps_offsets = try arena.alloc(u32, num_states + 1);
    @memset(eps_offsets, 0);
    const has_non_eps = try arena.alloc(bool, num_states);
    @memset(has_non_eps, false);

    var total_eps: usize = 0;
    var has_neg_eps = false;
    for (0..num_states) |i| {
        const s: StateId = @intCast(i);
        for (fst.arcs(s)) |a| {
            if (a.isEpsilon()) {
                if (!a.weight.isZero()) {
                    if (a.weight.value < 0.0) has_neg_eps = true;
                    eps_offsets[i + 1] += 1;
                    total_eps += 1;
                }
            } else if (!a.weight.isZero()) {
                has_non_eps[i] = true;
            }
        }
    }
    for (1..num_states + 1) |i| {
        eps_offsets[i] += eps_offsets[i - 1];
    }

    const eps_dsts = try arena.alloc(StateId, total_eps);
    const eps_ws = try arena.alloc(W, total_eps);
    const eps_write = try arena.alloc(u32, num_states);
    @memcpy(eps_write, eps_offsets[0..num_states]);
    for (0..num_states) |i| {
        const s: StateId = @intCast(i);
        for (fst.arcs(s)) |a| {
            if (a.isEpsilon() and !a.weight.isZero()) {
                const pos = eps_write[i];
                eps_dsts[pos] = a.nextstate;
                eps_ws[pos] = a.weight.canonicalize();
                eps_write[i] = pos + 1;
            }
        }
    }

    const scc = try computeDoubleEpsSccs(arena, num_states, eps_offsets, eps_dsts);

    var result = mutable_fst_mod.MutableFst(W).init(allocator);
    errdefer result.deinit();
    try result.addStates(num_states);
    result.setStart(start_s);

    if (comptime W == weight_mod.LogWeight) {
        try rmEpsilonLog(W, arena, fst, &result, eps_offsets, eps_dsts, eps_ws, scc);
    } else {
        try rmEpsilonTropical(W, arena, fst, &result, eps_offsets, eps_dsts, eps_ws, has_non_eps, scc.eps_has_cycles and has_neg_eps);
    }
    _ = A;

    return result;
}

fn rmEpsilonTropical(
    comptime W: type,
    arena: Allocator,
    fst: *const mutable_fst_mod.MutableFst(W),
    result: *mutable_fst_mod.MutableFst(W),
    eps_offsets: []const u32,
    eps_dsts: []const StateId,
    eps_ws: []const W,
    has_non_eps: []const bool,
    check_neg_cycles: bool,
) !void {
    const A = arc_mod.Arc(W);
    const num_states = fst.numStates();

    const dist_gen = try arena.alloc(u32, num_states);
    @memset(dist_gen, 0);
    const in_q_gen = try arena.alloc(u32, num_states);
    @memset(in_q_gen, 0);
    const reach_gen = try arena.alloc(u32, num_states);
    @memset(reach_gen, 0);
    const dist = try arena.alloc(W, num_states);

    var closure_nodes: std.ArrayList(StateId) = .empty;
    var q: std.ArrayList(StateId) = .empty;
    var next_q: std.ArrayList(StateId) = .empty;
    var reach_q: std.ArrayList(StateId) = .empty;
    var gen: u32 = 0;

    for (0..num_states) |i| {
        const s: StateId = @intCast(i);
        if (eps_offsets[i] == eps_offsets[i + 1]) {
            const fw = fst.finalWeight(s);
            if (!fw.isZero()) result.setFinal(s, fw);
            for (fst.arcs(s)) |a| {
                if (!a.isEpsilon()) {
                    try result.addArc(s, A.init(a.ilabel, a.olabel, a.weight, a.nextstate));
                }
            }
            continue;
        }

        gen += 1;
        closure_nodes.clearRetainingCapacity();
        q.clearRetainingCapacity();

        dist_gen[s] = gen;
        dist[s] = W.one;
        try closure_nodes.append(arena, s);
        in_q_gen[s] = gen;
        try q.append(arena, s);

        if (!check_neg_cycles) {
            var qi: usize = 0;
            while (qi < q.items.len) : (qi += 1) {
                const u = q.items[qi];
                in_q_gen[u] = 0;
                const du = dist[u];
                for (eps_offsets[u]..eps_offsets[u + 1]) |ei| {
                    const v = eps_dsts[ei];
                    const nd = try W.timesChecked(du, eps_ws[ei]);
                    if (dist_gen[v] != gen or W.compare(nd, dist[v]) == .lt) {
                        if (dist_gen[v] != gen) {
                            dist_gen[v] = gen;
                            try closure_nodes.append(arena, v);
                        }
                        dist[v] = nd;
                        if (in_q_gen[v] != gen) {
                            in_q_gen[v] = gen;
                            try q.append(arena, v);
                        }
                    }
                }
            }
        } else {
            // Collect 0:0 reachable nodes for tight Bellman-Ford round bound.
            var bfs_i: usize = 0;
            reach_gen[s] = gen;
            reach_q.clearRetainingCapacity();
            try reach_q.append(arena, s);
            while (bfs_i < reach_q.items.len) : (bfs_i += 1) {
                const u = reach_q.items[bfs_i];
                for (eps_offsets[u]..eps_offsets[u + 1]) |ei| {
                    const v = eps_dsts[ei];
                    if (reach_gen[v] != gen) {
                        reach_gen[v] = gen;
                        try reach_q.append(arena, v);
                    }
                }
            }
            const max_rounds = reach_q.items.len;

            var q_ep: u32 = gen;
            var round: usize = 0;
            while (q.items.len > 0) {
                q_ep += 1;
                next_q.clearRetainingCapacity();
                for (q.items) |u| {
                    const du = dist[u];
                    for (eps_offsets[u]..eps_offsets[u + 1]) |ei| {
                        const v = eps_dsts[ei];
                        const nd = try W.timesChecked(du, eps_ws[ei]);
                        if (dist_gen[v] != gen or W.compare(nd, dist[v]) == .lt) {
                            if (dist_gen[v] != gen) {
                                dist_gen[v] = gen;
                                try closure_nodes.append(arena, v);
                            }
                            dist[v] = nd;
                            if (in_q_gen[v] != q_ep) {
                                in_q_gen[v] = q_ep;
                                try next_q.append(arena, v);
                            }
                        }
                    }
                }
                round += 1;
                if (next_q.items.len > 0 and round >= max_rounds) {
                    // Check if any node reachable via 0:0 from next_q has final weight or non-0:0 arc.
                    q_ep += 1;
                    var ck_i: usize = 0;
                    for (next_q.items) |seed| {
                        reach_gen[seed] = q_ep;
                    }
                    while (ck_i < next_q.items.len) : (ck_i += 1) {
                        const x = next_q.items[ck_i];
                        if (!fst.finalWeight(x).isZero() or has_non_eps[x]) {
                            return error.Unbounded;
                        }
                        for (eps_offsets[x]..eps_offsets[x + 1]) |ei| {
                            const y = eps_dsts[ei];
                            if (reach_gen[y] != q_ep) {
                                reach_gen[y] = q_ep;
                                try next_q.append(arena, y);
                            }
                        }
                    }
                    break;
                }
                std.mem.swap(std.ArrayList(StateId), &q, &next_q);
            }
            gen = q_ep + 1;
        }

        var final_w = W.zero;
        for (closure_nodes.items) |ec| {
            const fw = fst.finalWeight(ec);
            if (!fw.isZero()) {
                final_w = W.plus(final_w, try W.timesChecked(dist[ec], fw));
            }
        }
        if (!final_w.isZero()) {
            result.setFinal(s, final_w);
        }

        for (closure_nodes.items) |ec| {
            const ec_w = dist[ec];
            for (fst.arcs(ec)) |a| {
                if (!a.isEpsilon()) {
                    try result.addArc(s, A.init(
                        a.ilabel,
                        a.olabel,
                        try W.timesChecked(ec_w, a.weight),
                        a.nextstate,
                    ));
                }
            }
        }
    }
}

fn rmEpsilonLog(
    comptime W: type,
    arena: Allocator,
    fst: *const mutable_fst_mod.MutableFst(W),
    result: *mutable_fst_mod.MutableFst(W),
    eps_offsets: []const u32,
    eps_dsts: []const StateId,
    eps_ws: []const W,
    scc: DoubleEpsSccResult,
) !void {
    const A = arc_mod.Arc(W);
    const num_states = fst.numStates();

    const ClosureEntry = struct { state: StateId, weight: W };
    const closures = try arena.alloc(?[]const ClosureEntry, num_states);
    @memset(closures, null);

    const acc_gen = try arena.alloc(u32, num_states);
    @memset(acc_gen, 0);
    const acc_w = try arena.alloc(W, num_states);
    const local_idx = try arena.alloc(u32, num_states);
    @memset(local_idx, std.math.maxInt(u32));

    var acc_list: std.ArrayList(StateId) = .empty;
    var gen: u32 = 0;

    // Tarjan emits SCCs in reverse topological order.
    for (0..scc.num_sccs) |scc_idx| {
        const members = scc.scc_members[scc.scc_offsets[scc_idx]..scc.scc_offsets[scc_idx + 1]];
        const is_cyclic = scc.scc_is_cyclic[scc_idx];

        if (!is_cyclic) {
            const u = members[0];
            if (eps_offsets[u] == eps_offsets[u + 1]) {
                // Trivial singleton with no outgoing 0:0 arcs: keep closures[u] = null (represents {(u, One)}).
                continue;
            }
            gen += 1;
            acc_list.clearRetainingCapacity();
            acc_gen[u] = gen;
            acc_w[u] = W.one;
            try acc_list.append(arena, u);

            for (eps_offsets[u]..eps_offsets[u + 1]) |ei| {
                const v = eps_dsts[ei];
                const ew = eps_ws[ei];
                if (closures[v]) |vc| {
                    for (vc) |entry| {
                        const contrib = try W.timesChecked(ew, entry.weight);
                        if (acc_gen[entry.state] != gen) {
                            acc_gen[entry.state] = gen;
                            acc_w[entry.state] = contrib;
                            try acc_list.append(arena, entry.state);
                        } else {
                            acc_w[entry.state] = W.plus(acc_w[entry.state], contrib);
                        }
                    }
                } else {
                    if (acc_gen[v] != gen) {
                        acc_gen[v] = gen;
                        acc_w[v] = ew;
                        try acc_list.append(arena, v);
                    } else {
                        acc_w[v] = W.plus(acc_w[v], ew);
                    }
                }
            }

            const row = try arena.alloc(ClosureEntry, acc_list.items.len);
            for (acc_list.items, 0..) |st, idx| {
                row[idx] = .{ .state = st, .weight = acc_w[st] };
            }
            closures[u] = row;
        } else {
            // Cyclic SCC: solve (I - P) * B = I where P_{ab} = sum_{a->b} exp(-w).
            const k = members.len;
            for (members, 0..) |m, idx| local_idx[m] = @intCast(idx);
            defer for (members) |m| {
                local_idx[m] = std.math.maxInt(u32);
            };

            const mat_a = try arena.alloc(f64, k * k);
            const mat_b = try arena.alloc(f64, k * k);
            @memset(mat_a, 0.0);
            @memset(mat_b, 0.0);
            for (0..k) |r| {
                mat_a[r * k + r] = 1.0;
                mat_b[r * k + r] = 1.0;
            }

            for (members, 0..) |m, r| {
                for (eps_offsets[m]..eps_offsets[m + 1]) |ei| {
                    const v = eps_dsts[ei];
                    const c = local_idx[v];
                    if (c == std.math.maxInt(u32)) continue;
                    const p = @exp(-eps_ws[ei].value);
                    if (!std.math.isFinite(p)) return error.DivergentEpsilonClosure;
                    mat_a[r * k + c] -= p;
                }
            }

            // Gauss-Jordan without row swaps: I - P is an M-matrix iff all diagonal pivots > 0 and B >= 0.
            for (0..k) |piv| {
                const diag = mat_a[piv * k + piv];
                if (!std.math.isFinite(diag) or diag <= 1e-14) return error.DivergentEpsilonClosure;
                const inv_diag = 1.0 / diag;
                for (0..k) |j| {
                    mat_a[piv * k + j] *= inv_diag;
                    mat_b[piv * k + j] *= inv_diag;
                }
                for (0..k) |r| {
                    if (r == piv) continue;
                    const factor = mat_a[r * k + piv];
                    if (factor == 0.0) continue;
                    for (0..k) |j| {
                        mat_a[r * k + j] -= factor * mat_a[piv * k + j];
                        mat_b[r * k + j] -= factor * mat_b[piv * k + j];
                    }
                }
            }

            for (mat_b) |val| {
                if (!std.math.isFinite(val) or val < -1e-12) return error.DivergentEpsilonClosure;
            }

            // Emit full closure row for every member `u` in SCC
            for (members, 0..) |u, r| {
                gen += 1;
                acc_list.clearRetainingCapacity();

                // Internal SCC closure weights
                for (members, 0..) |m, c| {
                    const prob = mat_b[r * k + c];
                    if (prob <= 0.0) continue;
                    const w_int = W.init(-@log(prob));
                    if (!w_int.isValid()) return error.DivergentEpsilonClosure;
                    acc_gen[m] = gen;
                    acc_w[m] = w_int;
                    try acc_list.append(arena, m);

                    // Exiting 0:0 edges from member `m` to nodes outside SCC
                    for (eps_offsets[m]..eps_offsets[m + 1]) |ei| {
                        const v = eps_dsts[ei];
                        if (local_idx[v] != std.math.maxInt(u32)) continue;
                        const prefix_w = try W.timesChecked(w_int, eps_ws[ei]);
                        if (closures[v]) |vc| {
                            for (vc) |entry| {
                                const contrib = try W.timesChecked(prefix_w, entry.weight);
                                if (acc_gen[entry.state] != gen) {
                                    acc_gen[entry.state] = gen;
                                    acc_w[entry.state] = contrib;
                                    try acc_list.append(arena, entry.state);
                                } else {
                                    acc_w[entry.state] = W.plus(acc_w[entry.state], contrib);
                                }
                            }
                        } else {
                            if (acc_gen[v] != gen) {
                                acc_gen[v] = gen;
                                acc_w[v] = prefix_w;
                                try acc_list.append(arena, v);
                            } else {
                                acc_w[v] = W.plus(acc_w[v], prefix_w);
                            }
                        }
                    }
                }

                const row = try arena.alloc(ClosureEntry, acc_list.items.len);
                for (acc_list.items, 0..) |st, idx| {
                    row[idx] = .{ .state = st, .weight = acc_w[st] };
                }
                closures[u] = row;
            }
        }
    }

    for (0..num_states) |i| {
        const s: StateId = @intCast(i);
        if (closures[s]) |row| {
            var final_w = W.zero;
            for (row) |entry| {
                const fw = fst.finalWeight(entry.state);
                if (!fw.isZero()) {
                    final_w = W.plus(final_w, try W.timesChecked(entry.weight, fw));
                }
            }
            if (!final_w.isZero()) result.setFinal(s, final_w);

            for (row) |entry| {
                for (fst.arcs(entry.state)) |a| {
                    if (!a.isEpsilon()) {
                        try result.addArc(s, A.init(
                            a.ilabel,
                            a.olabel,
                            try W.timesChecked(entry.weight, a.weight),
                            a.nextstate,
                        ));
                    }
                }
            }
        } else {
            const fw = fst.finalWeight(s);
            if (!fw.isZero()) result.setFinal(s, fw);
            for (fst.arcs(s)) |a| {
                if (!a.isEpsilon()) {
                    try result.addArc(s, A.init(a.ilabel, a.olabel, a.weight, a.nextstate));
                }
            }
        }
    }
}

const DoubleEpsSccResult = struct {
    scc_offsets: []u32,
    scc_members: []u32,
    scc_is_cyclic: []bool,
    num_sccs: usize,
    eps_has_cycles: bool,
};

fn computeDoubleEpsSccs(
    arena: Allocator,
    n_states: usize,
    eps_offsets: []const u32,
    eps_dsts: []const StateId,
) !DoubleEpsSccResult {
    const unvisited: u32 = std.math.maxInt(u32);
    const indices = try arena.alloc(u32, n_states);
    @memset(indices, unvisited);
    const lowlink = try arena.alloc(u32, n_states);
    const on_stack = try arena.alloc(bool, n_states);
    @memset(on_stack, false);
    const self_loop = try arena.alloc(bool, n_states);
    @memset(self_loop, false);

    var tarjan_stack: std.ArrayList(u32) = .empty;
    var scc_members_list: std.ArrayList(u32) = .empty;
    var scc_offsets_list: std.ArrayList(u32) = .empty;
    var scc_cyclic_list: std.ArrayList(bool) = .empty;
    try scc_offsets_list.append(arena, 0);

    const Frame = struct { u: u32, ei: u32, end: u32, child: ?u32 };
    var dfs_stack: std.ArrayList(Frame) = .empty;
    var next_index: u32 = 0;
    var eps_has_cycles = false;

    for (0..n_states) |root_i| {
        if (indices[root_i] != unvisited) continue;
        const root: u32 = @intCast(root_i);

        indices[root] = next_index;
        lowlink[root] = next_index;
        next_index += 1;
        on_stack[root] = true;
        try tarjan_stack.append(arena, root);
        try dfs_stack.append(arena, .{
            .u = root,
            .ei = eps_offsets[root],
            .end = eps_offsets[root + 1],
            .child = null,
        });

        while (dfs_stack.items.len > 0) {
            const top = &dfs_stack.items[dfs_stack.items.len - 1];
            if (top.child) |v| {
                lowlink[top.u] = @min(lowlink[top.u], lowlink[v]);
                top.child = null;
            }
            if (top.ei < top.end) {
                const ei = top.ei;
                top.ei += 1;
                const v = eps_dsts[ei];
                if (v == top.u) self_loop[top.u] = true;

                if (indices[v] == unvisited) {
                    top.child = v;
                    indices[v] = next_index;
                    lowlink[v] = next_index;
                    next_index += 1;
                    on_stack[v] = true;
                    try tarjan_stack.append(arena, v);
                    try dfs_stack.append(arena, .{
                        .u = v,
                        .ei = eps_offsets[v],
                        .end = eps_offsets[v + 1],
                        .child = null,
                    });
                } else if (on_stack[v]) {
                    lowlink[top.u] = @min(lowlink[top.u], indices[v]);
                }
            } else {
                const u = top.u;
                _ = dfs_stack.pop();
                if (lowlink[u] == indices[u]) {
                    const scc_start = scc_members_list.items.len;
                    while (true) {
                        const member = tarjan_stack.pop().?;
                        on_stack[member] = false;
                        try scc_members_list.append(arena, member);
                        if (member == u) break;
                    }
                    const scc_len = scc_members_list.items.len - scc_start;
                    const cyclic = (scc_len > 1) or self_loop[scc_members_list.items[scc_start]];
                    if (cyclic) eps_has_cycles = true;
                    try scc_cyclic_list.append(arena, cyclic);
                    try scc_offsets_list.append(arena, @intCast(scc_members_list.items.len));
                }
            }
        }
    }

    const scc_offsets = try scc_offsets_list.toOwnedSlice(arena);
    const scc_members = try scc_members_list.toOwnedSlice(arena);
    const scc_is_cyclic = try scc_cyclic_list.toOwnedSlice(arena);

    return .{
        .scc_offsets = scc_offsets,
        .scc_members = scc_members,
        .scc_is_cyclic = scc_is_cyclic,
        .num_sccs = scc_offsets.len - 1,
        .eps_has_cycles = eps_has_cycles,
    };
}

// ── Tests ──

test "rm-epsilon: simple chain" {
    const W = @import("../weight.zig").TropicalWeight;
    const A = arc_mod.Arc(W);
    const allocator = std.testing.allocator;

    var fst = mutable_fst_mod.MutableFst(W).init(allocator);
    defer fst.deinit();

    const s0 = try fst.addState();
    const s1 = try fst.addState();
    const s2 = try fst.addState();
    fst.setStart(s0);
    fst.setFinal(s2, W.one);
    try fst.addArc(s0, A.initEpsilon(W.init(1.0), s1));
    try fst.addArc(s1, A.init('a' + 1, 'a' + 1, W.init(2.0), s2));

    var result = try rmEpsilon(W, allocator, &fst);
    defer result.deinit();

    var found = false;
    for (result.arcs(s0)) |a| {
        if (a.ilabel == 'a' + 1 and a.nextstate == s2) {
            try std.testing.expectApproxEqAbs(@as(f64, 3.0), a.weight.value, 0.001);
            found = true;
        }
    }
    try std.testing.expect(found);
}

test "rm-epsilon: final weight through epsilon and parallel paths" {
    const W = @import("../weight.zig").TropicalWeight;
    const A = arc_mod.Arc(W);
    const allocator = std.testing.allocator;

    var fst = mutable_fst_mod.MutableFst(W).init(allocator);
    defer fst.deinit();

    const s0 = try fst.addState();
    const s1 = try fst.addState();
    fst.setStart(s0);
    fst.setFinal(s1, W.one);
    // Parallel epsilons inserted 5.0 then 1.0 — shortest closure must pick 1.0
    try fst.addArc(s0, A.initEpsilon(W.init(5.0), s1));
    try fst.addArc(s0, A.initEpsilon(W.init(1.0), s1));

    var result = try rmEpsilon(W, allocator, &fst);
    defer result.deinit();

    try std.testing.expect(result.isFinal(0));
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), result.finalWeight(0).value, 0.001);
}

test "rm-epsilon: preserves single-tape epsilon 0:i" {
    const W = @import("../weight.zig").TropicalWeight;
    const A = arc_mod.Arc(W);
    const allocator = std.testing.allocator;

    var fst = mutable_fst_mod.MutableFst(W).init(allocator);
    defer fst.deinit();
    try fst.addStates(2);
    fst.setStart(0);
    fst.setFinal(1, W.one);
    try fst.addArc(0, A.init(epsilon, 'i' + 1, W.init(-200.0), 1));

    var result = try rmEpsilon(W, allocator, &fst);
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 1), result.numArcs(0));
    try std.testing.expectEqual(@as(Label, 'i' + 1), result.arcs(0)[0].olabel);
}

test "rm-epsilon: LogWeight convergent vs divergent self-loops" {
    const LW = weight_mod.LogWeight;
    const LA = arc_mod.Arc(LW);
    const allocator = std.testing.allocator;

    // Convergent: single self-loop with weight ln(2) => sum = 1 + 1/2 + 1/4 + ... = 2 => -ln(2)
    {
        var fst = mutable_fst_mod.MutableFst(LW).init(allocator);
        defer fst.deinit();
        _ = try fst.addState();
        fst.setStart(0);
        fst.setFinal(0, LW.one);
        try fst.addArc(0, LA.initEpsilon(LW.init(@log(@as(f64, 2.0))), 0));

        var res = try rmEpsilon(LW, allocator, &fst);
        defer res.deinit();
        try std.testing.expectApproxEqAbs(-@log(@as(f64, 2.0)), res.finalWeight(0).value, 1e-6);
    }

    // Divergent: two self-loops each with weight ln(2) => spectral radius = 0.5 + 0.5 = 1.0
    {
        var fst = mutable_fst_mod.MutableFst(LW).init(allocator);
        defer fst.deinit();
        _ = try fst.addState();
        fst.setStart(0);
        fst.setFinal(0, LW.one);
        try fst.addArc(0, LA.initEpsilon(LW.init(@log(@as(f64, 2.0))), 0));
        try fst.addArc(0, LA.initEpsilon(LW.init(@log(@as(f64, 2.0))), 0));

        try std.testing.expectError(error.DivergentEpsilonClosure, rmEpsilon(LW, allocator, &fst));
    }
}

test "rm-epsilon: no epsilons" {
    const W = @import("../weight.zig").TropicalWeight;
    const string = @import("../string.zig");
    const allocator = std.testing.allocator;

    var fst = try string.compileString(W, allocator, "abc");
    defer fst.deinit();

    var result = try rmEpsilon(W, allocator, &fst);
    defer result.deinit();

    try std.testing.expectEqual(fst.numStates(), result.numStates());
    try std.testing.expectEqual(fst.totalArcs(), result.totalArcs());
}
