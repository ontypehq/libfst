const std = @import("std");
const arc_mod = @import("arc.zig");
const fst_mod = @import("fst.zig");
const mutable_fst_mod = @import("mutable-fst.zig");
const weight_mod = @import("weight.zig");
const index_mod = @import("transduce-index.zig");

const Label = arc_mod.Label;
const StateId = arc_mod.StateId;
const epsilon = arc_mod.epsilon;
const no_state = arc_mod.no_state;
const Allocator = std.mem.Allocator;

pub const TransduceError = error{
    OutOfMemory,
    NoPath,
    BufferTooSmall,
    Unbounded,
    InvalidByteLabel,
    WeightOverflow,
};

const no_node: u32 = std.math.maxInt(u32);

/// Reusable scratch workspace for zero-allocation steady-state string transduction.
/// Not thread-safe for simultaneous use; create one per thread or pass null for temporary allocation.
pub fn TransduceScratch(comptime W: type) type {
    return struct {
        allocator: Allocator,
        capacity: usize = 0,

        epoch_curr: []u32 = &.{},
        epoch_next: []u32 = &.{},
        cur_epoch_curr: u32 = 0,
        cur_epoch_next: u32 = 0,

        dist_curr: []W = &.{},
        dist_next: []W = &.{},
        arc_cnt_curr: []u32 = &.{},
        arc_cnt_next: []u32 = &.{},
        prev_state_curr: []StateId = &.{},
        prev_state_next: []StateId = &.{},
        tie_idx_curr: []u32 = &.{},
        tie_idx_next: []u32 = &.{},
        node_curr: []u32 = &.{},
        node_next: []u32 = &.{},

        in_q_epoch: []u32 = &.{},
        cur_q_epoch: u32 = 0,

        reach_epoch_a: []u32 = &.{},
        reach_epoch_b: []u32 = &.{},
        cur_reach_epoch: u32 = 0,

        curr_active: std.ArrayList(StateId) = .empty,
        next_active: std.ArrayList(StateId) = .empty,
        eps_queue: std.ArrayList(StateId) = .empty,
        bf_next_queue: std.ArrayList(StateId) = .empty,
        reach_curr: std.ArrayList(StateId) = .empty,
        reach_next: std.ArrayList(StateId) = .empty,
        back_nodes: std.ArrayList(BackNode) = .empty,
        rev_buf: std.ArrayList(u8) = .empty,

        const Self = @This();

        const BackNode = struct {
            prev: u32,
            payload: u32,
            is_eps: bool,
        };

        pub fn init(allocator: Allocator) Self {
            return .{ .allocator = allocator };
        }

        pub fn deinit(self: *Self) void {
            if (self.capacity > 0) {
                self.allocator.free(self.epoch_curr);
                self.allocator.free(self.epoch_next);
                self.allocator.free(self.dist_curr);
                self.allocator.free(self.dist_next);
                self.allocator.free(self.arc_cnt_curr);
                self.allocator.free(self.arc_cnt_next);
                self.allocator.free(self.prev_state_curr);
                self.allocator.free(self.prev_state_next);
                self.allocator.free(self.tie_idx_curr);
                self.allocator.free(self.tie_idx_next);
                self.allocator.free(self.node_curr);
                self.allocator.free(self.node_next);
                self.allocator.free(self.in_q_epoch);
                self.allocator.free(self.reach_epoch_a);
                self.allocator.free(self.reach_epoch_b);
            }
            self.curr_active.deinit(self.allocator);
            self.next_active.deinit(self.allocator);
            self.eps_queue.deinit(self.allocator);
            self.bf_next_queue.deinit(self.allocator);
            self.reach_curr.deinit(self.allocator);
            self.reach_next.deinit(self.allocator);
            self.back_nodes.deinit(self.allocator);
            self.rev_buf.deinit(self.allocator);
        }

        fn ensureCapacity(self: *Self, num_states: usize) !void {
            if (num_states <= self.capacity) return;

            const old_cap = self.capacity;
            const new_cap = num_states;

            const ec = try self.allocator.alloc(u32, new_cap);
            errdefer self.allocator.free(ec);
            const en = try self.allocator.alloc(u32, new_cap);
            errdefer self.allocator.free(en);
            const dc = try self.allocator.alloc(W, new_cap);
            errdefer self.allocator.free(dc);
            const dn = try self.allocator.alloc(W, new_cap);
            errdefer self.allocator.free(dn);
            const ac = try self.allocator.alloc(u32, new_cap);
            errdefer self.allocator.free(ac);
            const an = try self.allocator.alloc(u32, new_cap);
            errdefer self.allocator.free(an);
            const pc = try self.allocator.alloc(StateId, new_cap);
            errdefer self.allocator.free(pc);
            const pn = try self.allocator.alloc(StateId, new_cap);
            errdefer self.allocator.free(pn);
            const tc = try self.allocator.alloc(u32, new_cap);
            errdefer self.allocator.free(tc);
            const tn = try self.allocator.alloc(u32, new_cap);
            errdefer self.allocator.free(tn);
            const nc = try self.allocator.alloc(u32, new_cap);
            errdefer self.allocator.free(nc);
            const nn = try self.allocator.alloc(u32, new_cap);
            errdefer self.allocator.free(nn);
            const iq = try self.allocator.alloc(u32, new_cap);
            errdefer self.allocator.free(iq);
            const ra = try self.allocator.alloc(u32, new_cap);
            errdefer self.allocator.free(ra);
            const rb = try self.allocator.alloc(u32, new_cap);

            @memset(ec, 0);
            @memset(en, 0);
            @memset(iq, 0);
            @memset(ra, 0);
            @memset(rb, 0);

            if (old_cap > 0) {
                self.allocator.free(self.epoch_curr);
                self.allocator.free(self.epoch_next);
                self.allocator.free(self.dist_curr);
                self.allocator.free(self.dist_next);
                self.allocator.free(self.arc_cnt_curr);
                self.allocator.free(self.arc_cnt_next);
                self.allocator.free(self.prev_state_curr);
                self.allocator.free(self.prev_state_next);
                self.allocator.free(self.tie_idx_curr);
                self.allocator.free(self.tie_idx_next);
                self.allocator.free(self.node_curr);
                self.allocator.free(self.node_next);
                self.allocator.free(self.in_q_epoch);
                self.allocator.free(self.reach_epoch_a);
                self.allocator.free(self.reach_epoch_b);
            }

            self.epoch_curr = ec;
            self.epoch_next = en;
            self.dist_curr = dc;
            self.dist_next = dn;
            self.arc_cnt_curr = ac;
            self.arc_cnt_next = an;
            self.prev_state_curr = pc;
            self.prev_state_next = pn;
            self.tie_idx_curr = tc;
            self.tie_idx_next = tn;
            self.node_curr = nc;
            self.node_next = nn;
            self.in_q_epoch = iq;
            self.reach_epoch_a = ra;
            self.reach_epoch_b = rb;
            self.cur_epoch_curr = 0;
            self.cur_epoch_next = 0;
            self.cur_q_epoch = 0;
            self.cur_reach_epoch = 0;
            self.capacity = new_cap;
        }

        fn bumpEpoch(arr: []u32, cur: *u32) u32 {
            if (cur.* == std.math.maxInt(u32)) {
                @memset(arr, 0);
                cur.* = 1;
            } else {
                cur.* += 1;
            }
            return cur.*;
        }

        fn swapLayers(self: *Self) void {
            std.mem.swap([]u32, &self.epoch_curr, &self.epoch_next);
            std.mem.swap(u32, &self.cur_epoch_curr, &self.cur_epoch_next);
            std.mem.swap([]W, &self.dist_curr, &self.dist_next);
            std.mem.swap([]u32, &self.arc_cnt_curr, &self.arc_cnt_next);
            std.mem.swap([]StateId, &self.prev_state_curr, &self.prev_state_next);
            std.mem.swap([]u32, &self.tie_idx_curr, &self.tie_idx_next);
            std.mem.swap([]u32, &self.node_curr, &self.node_next);
            std.mem.swap(std.ArrayList(StateId), &self.curr_active, &self.next_active);
        }
    };
}

