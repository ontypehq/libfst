const std = @import("std");
const arc_mod = @import("arc.zig");
const fst_mod = @import("fst.zig");
const weight_mod = @import("weight.zig");

const Label = arc_mod.Label;
const StateId = arc_mod.StateId;
const epsilon = arc_mod.epsilon;
const no_state = arc_mod.no_state;
const Allocator = std.mem.Allocator;

pub const no_lut: u32 = std.math.maxInt(u32);

pub const LutEntry = extern struct {
    rel_start: u16,
    count: u16,
};

/// Derived runtime index for ultra-fast string transduction over an immutable `Fst(W)`.
/// Built once on load/freeze; read-only and thread-safe for concurrent transduction.
pub fn TransduceIndex(comptime W: type) type {
    return struct {
        eps_jump_offsets: []u32,
        eps_jumps: []EpsJump,
        str_pool: []u8,
        unique_masks: [][4]u64,
        state_mask_id: []u32,
        state_can_final: []bool,
        state_lut_idx: []u32,
        lut_pool: [][256]LutEntry,
        eps_has_cycles: bool,
        allocator: Allocator,

        const Self = @This();

        pub const EpsJump = struct {
            dst: StateId,
            weight: W,
            str_off: u32,
            str_len: u32,
            orig_arc_count: u32,
            orig_arc_idx: u32,
            dst_mask_id: u32,
            dst_can_final: bool,
            non_byte_olabel: bool,
            raw_olabel: Label,
        };

        pub fn build(allocator: Allocator, fst: *const fst_mod.Fst(W)) !Self {
            const n_states: usize = fst.numStates();
            if (n_states == 0) {
                const offs = try allocator.alloc(u32, 1);
                offs[0] = 0;
                return .{
                    .eps_jump_offsets = offs,
                    .eps_jumps = &.{},
                    .str_pool = &.{},
                    .unique_masks = &.{},
                    .state_mask_id = &.{},
                    .state_can_final = &.{},
                    .state_lut_idx = &.{},
                    .lut_pool = &.{},
                    .eps_has_cycles = false,
                    .allocator = allocator,
                };
            }

            var arena_state = std.heap.ArenaAllocator.init(allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();

            const offs = fst.stateOffsets();
            const ils = fst.ilabels();
            const ols = fst.olabels();
            const nss = fst.nextstates();
            const ws = fst.weights();

            // Phase 1: Iterative Tarjan SCC on finite-weight input-epsilon subgraph.
            const scc = try computeEpsSccs(arena, n_states, offs, ils, nss, ws);

            // Phase 2: Degree-1 pure-epsilon chain contraction.
            const has_incoming_non_eps = try arena.alloc(bool, n_states);
            @memset(has_incoming_non_eps, false);
            for (0..fst.totalArcs()) |ai| {
                if (ils[ai] != epsilon and !W.init(ws[ai]).isZero()) {
                    has_incoming_non_eps[nss[ai]] = true;
                }
            }

            const start_s = fst.start();
            const contractible = try arena.alloc(bool, n_states);
            for (0..n_states) |i| {
                const s: StateId = @intCast(i);
                const s_off = offs[i];
                const e_off = offs[i + 1];
                contractible[i] = (s != start_s) and
                    !fst.isFinal(s) and
                    !has_incoming_non_eps[i] and
                    !scc.in_eps_cycle[i] and
                    (e_off - s_off == 1) and
                    (ils[s_off] == epsilon) and
                    (W.init(ws[s_off]).canonicalize().value == 0.0) and
                    (ols[s_off] <= 256);
            }

            const eps_jump_offsets = try allocator.alloc(u32, n_states + 1);
            errdefer allocator.free(eps_jump_offsets);

            var jumps_list: std.ArrayList(EpsJump) = .empty;
            defer jumps_list.deinit(allocator);

            var str_pool_list: std.ArrayList(u8) = .empty;
            defer str_pool_list.deinit(allocator);

            for (0..n_states) |i| {
                eps_jump_offsets[i] = @intCast(jumps_list.items.len);
                if (contractible[i]) continue;

                const s_off = offs[i];
                const e_off = offs[i + 1];
                var ai: usize = s_off;
                while (ai < e_off and ils[ai] == epsilon) : (ai += 1) {
                    const first_w = W.init(ws[ai]).canonicalize();
                    if (first_w.isZero()) continue;

                    const sum_w = first_w;
                    var orig_arc_count: u32 = 1;

                    const first_ol = ols[ai];
                    var non_byte_olabel = false;
                    var raw_olabel: Label = 0;
                    const str_off: u32 = @intCast(str_pool_list.items.len);

                    if (first_ol != epsilon) {
                        if (first_ol > 256) {
                            non_byte_olabel = true;
                            raw_olabel = first_ol;
                        } else {
                            try str_pool_list.append(allocator, @intCast(first_ol - 1));
                        }
                    }

                    var cur: StateId = nss[ai];
                    if (!non_byte_olabel) {
                        while (contractible[cur]) {
                            const cai = offs[cur];
                            if (ols[cai] != epsilon) {
                                if (str_pool_list.items.len >= std.math.maxInt(u32)) return error.OutOfMemory;
                                try str_pool_list.append(allocator, @intCast(ols[cai] - 1));
                            }
                            orig_arc_count += 1;
                            cur = nss[cai];
                        }
                    }

                    const str_len: u32 = @intCast(str_pool_list.items.len - str_off);
                    try jumps_list.append(allocator, .{
                        .dst = cur,
                        .weight = sum_w,
                        .str_off = str_off,
                        .str_len = str_len,
                        .orig_arc_count = orig_arc_count,
                        .orig_arc_idx = @intCast(ai),
                        .dst_mask_id = 0,
                        .dst_can_final = false,
                        .non_byte_olabel = non_byte_olabel,
                        .raw_olabel = raw_olabel,
                    });
                }
            }
            eps_jump_offsets[n_states] = @intCast(jumps_list.items.len);

            // Phase 3: SCC-safe 256-bit lookahead masks & finality reachability.
            const masks = try arena.alloc([4]u64, n_states);
            const state_can_final = try allocator.alloc(bool, n_states);
            errdefer allocator.free(state_can_final);

            for (0..n_states) |i| {
                const s: StateId = @intCast(i);
                var m: [4]u64 = .{ 0, 0, 0, 0 };
                for (offs[i]..offs[i + 1]) |ai| {
                    if (W.init(ws[ai]).isZero()) continue;
                    const il = ils[ai];
                    if (il == epsilon) continue;
                    if (il <= 256) {
                        const bit: u8 = @intCast(il - 1);
                        m[bit >> 6] |= @as(u64, 1) << @intCast(bit & 63);
                    } else {
                        // Outside byte+1 range: allow all bytes so we never over-prune.
                        m = .{ ~@as(u64, 0), ~@as(u64, 0), ~@as(u64, 0), ~@as(u64, 0) };
                        break;
                    }
                }
                masks[i] = m;
                state_can_final[i] = fst.isFinal(s);
            }

            // Tarjan emits SCCs in reverse topological order: propagate masks backward along eps edges.
            for (0..scc.num_sccs) |scc_idx| {
                const scc_start = scc.scc_offsets[scc_idx];
                const scc_end = scc.scc_offsets[scc_idx + 1];
                const members = scc.scc_members[scc_start..scc_end];

                var combined_mask: [4]u64 = .{ 0, 0, 0, 0 };
                var combined_final = false;

                for (members) |u| {
                    for (0..4) |k| combined_mask[k] |= masks[u][k];
                    combined_final = combined_final or state_can_final[u];

                    var ai: usize = offs[u];
                    const end_all = offs[@as(usize, u) + 1];
                    while (ai < end_all and ils[ai] == epsilon) : (ai += 1) {
                        if (W.init(ws[ai]).isZero()) continue;
                        const v = nss[ai];
                        for (0..4) |k| combined_mask[k] |= masks[v][k];
                        combined_final = combined_final or state_can_final[v];
                    }
                }

                for (members) |u| {
                    masks[u] = combined_mask;
                    state_can_final[u] = combined_final;
                }
            }

            var mask_map: std.AutoHashMapUnmanaged([4]u64, u32) = .empty;
            defer mask_map.deinit(arena);
            var unique_masks_list: std.ArrayList([4]u64) = .empty;
            defer unique_masks_list.deinit(allocator);

            const state_mask_id = try allocator.alloc(u32, n_states);
            errdefer allocator.free(state_mask_id);

            for (0..n_states) |i| {
                const gop = try mask_map.getOrPut(arena, masks[i]);
                if (!gop.found_existing) {
                    const id: u32 = @intCast(unique_masks_list.items.len);
                    try unique_masks_list.append(allocator, masks[i]);
                    gop.value_ptr.* = id;
                }
                state_mask_id[i] = gop.value_ptr.*;
            }

            // Stamp jump destination masks onto EpsJumps for cache-local checking.
            for (jumps_list.items) |*j| {
                j.dst_mask_id = state_mask_id[j.dst];
                j.dst_can_final = state_can_final[j.dst];
            }

            // Phase 4: Direct 256-entry LUT for high-degree byte-alphabet hub states.
            const state_lut_idx = try allocator.alloc(u32, n_states);
            errdefer allocator.free(state_lut_idx);
            var lut_list: std.ArrayList([256]LutEntry) = .empty;
            defer lut_list.deinit(allocator);

            for (0..n_states) |i| {
                const s_off = offs[i];
                const e_off = offs[i + 1];
                const deg = e_off - s_off;
                if (deg > 24 and deg <= 65535 and allIlabelsAreByteRange(ils[s_off..e_off])) {
                    const idx: u32 = @intCast(lut_list.items.len);
                    var table: [256]LutEntry = @splat(.{ .rel_start = 0, .count = 0 });
                    var rel: usize = 0;
                    const state_ils = ils[s_off..e_off];
                    while (rel < state_ils.len and state_ils[rel] == epsilon) : (rel += 1) {}
                    while (rel < state_ils.len) {
                        const il = state_ils[rel];
                        const start_rel = rel;
                        rel += 1;
                        while (rel < state_ils.len and state_ils[rel] == il) : (rel += 1) {}
                        table[@intCast(il - 1)] = .{
                            .rel_start = @intCast(start_rel),
                            .count = @intCast(rel - start_rel),
                        };
                    }
                    try lut_list.append(allocator, table);
                    state_lut_idx[i] = idx;
                } else {
                    state_lut_idx[i] = no_lut;
                }
            }

            const eps_jumps = try jumps_list.toOwnedSlice(allocator);
            errdefer allocator.free(eps_jumps);
            const str_pool = try str_pool_list.toOwnedSlice(allocator);
            errdefer allocator.free(str_pool);
            const unique_masks = try unique_masks_list.toOwnedSlice(allocator);
            errdefer allocator.free(unique_masks);
            const lut_pool = try lut_list.toOwnedSlice(allocator);

            return .{
                .eps_jump_offsets = eps_jump_offsets,
                .eps_jumps = eps_jumps,
                .str_pool = str_pool,
                .unique_masks = unique_masks,
                .state_mask_id = state_mask_id,
                .state_can_final = state_can_final,
                .state_lut_idx = state_lut_idx,
                .lut_pool = lut_pool,
                .eps_has_cycles = scc.eps_has_cycles,
                .allocator = allocator,
            };
        }

        pub fn deinit(self: *Self) void {
            self.allocator.free(self.eps_jump_offsets);
            self.allocator.free(self.eps_jumps);
            self.allocator.free(self.str_pool);
            self.allocator.free(self.unique_masks);
            self.allocator.free(self.state_mask_id);
            self.allocator.free(self.state_can_final);
            self.allocator.free(self.state_lut_idx);
            self.allocator.free(self.lut_pool);
        }

        pub inline fn epsJumps(self: *const Self, s: StateId) []const EpsJump {
            return self.eps_jumps[self.eps_jump_offsets[s]..self.eps_jump_offsets[@as(usize, s) + 1]];
        }

        pub inline fn canReachByte(self: *const Self, mask_id: u32, byte: u8) bool {
            const word: usize = byte >> 6;
            const bit: u6 = @intCast(byte & 63);
            return (self.unique_masks[mask_id][word] & (@as(u64, 1) << bit)) != 0;
        }

        pub inline fn arcRangeForByte(
            self: *const Self,
            fst: *const fst_mod.Fst(W),
            s: StateId,
            byte: u8,
        ) fst_mod.ArcRange {
            const lut_idx = self.state_lut_idx[s];
            if (lut_idx != no_lut) {
                const entry = self.lut_pool[lut_idx][byte];
                const base = fst.stateOffsets()[s];
                return .{
                    .start = base + entry.rel_start,
                    .end = base + entry.rel_start + entry.count,
                };
            }
            return fst.arcRangeByIlabel(s, @as(Label, byte) + 1);
        }

        fn allIlabelsAreByteRange(state_ils: []const u32) bool {
            if (state_ils.len == 0) return true;
            return state_ils[state_ils.len - 1] <= 256;
        }

        const SccResult = struct {
            scc_offsets: []u32,
            scc_members: []u32,
            in_eps_cycle: []bool,
            num_sccs: usize,
            eps_has_cycles: bool,
        };

        fn computeEpsSccs(
            arena: Allocator,
            n_states: usize,
            offs: []const u32,
            ils: []const u32,
            nss: []const u32,
            ws: []const f64,
        ) !SccResult {
            const unvisited: u32 = std.math.maxInt(u32);
            const indices = try arena.alloc(u32, n_states);
            @memset(indices, unvisited);
            const lowlink = try arena.alloc(u32, n_states);
            const on_stack = try arena.alloc(bool, n_states);
            @memset(on_stack, false);
            const in_eps_cycle = try arena.alloc(bool, n_states);
            @memset(in_eps_cycle, false);
            const self_loop = try arena.alloc(bool, n_states);
            @memset(self_loop, false);

            var tarjan_stack: std.ArrayList(u32) = .empty;
            var scc_members_list: std.ArrayList(u32) = .empty;
            var scc_offsets_list: std.ArrayList(u32) = .empty;
            try scc_offsets_list.append(arena, 0);

            const Frame = struct {
                u: u32,
                ai: u32,
                end: u32,
                child: ?u32,
            };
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
                    .ai = offs[root],
                    .end = offs[root + 1],
                    .child = null,
                });

                while (dfs_stack.items.len > 0) {
                    const top = &dfs_stack.items[dfs_stack.items.len - 1];
                    if (top.child) |v| {
                        lowlink[top.u] = @min(lowlink[top.u], lowlink[v]);
                        top.child = null;
                    }

                    if (top.ai < top.end and ils[top.ai] == epsilon) {
                        const ai = top.ai;
                        top.ai += 1;
                        if (W.init(ws[ai]).isZero()) continue;
                        const v = nss[ai];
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
                                .ai = offs[v],
                                .end = offs[@as(usize, v) + 1],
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
                            if (scc_len > 1) {
                                eps_has_cycles = true;
                                for (scc_members_list.items[scc_start..]) |m| {
                                    in_eps_cycle[m] = true;
                                }
                            } else {
                                const m = scc_members_list.items[scc_start];
                                if (self_loop[m]) {
                                    eps_has_cycles = true;
                                    in_eps_cycle[m] = true;
                                }
                            }
                            try scc_offsets_list.append(arena, @intCast(scc_members_list.items.len));
                        }
                    }
                }
            }

            const num_sccs = scc_offsets_list.items.len - 1;
            return .{
                .scc_offsets = try scc_offsets_list.toOwnedSlice(arena),
                .scc_members = try scc_members_list.toOwnedSlice(arena),
                .in_eps_cycle = in_eps_cycle,
                .num_sccs = num_sccs,
                .eps_has_cycles = eps_has_cycles,
            };
        }
    };
}