pub fn TransduceResult(comptime W: type) type {
    return struct {
        len: usize,
        weight: W,
    };
}

inline fn isBetterPath(
    comptime W: type,
    new_dist: W,
    new_arcs: u32,
    new_prev: StateId,
    new_tie: u32,
    old_dist: W,
    old_arcs: u32,
    old_prev: StateId,
    old_tie: u32,
) bool {
    const cmp = W.compare(new_dist, old_dist);
    if (cmp == .lt) return true;
    if (cmp == .gt) return false;
    if (new_arcs != old_arcs) return new_arcs < old_arcs;
    if (new_prev != old_prev) return new_prev < old_prev;
    return new_tie < old_tie;
}

/// Transduce a raw byte input through an immutable `Fst(W)` + `TransduceIndex(W)`
/// using Layered Viterbi DP with canonical tie-breaking:
///   (total_weight, original_arc_count, prev_state, arc_index).
///
/// On `error.BufferTooSmall`, writes exact required byte count to `out_required_len.*`
/// and leaves `out_buf` untouched.
pub fn transduceIntoBuffer(
    comptime W: type,
    fst: *const fst_mod.Fst(W),
    index: *const index_mod.TransduceIndex(W),
    input: []const u8,
    out_buf: []u8,
    out_required_len: *usize,
    scratch: *TransduceScratch(W),
) TransduceError!TransduceResult(W) {
    const n_states: usize = fst.numStates();
    const start_s = fst.start();
    if (n_states == 0 or start_s == no_state) return error.NoPath;

    try scratch.ensureCapacity(n_states);
    scratch.back_nodes.clearRetainingCapacity();
    scratch.rev_buf.clearRetainingCapacity();

    var e_curr = TransduceScratch(W).bumpEpoch(scratch.epoch_curr, &scratch.cur_epoch_curr);
    scratch.curr_active.clearRetainingCapacity();

    scratch.epoch_curr[start_s] = e_curr;
    scratch.dist_curr[start_s] = W.one;
    scratch.arc_cnt_curr[start_s] = 0;
    scratch.prev_state_curr[start_s] = no_state;
    scratch.tie_idx_curr[start_s] = 0;
    scratch.node_curr[start_s] = no_node;
    try scratch.curr_active.append(scratch.allocator, start_s);

    const check_neg_eps_cycles = index.eps_has_cycles and fst.hasNegativeWeights();
    const olabels = fst.olabels();
    const nextstates = fst.nextstates();
    const weights = fst.weights();

    for (0..input.len + 1) |pos| {
        const at_end = (pos == input.len);
        const cur_byte: u8 = if (!at_end) input[pos] else 0;

        // ── Layer epsilon closure ──
        scratch.eps_queue.clearRetainingCapacity();
        for (scratch.curr_active.items) |u| {
            if (index.epsJumps(u).len > 0) {
                try scratch.eps_queue.append(scratch.allocator, u);
            }
        }

        var round: usize = 0;
        while (scratch.eps_queue.items.len > 0) {
            const q_ep = TransduceScratch(W).bumpEpoch(scratch.in_q_epoch, &scratch.cur_q_epoch);
            scratch.bf_next_queue.clearRetainingCapacity();

            for (scratch.eps_queue.items) |u| {
                const u_dist = scratch.dist_curr[u];
                const u_arcs = scratch.arc_cnt_curr[u];
                const u_node = scratch.node_curr[u];

                for (index.epsJumps(u), 0..) |jump, j_idx| {
                    if (!at_end) {
                        if (!index.canReachByte(jump.dst_mask_id, cur_byte)) continue;
                    } else {
                        if (!jump.dst_can_final) continue;
                    }

                    const new_dist = try W.timesChecked(u_dist, jump.weight);
                    const new_arcs = u_arcs + jump.orig_arc_count;
                    const v = jump.dst;
                    const jump_global_idx: u32 = index.eps_jump_offsets[u] + @as(u32, @intCast(j_idx));

                    if (scratch.epoch_curr[v] != e_curr) {
                        const node_id: u32 = @intCast(scratch.back_nodes.items.len);
                        try scratch.back_nodes.append(scratch.allocator, .{
                            .prev = u_node,
                            .payload = jump_global_idx,
                            .is_eps = true,
                        });
                        scratch.epoch_curr[v] = e_curr;
                        scratch.dist_curr[v] = new_dist;
                        scratch.arc_cnt_curr[v] = new_arcs;
                        scratch.prev_state_curr[v] = u;
                        scratch.tie_idx_curr[v] = jump.orig_arc_idx;
                        scratch.node_curr[v] = node_id;
                        try scratch.curr_active.append(scratch.allocator, v);

                        if (index.epsJumps(v).len > 0 and scratch.in_q_epoch[v] != q_ep) {
                            scratch.in_q_epoch[v] = q_ep;
                            try scratch.bf_next_queue.append(scratch.allocator, v);
                        }
                    } else if (isBetterPath(
                        W,
                        new_dist,
                        new_arcs,
                        u,
                        jump.orig_arc_idx,
                        scratch.dist_curr[v],
                        scratch.arc_cnt_curr[v],
                        scratch.prev_state_curr[v],
                        scratch.tie_idx_curr[v],
                    )) {
                        const node_id: u32 = @intCast(scratch.back_nodes.items.len);
                        try scratch.back_nodes.append(scratch.allocator, .{
                            .prev = u_node,
                            .payload = jump_global_idx,
                            .is_eps = true,
                        });
                        scratch.dist_curr[v] = new_dist;
                        scratch.arc_cnt_curr[v] = new_arcs;
                        scratch.prev_state_curr[v] = u;
                        scratch.tie_idx_curr[v] = jump.orig_arc_idx;
                        scratch.node_curr[v] = node_id;

                        if (index.epsJumps(v).len > 0 and scratch.in_q_epoch[v] != q_ep) {
                            scratch.in_q_epoch[v] = q_ep;
                            try scratch.bf_next_queue.append(scratch.allocator, v);
                        }
                    }
                }
            }

            round += 1;
            if (check_neg_eps_cycles and scratch.bf_next_queue.items.len > 0 and round >= scratch.curr_active.items.len) {
                if (try canAcceptSuffix(W, fst, index, scratch, pos, input, scratch.bf_next_queue.items)) {
                    return error.Unbounded;
                }
                // Dead negative cycle cannot accept input[pos..]: abandon its further relaxation.
                break;
            }

            std.mem.swap(std.ArrayList(StateId), &scratch.eps_queue, &scratch.bf_next_queue);
        }

        if (at_end) break;

        // ── Advance pos -> pos + 1 by consuming input[pos] ──
        const e_next = TransduceScratch(W).bumpEpoch(scratch.epoch_next, &scratch.cur_epoch_next);
        scratch.next_active.clearRetainingCapacity();

        const next_at_end = (pos + 1 == input.len);
        const next_byte: u8 = if (!next_at_end) input[pos + 1] else 0;

        for (scratch.curr_active.items) |u| {
            const u_dist = scratch.dist_curr[u];
            const u_arcs = scratch.arc_cnt_curr[u];
            const u_node = scratch.node_curr[u];

            const range = index.arcRangeForByte(fst, u, cur_byte);
            for (range.start..range.end) |ai| {
                const w = W.init(weights[ai]).canonicalize();
                if (w.isZero()) continue;

                const v = nextstates[ai];
                if (!next_at_end) {
                    if (!index.canReachByte(index.state_mask_id[v], next_byte)) continue;
                } else {
                    if (!index.state_can_final[v]) continue;
                }

                const new_dist = try W.timesChecked(u_dist, w);
                const new_arcs = u_arcs + 1;
                const arc_idx: u32 = @intCast(ai);

                if (scratch.epoch_next[v] != e_next) {
                    const node_id: u32 = @intCast(scratch.back_nodes.items.len);
                    try scratch.back_nodes.append(scratch.allocator, .{
                        .prev = u_node,
                        .payload = arc_idx,
                        .is_eps = false,
                    });
                    scratch.epoch_next[v] = e_next;
                    scratch.dist_next[v] = new_dist;
                    scratch.arc_cnt_next[v] = new_arcs;
                    scratch.prev_state_next[v] = u;
                    scratch.tie_idx_next[v] = arc_idx;
                    scratch.node_next[v] = node_id;
                    try scratch.next_active.append(scratch.allocator, v);
                } else if (isBetterPath(
                    W,
                    new_dist,
                    new_arcs,
                    u,
                    arc_idx,
                    scratch.dist_next[v],
                    scratch.arc_cnt_next[v],
                    scratch.prev_state_next[v],
                    scratch.tie_idx_next[v],
                )) {
                    const node_id: u32 = @intCast(scratch.back_nodes.items.len);
                    try scratch.back_nodes.append(scratch.allocator, .{
                        .prev = u_node,
                        .payload = arc_idx,
                        .is_eps = false,
                    });
                    scratch.dist_next[v] = new_dist;
                    scratch.arc_cnt_next[v] = new_arcs;
                    scratch.prev_state_next[v] = u;
                    scratch.tie_idx_next[v] = arc_idx;
                    scratch.node_next[v] = node_id;
                }
            }
        }

        scratch.swapLayers();
        e_curr = scratch.cur_epoch_curr;
        if (scratch.curr_active.items.len == 0) return error.NoPath;
    }

    // ── Final state selection ──
    var best_state: StateId = no_state;
    var best_total = W.zero;
    var best_arcs: u32 = 0;

    for (scratch.curr_active.items) |u| {
        const fw = fst.finalWeight(u);
        if (fw.isZero()) continue;
        const total = try W.timesChecked(scratch.dist_curr[u], fw);
        const u_arcs = scratch.arc_cnt_curr[u];
        if (best_state == no_state) {
            best_state = u;
            best_total = total;
            best_arcs = u_arcs;
        } else {
            const cmp = W.compare(total, best_total);
            if (cmp == .lt or
                (cmp == .eq and (u_arcs < best_arcs or (u_arcs == best_arcs and u < best_state))))
            {
                best_state = u;
                best_total = total;
                best_arcs = u_arcs;
            }
        }
    }

    if (best_state == no_state) return error.NoPath;

    // ── Output reconstruction (backwards into rev_buf, validate before touching out_buf) ──
    var cur_node = scratch.node_curr[best_state];
    while (cur_node != no_node) {
        const bn = scratch.back_nodes.items[cur_node];
        if (bn.is_eps) {
            const jump = index.eps_jumps[bn.payload];
            if (jump.non_byte_olabel) return error.InvalidByteLabel;
            const s = index.str_pool[jump.str_off .. jump.str_off + jump.str_len];
            var k = s.len;
            while (k > 0) {
                k -= 1;
                try scratch.rev_buf.append(scratch.allocator, s[k]);
            }
        } else {
            const ol = olabels[bn.payload];
            if (ol != epsilon) {
                if (ol > 256) return error.InvalidByteLabel;
                try scratch.rev_buf.append(scratch.allocator, @intCast(ol - 1));
            }
        }
        cur_node = bn.prev;
    }

    const req_len = scratch.rev_buf.items.len;
    out_required_len.* = req_len;
    if (req_len > out_buf.len) return error.BufferTooSmall;

    for (0..req_len) |i| {
        out_buf[i] = scratch.rev_buf.items[req_len - 1 - i];
    }

    return .{
        .len = req_len,
        .weight = best_total,
    };
}

/// Allocates output using `allocator` (convenience wrapper for Zig callers).
pub fn transduceAlloc(
    comptime W: type,
    allocator: Allocator,
    fst: *const fst_mod.Fst(W),
    index: *const index_mod.TransduceIndex(W),
    input: []const u8,
    scratch: *TransduceScratch(W),
) TransduceError![]u8 {
    var stack_buf: [512]u8 = undefined;
    var req_len: usize = 0;
    const res = transduceIntoBuffer(W, fst, index, input, &stack_buf, &req_len, scratch) catch |err| switch (err) {
        error.BufferTooSmall => {
            const out = try allocator.alloc(u8, req_len);
            errdefer allocator.free(out);
            _ = try transduceIntoBuffer(W, fst, index, input, out, &req_len, scratch);
            return out;
        },
        else => return err,
    };
    return try allocator.dupe(u8, stack_buf[0..res.len]);
}

/// Verify whether any state in `seeds` can consume all remaining bytes `input[start_pos..]`
/// and reach a final state in `fst`.
fn canAcceptSuffix(
    comptime W: type,
    fst: *const fst_mod.Fst(W),
    index: *const index_mod.TransduceIndex(W),
    scratch: *TransduceScratch(W),
    start_pos: usize,
    input: []const u8,
    seeds: []const StateId,
) !bool {
    var ep = TransduceScratch(W).bumpEpoch(scratch.reach_epoch_a, &scratch.cur_reach_epoch);
    scratch.reach_curr.clearRetainingCapacity();
    for (seeds) |s| {
        if (scratch.reach_epoch_a[s] != ep) {
            scratch.reach_epoch_a[s] = ep;
            try scratch.reach_curr.append(scratch.allocator, s);
        }
    }

    const weights = fst.weights();
    const nextstates = fst.nextstates();

    for (start_pos..input.len + 1) |pos| {
        // Expand finite-weight epsilon reachability in this layer
        var qi: usize = 0;
        while (qi < scratch.reach_curr.items.len) : (qi += 1) {
            const u = scratch.reach_curr.items[qi];
            for (index.epsJumps(u)) |jump| {
                const v = jump.dst;
                if (scratch.reach_epoch_a[v] != ep) {
                    scratch.reach_epoch_a[v] = ep;
                    try scratch.reach_curr.append(scratch.allocator, v);
                }
            }
        }

        if (pos == input.len) {
            for (scratch.reach_curr.items) |u| {
                if (fst.isFinal(u)) return true;
            }
            return false;
        }

        const next_ep = TransduceScratch(W).bumpEpoch(scratch.reach_epoch_b, &scratch.cur_reach_epoch);
        scratch.reach_next.clearRetainingCapacity();
        for (scratch.reach_curr.items) |u| {
            const range = index.arcRangeForByte(fst, u, input[pos]);
            for (range.start..range.end) |ai| {
                if (W.init(weights[ai]).isZero()) continue;
                const v = nextstates[ai];
                if (scratch.reach_epoch_b[v] != next_ep) {
                    scratch.reach_epoch_b[v] = next_ep;
                    try scratch.reach_next.append(scratch.allocator, v);
                }
            }
        }
        std.mem.swap([]u32, &scratch.reach_epoch_a, &scratch.reach_epoch_b);
        std.mem.swap(std.ArrayList(StateId), &scratch.reach_curr, &scratch.reach_next);
        ep = next_ep;
        if (scratch.reach_curr.items.len == 0) return false;
    }
    return false;
}

// ── Tests & Exact Product-Graph Bellman-Ford Oracle ──

fn oracleTransduce(
    comptime W: type,
    allocator: Allocator,
    fst: *const fst_mod.Fst(W),
    input: []const u8,
) ![]u8 {
    if (fst.numStates() == 0 or fst.start() == no_state) return error.NoPath;
    const n_states: usize = fst.numStates();
    const layers = input.len + 1;
    const total_nodes = layers * n_states;

    const Edge = struct {
        from: usize,
        to: usize,
        weight: W,
        olabel: Label,
        arc_idx: u32,
    };

    var edges: std.ArrayList(Edge) = .empty;
    defer edges.deinit(allocator);

    const offs = fst.stateOffsets();
    const ils = fst.ilabels();
    const ols = fst.olabels();
    const nss = fst.nextstates();
    const ws = fst.weights();

    for (0..layers) |pos| {
        for (0..n_states) |s| {
            const u = pos * n_states + s;
            for (offs[s]..offs[s + 1]) |ai| {
                const aw = W.init(ws[ai]).canonicalize();
                if (aw.isZero()) continue;
                if (ils[ai] == epsilon) {
                    try edges.append(allocator, .{
                        .from = u,
                        .to = pos * n_states + nss[ai],
                        .weight = aw,
                        .olabel = ols[ai],
                        .arc_idx = @intCast(ai),
                    });
                } else if (pos < input.len and ils[ai] == @as(Label, input[pos]) + 1) {
                    try edges.append(allocator, .{
                        .from = u,
                        .to = (pos + 1) * n_states + nss[ai],
                        .weight = aw,
                        .olabel = ols[ai],
                        .arc_idx = @intCast(ai),
                    });
                }
            }
        }
    }

    const dist = try allocator.alloc(W, total_nodes);
    defer allocator.free(dist);
    for (dist) |*d| d.* = W.zero;

    const arc_cnt = try allocator.alloc(u32, total_nodes);
    defer allocator.free(arc_cnt);
    @memset(arc_cnt, 0);

    const Back = struct { prev: usize, prev_s: StateId, olabel: Label, arc_idx: u32 };
    const back = try allocator.alloc(?Back, total_nodes);
    defer allocator.free(back);
    @memset(back, null);

    const start_u = fst.start();
    dist[start_u] = W.one;

    // Bellman-Ford for total_nodes - 1 iterations
    for (0..total_nodes) |_| {
        var changed = false;
        for (edges.items) |e| {
            if (dist[e.from].isZero()) continue;
            const nd = try W.timesChecked(dist[e.from], e.weight);
            const na = arc_cnt[e.from] + 1;
            const from_s: StateId = @intCast(e.from % n_states);
            if (dist[e.to].isZero() or isBetterPath(
                W,
                nd,
                na,
                from_s,
                e.arc_idx,
                dist[e.to],
                arc_cnt[e.to],
                if (back[e.to]) |b| b.prev_s else no_state,
                if (back[e.to]) |b| b.arc_idx else 0,
            )) {
                dist[e.to] = nd;
                arc_cnt[e.to] = na;
                back[e.to] = .{ .prev = e.from, .prev_s = from_s, .olabel = e.olabel, .arc_idx = e.arc_idx };
                changed = true;
            }
        }
        if (!changed) break;
    }

    // Check negative cycles that can reach any final node in last layer
    const can_reach_final = try allocator.alloc(bool, total_nodes);
    defer allocator.free(can_reach_final);
    @memset(can_reach_final, false);
    for (0..n_states) |s| {
        if (fst.isFinal(@intCast(s))) {
            can_reach_final[input.len * n_states + s] = true;
        }
    }
    var propagate = true;
    while (propagate) {
        propagate = false;
        for (edges.items) |e| {
            if (can_reach_final[e.to] and !can_reach_final[e.from]) {
                can_reach_final[e.from] = true;
                propagate = true;
            }
        }
    }

    for (edges.items) |e| {
        if (dist[e.from].isZero()) continue;
        const nd = try W.timesChecked(dist[e.from], e.weight);
        if (W.compare(nd, dist[e.to]) == .lt and can_reach_final[e.to]) {
            return error.Unbounded;
        }
    }

    var best_u: ?usize = null;
    var best_w = W.zero;
    var best_a: u32 = 0;
    for (0..n_states) |s| {
        const u = input.len * n_states + s;
        if (dist[u].isZero()) continue;
        const fw = fst.finalWeight(@intCast(s));
        if (fw.isZero()) continue;
        const tot = try W.timesChecked(dist[u], fw);
        if (best_u == null or
            W.compare(tot, best_w) == .lt or
            (W.compare(tot, best_w) == .eq and (arc_cnt[u] < best_a or (arc_cnt[u] == best_a and s < (best_u.? % n_states)))))
        {
            best_u = u;
            best_w = tot;
            best_a = arc_cnt[u];
        }
    }

    const end_u = best_u orelse return error.NoPath;
    var rev: std.ArrayList(u8) = .empty;
    defer rev.deinit(allocator);
    var cur = end_u;
    while (back[cur]) |b| {
        if (b.olabel != epsilon) {
            if (b.olabel > 256) return error.InvalidByteLabel;
            try rev.append(allocator, @intCast(b.olabel - 1));
        }
        cur = b.prev;
    }

    const out = try allocator.alloc(u8, rev.items.len);
    for (0..rev.items.len) |i| {
        out[i] = rev.items[rev.items.len - 1 - i];
    }
    return out;
}

test "transduce: ja_itn_tagger zero-weight epsilon self-loop terminates" {
    const W = weight_mod.TropicalWeight;
    const A = arc_mod.Arc(W);
    const allocator = std.testing.allocator;

    // Mirrors ja_itn_tagger: start=1 (final) -> 0 (final), 0 -> 0 with weight 0.0 (eps:eps)
    var mfst = mutable_fst_mod.MutableFst(W).init(allocator);
    defer mfst.deinit();
    try mfst.addStates(3);
    mfst.setStart(1);
    mfst.setFinal(1, W.one);
    mfst.setFinal(0, W.one);
    try mfst.addArc(1, A.initEpsilon(W.one, 0));
    try mfst.addArc(0, A.initEpsilon(W.one, 0));
    try mfst.addArc(0, A.init('a' + 1, 'b' + 1, W.one, 2));
    mfst.setFinal(2, W.one);

    var frozen = try fst_mod.Fst(W).fromMutable(allocator, &mfst);
    defer frozen.deinit();
    var idx = try index_mod.TransduceIndex(W).build(allocator, &frozen);
    defer idx.deinit();
    var scratch = TransduceScratch(W).init(allocator);
    defer scratch.deinit();

    const out_empty = try transduceAlloc(W, allocator, &frozen, &idx, "", &scratch);
    defer allocator.free(out_empty);
    try std.testing.expectEqualStrings("", out_empty);

    const out_a = try transduceAlloc(W, allocator, &frozen, &idx, "a", &scratch);
    defer allocator.free(out_a);
    try std.testing.expectEqualStrings("b", out_a);
}

test "transduce: negative weights inside epsilon DAG and non-eps arcs" {
    const W = weight_mod.TropicalWeight;
    const A = arc_mod.Arc(W);
    const allocator = std.testing.allocator;

    // S=0 -> A=1 (1.0), S=0 -> B=2 (2.0), B=2 -> A=1 (-4.0, eps:'i'), A=1 -> F=3 (2.0, 'x'->'y'), S=0 -> G=4 (1.0, 'x'->'z')
    // True shortest path for "x": 0 -> 2 -> 1 -> 3 with weight 2 + (-4) + 2 = 0.0, output "iy"
    var mfst = mutable_fst_mod.MutableFst(W).init(allocator);
    defer mfst.deinit();
    try mfst.addStates(5);
    mfst.setStart(0);
    mfst.setFinal(3, W.one);
    mfst.setFinal(4, W.one);
    try mfst.addArc(0, A.init(epsilon, epsilon, W.init(1.0), 1));
    try mfst.addArc(0, A.init(epsilon, epsilon, W.init(2.0), 2));
    try mfst.addArc(2, A.init(epsilon, 'i' + 1, W.init(-4.0), 1));
    try mfst.addArc(1, A.init('x' + 1, 'y' + 1, W.init(2.0), 3));
    try mfst.addArc(0, A.init('x' + 1, 'z' + 1, W.init(1.0), 4));

    var frozen = try fst_mod.Fst(W).fromMutable(allocator, &mfst);
    defer frozen.deinit();
    var idx = try index_mod.TransduceIndex(W).build(allocator, &frozen);
    defer idx.deinit();
    var scratch = TransduceScratch(W).init(allocator);
    defer scratch.deinit();

    const out = try transduceAlloc(W, allocator, &frozen, &idx, "x", &scratch);
    defer allocator.free(out);
    try std.testing.expectEqualStrings("iy", out);

    const oracle_out = try oracleTransduce(W, allocator, &frozen, "x");
    defer allocator.free(oracle_out);
    try std.testing.expectEqualStrings(oracle_out, out);
}

test "transduce: dead vs live negative epsilon cycle" {
    const W = weight_mod.TropicalWeight;
    const A = arc_mod.Arc(W);
    const allocator = std.testing.allocator;

    // Input "ab":
    //   Branch 1: 0 --a:x--> 1 --b:y--> 2(final, weight 1.0)
    //   Branch 2: 0 --eps(-1)--> 3 --eps(-1)--> 3 (negative cycle!), 3 --a:z--> 4 --c:w--> 5(final)
    // For "ab": Branch 2 cannot accept "ab", so MUST return "xy" (NOT Unbounded!).
    // For "ac": Branch 2 accepts "ac", so MUST return error.Unbounded!
    var mfst = mutable_fst_mod.MutableFst(W).init(allocator);
    defer mfst.deinit();
    try mfst.addStates(6);
    mfst.setStart(0);
    mfst.setFinal(2, W.one);
    mfst.setFinal(5, W.one);
    try mfst.addArc(0, A.init('a' + 1, 'x' + 1, W.init(1.0), 1));
    try mfst.addArc(1, A.init('b' + 1, 'y' + 1, W.one, 2));
    try mfst.addArc(0, A.init(epsilon, epsilon, W.init(-1.0), 3));
    try mfst.addArc(3, A.init(epsilon, epsilon, W.init(-1.0), 3));
    try mfst.addArc(3, A.init('a' + 1, 'z' + 1, W.one, 4));
    try mfst.addArc(4, A.init('c' + 1, 'w' + 1, W.one, 5));

    var frozen = try fst_mod.Fst(W).fromMutable(allocator, &mfst);
    defer frozen.deinit();
    var idx = try index_mod.TransduceIndex(W).build(allocator, &frozen);
    defer idx.deinit();
    var scratch = TransduceScratch(W).init(allocator);
    defer scratch.deinit();

    const out_ab = try transduceAlloc(W, allocator, &frozen, &idx, "ab", &scratch);
    defer allocator.free(out_ab);
    try std.testing.expectEqualStrings("xy", out_ab);

    try std.testing.expectError(error.Unbounded, transduceAlloc(W, allocator, &frozen, &idx, "ac", &scratch));
}

test "transduce: f64 non-reassociation on contracted chain preserves winner" {
    const W = weight_mod.TropicalWeight;
    const A = arc_mod.Arc(W);
    const allocator = std.testing.allocator;

    const two_53: f64 = 9007199254740992.0; // 2^53
    // Path 1: prefix 0->1 (+2^53) -> 2 (-2^53, eps) -> 3 (0.5, eps) -> 4 ('a'->'x', 0.0, final)
    // Sequential f64: ((2^53 + -2^53) + 0.5) = 0.5
    // Wrongly pre-folded chain (-2^53 + 0.5 = -2^53) -> 2^53 + -2^53 = 0.0 (flips winner!)
    // Path 2: 0 -> 5 ('a'->'y', 0.25, final)
    var mfst = mutable_fst_mod.MutableFst(W).init(allocator);
    defer mfst.deinit();
    try mfst.addStates(6);
    mfst.setStart(0);
    mfst.setFinal(4, W.one);
    mfst.setFinal(5, W.one);
    try mfst.addArc(0, A.init(epsilon, epsilon, W.init(two_53), 1));
    try mfst.addArc(1, A.init(epsilon, epsilon, W.init(-two_53), 2));
    try mfst.addArc(2, A.init(epsilon, epsilon, W.init(0.5), 3));
    try mfst.addArc(3, A.init('a' + 1, 'x' + 1, W.one, 4));
    try mfst.addArc(0, A.init('a' + 1, 'y' + 1, W.init(0.25), 5));

    var frozen = try fst_mod.Fst(W).fromMutable(allocator, &mfst);
    defer frozen.deinit();
    var idx = try index_mod.TransduceIndex(W).build(allocator, &frozen);
    defer idx.deinit();
    var scratch = TransduceScratch(W).init(allocator);
    defer scratch.deinit();

    const out = try transduceAlloc(W, allocator, &frozen, &idx, "a", &scratch);
    defer allocator.free(out);
    try std.testing.expectEqualStrings("y", out);
}

test "transduce: LUT vs binary vs linear equal-weight tie-breaking & buffer too small" {
    const W = weight_mod.TropicalWeight;
    const A = arc_mod.Arc(W);
    const allocator = std.testing.allocator;

    // Build a hub state with >24 arcs so LUT activates, plus competing equal-weight arcs
    var mfst = mutable_fst_mod.MutableFst(W).init(allocator);
    defer mfst.deinit();
    try mfst.addStates(3);
    mfst.setStart(0);
    mfst.setFinal(1, W.one);
    mfst.setFinal(2, W.one);
    for ('a'..'z' + 1) |c| {
        try mfst.addArc(0, A.init(@intCast(c + 1), @intCast(c + 1), W.one, 1));
    }
    // Competing equal-weight arcs on 'a' going to same or different destinations
    try mfst.addArc(0, A.init('a' + 1, 'x' + 1, W.one, 2));
    try mfst.addArc(0, A.init('a' + 1, 'y' + 1, W.one, 2));

    var frozen = try fst_mod.Fst(W).fromMutable(allocator, &mfst);
    defer frozen.deinit();
    var idx = try index_mod.TransduceIndex(W).build(allocator, &frozen);
    defer idx.deinit();
    try std.testing.expect(idx.state_lut_idx[0] != index_mod.no_lut);

    var scratch = TransduceScratch(W).init(allocator);
    defer scratch.deinit();

    const out = try transduceAlloc(W, allocator, &frozen, &idx, "a", &scratch);
    defer allocator.free(out);
    const oracle_out = try oracleTransduce(W, allocator, &frozen, "a");
    defer allocator.free(oracle_out);
    try std.testing.expectEqualStrings(oracle_out, out);

    // Verify BufferTooSmall leaves buffer untouched and reports exact required length
    var small_buf = [_]u8{ 0xAA, 0xBB };
    var req_len: usize = 0;
    try std.testing.expectError(
        error.BufferTooSmall,
        transduceIntoBuffer(W, &frozen, &idx, "a", small_buf[0..0], &req_len, &scratch),
    );
    try std.testing.expectEqual(@as(usize, 1), req_len);
    try std.testing.expectEqual(@as(u8, 0xAA), small_buf[0]);
}

test "transduce: random differential fuzz vs exact Bellman-Ford product oracle" {
    const W = weight_mod.TropicalWeight;
    const A = arc_mod.Arc(W);
    const allocator = std.testing.allocator;

    var rng = std.Random.DefaultPrng.init(0xC0FFEE_2026);
    const random = rng.random();

    for (0..80) |_| {
        const n_states: u32 = random.intRangeAtMost(u32, 1, 10);
        const n_arcs: u32 = random.intRangeAtMost(u32, 0, 28);
        var mfst = mutable_fst_mod.MutableFst(W).init(allocator);
        defer mfst.deinit();
        try mfst.addStates(n_states);
        mfst.setStart(random.intRangeLessThan(u32, 0, n_states));

        for (0..n_states) |s| {
            if (random.boolean()) {
                const fw_raw: f64 = @as(f64, @floatFromInt(random.intRangeAtMost(i32, -3, 5)));
                mfst.setFinal(@intCast(s), W.init(fw_raw));
            }
        }
        const alpha = [_]u8{ 'a', 'b', 'c' };
        for (0..n_arcs) |_| {
            const src = random.intRangeLessThan(u32, 0, n_states);
            const dst = random.intRangeLessThan(u32, 0, n_states);
            const is_eps = random.intRangeLessThan(u8, 0, 4) == 0;
            const il: Label = if (is_eps) epsilon else @as(Label, alpha[random.intRangeLessThan(usize, 0, alpha.len)]) + 1;
            const ol: Label = if (random.intRangeLessThan(u8, 0, 4) == 0) epsilon else @as(Label, alpha[random.intRangeLessThan(usize, 0, alpha.len)]) + 1;
            const w_val: f64 = @as(f64, @floatFromInt(random.intRangeAtMost(i32, -2, 5)));
            try mfst.addArc(src, A.init(il, ol, W.init(w_val), dst));
        }

        var frozen = try fst_mod.Fst(W).fromMutable(allocator, &mfst);
        defer frozen.deinit();
        var idx = try index_mod.TransduceIndex(W).build(allocator, &frozen);
        defer idx.deinit();
        var scratch = TransduceScratch(W).init(allocator);
        defer scratch.deinit();

        const inputs = [_][]const u8{ "", "a", "ab", "ba", "abc", "aaa" };
        for (inputs) |inp| {
            const oracle_res = oracleTransduce(W, allocator, &frozen, inp);
            const fast_res = transduceAlloc(W, allocator, &frozen, &idx, inp, &scratch);

            if (oracle_res) |o_str| {
                defer allocator.free(o_str);
                const f_str = try fast_res;
                defer allocator.free(f_str);
                try std.testing.expectEqualStrings(o_str, f_str);
            } else |o_err| {
                try std.testing.expectError(o_err, fast_res);
            }
        }
    }
}
