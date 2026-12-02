const std = @import("std");
const arc_mod = @import("../arc.zig");
const mutable_fst_mod = @import("../mutable-fst.zig");

const Label = arc_mod.Label;
const StateId = arc_mod.StateId;
const no_state = arc_mod.no_state;
const Allocator = std.mem.Allocator;

/// Minimize a deterministic FST in-place using O(V + E log V) Hopcroft partition refinement.
/// Preserves weighted structural equivalence: two states merge iff they have identical
/// canonical final weights and identical transitions (ilabel, olabel, canonical_weight) to
/// equivalent target states.
pub fn minimize(comptime W: type, allocator: Allocator, fst: *mutable_fst_mod.MutableFst(W)) !void {
    const num = fst.numStates();
    if (num <= 1) return;

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    fst.sortAllArcs();

    const TransKey = struct {
        ilabel: Label,
        olabel: Label,
        weight_bits: u64,
    };

    var trans_map: std.AutoHashMapUnmanaged(TransKey, u32) = .empty;
    var next_trans_key: u32 = 0;

    // Count reverse edges & build initial signatures (final_weight_bits + sorted arc trans_key_ids).
    const rev_counts = try arena.alloc(u32, num);
    @memset(rev_counts, 0);

    var state_cls = try arena.alloc(u32, num);
    var sig_map: std.StringHashMapUnmanaged(u32) = .empty;
    var sig_buf: std.ArrayList(u8) = .empty;
    var num_classes: u32 = 0;

    // Temporary flat buffer of arc key_ids parallel to states' arcs so we only hash TransKey once.
    const state_key_offsets = try arena.alloc(u32, num + 1);
    var arc_keys_list: std.ArrayList(u32) = .empty;

    for (0..num) |i| {
        const s: StateId = @intCast(i);
        state_key_offsets[i] = @intCast(arc_keys_list.items.len);

        sig_buf.clearRetainingCapacity();
        const fw = fst.finalWeight(s).canonicalize();
        const fw_bits: u64 = if (fw.isZero()) 0x7ff0_0000_0000_0000 else @bitCast(fw.value);
        try sig_buf.appendSlice(arena, std.mem.asBytes(&fw_bits));

        for (fst.arcs(s)) |a| {
            const w_canon = a.weight.canonicalize();
            const w_bits: u64 = if (w_canon.isZero()) 0x7ff0_0000_0000_0000 else @bitCast(w_canon.value);
            const gop = try trans_map.getOrPut(arena, .{
                .ilabel = a.ilabel,
                .olabel = a.olabel,
                .weight_bits = w_bits,
            });
            if (!gop.found_existing) {
                gop.value_ptr.* = next_trans_key;
                next_trans_key += 1;
            }
            const kid = gop.value_ptr.*;
            try arc_keys_list.append(arena, kid);
            try sig_buf.appendSlice(arena, std.mem.asBytes(&kid));

            if (a.nextstate < num) {
                rev_counts[a.nextstate] += 1;
            }
        }

        if (sig_map.get(sig_buf.items)) |existing| {
            state_cls[i] = existing;
        } else {
            const key_copy = try arena.dupe(u8, sig_buf.items);
            try sig_map.put(arena, key_copy, num_classes);
            state_cls[i] = num_classes;
            num_classes += 1;
        }
    }
    state_key_offsets[num] = @intCast(arc_keys_list.items.len);

    if (num_classes == num) return; // Already minimal after signature split.

    // Build sparse CSR reverse transitions grouped by nextstate.
    const rev_offsets = try arena.alloc(u32, num + 1);
    rev_offsets[0] = 0;
    for (0..num) |i| rev_offsets[i + 1] = rev_offsets[i] + rev_counts[i];
    const total_rev = rev_offsets[num];

    const RevEdge = struct { src: StateId, key_id: u32 };
    const rev_edges = try arena.alloc(RevEdge, total_rev);
    const rev_write = try arena.alloc(u32, num);
    @memcpy(rev_write, rev_offsets[0..num]);

    for (0..num) |i| {
        const s: StateId = @intCast(i);
        const ks = arc_keys_list.items[state_key_offsets[i]..state_key_offsets[i + 1]];
        for (fst.arcs(s), ks) |a, kid| {
            if (a.nextstate < num) {
                const pos = rev_write[a.nextstate];
                rev_edges[pos] = .{ .src = s, .key_id = kid };
                rev_write[a.nextstate] = pos + 1;
            }
        }
    }

    // Build array-based partition supporting O(1) element swaps & O(min_half) splitting.
    const cls_start = try arena.alloc(u32, num);
    const cls_end = try arena.alloc(u32, num);
    const cls_counts = try arena.alloc(u32, num);
    @memset(cls_counts[0..num_classes], 0);
    for (state_cls) |c| cls_counts[c] += 1;

    var cur_off: u32 = 0;
    for (0..num_classes) |c| {
        cls_start[c] = cur_off;
        cur_off += cls_counts[c];
        cls_end[c] = cur_off;
    }

    const elems = try arena.alloc(StateId, num);
    const loc = try arena.alloc(u32, num);
    const cls_write = try arena.alloc(u32, num_classes);
    @memcpy(cls_write, cls_start[0..num_classes]);
    for (0..num) |i| {
        const s: StateId = @intCast(i);
        const c = state_cls[i];
        const pos = cls_write[c];
        elems[pos] = s;
        loc[s] = pos;
        cls_write[c] = pos + 1;
    }

    const in_worklist = try arena.alloc(bool, num);
    @memset(in_worklist, false);
    var worklist: std.ArrayList(u32) = .empty;
    for (0..num_classes) |c| {
        try worklist.append(arena, @intCast(c));
        in_worklist[c] = true;
    }

    const Hit = struct {
        key_id: u32,
        src: StateId,

        fn lessThan(_: void, a: @This(), b: @This()) bool {
            if (a.key_id != b.key_id) return a.key_id < b.key_id;
            return a.src < b.src;
        }
    };
    const TouchedItem = struct { cls: u32, cnt: u32 };

    var splitter_buf: std.ArrayList(StateId) = .empty;
    var hits_buf: std.ArrayList(Hit) = .empty;
    var touched_cls_list: std.ArrayList(u32) = .empty;
    const split_cursor = try arena.alloc(u32, num);
    const cls_touched_mark = try arena.alloc(u32, num);
    @memset(cls_touched_mark, 0);
    var mark_epoch: u32 = 0;

    // Multiplicity tracking only needed on rare non-deterministic multi-arcs with identical TransKey.
    const MultiHit = struct { cls: u32, src: StateId, mult: u32 };
    var multi_hits: std.ArrayList(MultiHit) = .empty;
    var sub_split_list: std.ArrayList(TouchedItem) = .empty;
    _ = &sub_split_list;

    while (worklist.items.len > 0) {
        const splitter = worklist.pop().?;
        in_worklist[splitter] = false;

        splitter_buf.clearRetainingCapacity();
        try splitter_buf.appendSlice(arena, elems[cls_start[splitter]..cls_end[splitter]]);

        hits_buf.clearRetainingCapacity();
        for (splitter_buf.items) |v| {
            for (rev_edges[rev_offsets[v]..rev_offsets[v + 1]]) |re| {
                try hits_buf.append(arena, .{ .key_id = re.key_id, .src = re.src });
            }
        }
        if (hits_buf.items.len == 0) continue;

        std.mem.sort(Hit, hits_buf.items, {}, Hit.lessThan);

        var hi: usize = 0;
        while (hi < hits_buf.items.len) {
            const key_id = hits_buf.items[hi].key_id;
            mark_epoch += 1;
            if (mark_epoch == 0) {
                @memset(cls_touched_mark, 0);
                mark_epoch = 1;
            }
            touched_cls_list.clearRetainingCapacity();
            multi_hits.clearRetainingCapacity();
            var has_multiplicity = false;

            while (hi < hits_buf.items.len and hits_buf.items[hi].key_id == key_id) {
                const src = hits_buf.items[hi].src;
                var mult: u32 = 1;
                hi += 1;
                while (hi < hits_buf.items.len and hits_buf.items[hi].key_id == key_id and hits_buf.items[hi].src == src) {
                    mult += 1;
                    hi += 1;
                }
                if (mult > 1) has_multiplicity = true;

                const b_cls = state_cls[src];
                if (cls_end[b_cls] - cls_start[b_cls] <= 1) continue;

                if (cls_touched_mark[b_cls] != mark_epoch) {
                    cls_touched_mark[b_cls] = mark_epoch;
                    split_cursor[b_cls] = cls_start[b_cls];
                    try touched_cls_list.append(arena, b_cls);
                }

                // Swap `src` into hit prefix [cls_start[b_cls] .. split_cursor[b_cls])
                const cur_pos = loc[src];
                const swap_pos = split_cursor[b_cls];
                if (cur_pos != swap_pos) {
                    const other = elems[swap_pos];
                    elems[cur_pos] = other;
                    elems[swap_pos] = src;
                    loc[other] = cur_pos;
                    loc[src] = swap_pos;
                }
                split_cursor[b_cls] = swap_pos + 1;

                if (has_multiplicity or mult > 1) {
                    try multi_hits.append(arena, .{ .cls = b_cls, .src = src, .mult = mult });
                }
            }

            if (!has_multiplicity) {
                for (touched_cls_list.items) |b_cls| {
                    const start_b = cls_start[b_cls];
                    const mid_b = split_cursor[b_cls];
                    const end_b = cls_end[b_cls];
                    const s1 = mid_b - start_b;
                    const s2 = end_b - mid_b;
                    if (s1 == 0 or s2 == 0) continue;

                    const b_new = num_classes;
                    num_classes += 1;

                    if (s1 <= s2) {
                        cls_start[b_new] = start_b;
                        cls_end[b_new] = mid_b;
                        cls_start[b_cls] = mid_b;
                        for (elems[start_b..mid_b]) |m| state_cls[m] = b_new;
                    } else {
                        cls_start[b_new] = mid_b;
                        cls_end[b_new] = end_b;
                        cls_end[b_cls] = mid_b;
                        for (elems[mid_b..end_b]) |m| state_cls[m] = b_new;
                    }

                    // b_new is always <= b_cls in size: covers both (in_worklist[b_cls]) and (!in_worklist[b_cls]).
                    try worklist.append(arena, b_new);
                    in_worklist[b_new] = true;
                }
            } else {
                // Rare non-deterministic identical parallel arcs: split by multiplicity too.
                // First split hits vs misses, then split hit class if multiple multiplicities exist.
                var mult_map: std.AutoHashMapUnmanaged(StateId, u32) = .empty;
                for (multi_hits.items) |mh| try mult_map.put(arena, mh.src, mh.mult);

                for (touched_cls_list.items) |b_cls| {
                    const start_b = cls_start[b_cls];
                    const mid_b = split_cursor[b_cls];
                    const end_b = cls_end[b_cls];
                    const s1 = mid_b - start_b;
                    const s2 = end_b - mid_b;

                    var target_hit_cls: u32 = b_cls;
                    if (s1 > 0 and s2 > 0) {
                        const b_new = num_classes;
                        num_classes += 1;
                        if (s1 <= s2) {
                            cls_start[b_new] = start_b;
                            cls_end[b_new] = mid_b;
                            cls_start[b_cls] = mid_b;
                            for (elems[start_b..mid_b]) |m| state_cls[m] = b_new;
                            target_hit_cls = b_new;
                        } else {
                            cls_start[b_new] = mid_b;
                            cls_end[b_new] = end_b;
                            cls_end[b_cls] = mid_b;
                            for (elems[mid_b..end_b]) |m| state_cls[m] = b_new;
                            target_hit_cls = b_cls;
                        }
                        try worklist.append(arena, b_new);
                        in_worklist[b_new] = true;
                    }

                    // Sub-partition target_hit_cls by exact mult count if needed.
                    const hs = cls_start[target_hit_cls];
                    const he = cls_end[target_hit_cls];
                    if (he - hs <= 1) continue;

                    const HitOrder = struct {
                        m: *const std.AutoHashMapUnmanaged(StateId, u32),
                        fn less(ctx: @This(), x: StateId, y: StateId) bool {
                            return (ctx.m.get(x) orelse 0) < (ctx.m.get(y) orelse 0);
                        }
                    };
                    std.mem.sort(StateId, elems[hs..he], HitOrder{ .m = &mult_map }, HitOrder.less);
                    for (hs..he) |p| loc[elems[p]] = @intCast(p);

                    var cur_start = hs;
                    const base_mult = mult_map.get(elems[cur_start]) orelse 0;
                    var p = hs;
                    while (p < he) : (p += 1) {
                        const mv = mult_map.get(elems[p]) orelse 0;
                        if (mv != base_mult) break;
                    }
                    if (p < he) {
                        // Emit each remaining distinct mult run as a new class and update original class
                        cls_end[target_hit_cls] = @intCast(p);
                        if (!in_worklist[target_hit_cls]) {
                            try worklist.append(arena, target_hit_cls);
                            in_worklist[target_hit_cls] = true;
                        }
                        cur_start = @intCast(p);
                        while (cur_start < he) {
                            const run_mult = mult_map.get(elems[cur_start]) orelse 0;
                            var run_end = cur_start + 1;
                            while (run_end < he and (mult_map.get(elems[run_end]) orelse 0) == run_mult) : (run_end += 1) {}
                            const nc = num_classes;
                            num_classes += 1;
                            cls_start[nc] = cur_start;
                            cls_end[nc] = @intCast(run_end);
                            for (elems[cur_start..run_end]) |m| state_cls[m] = nc;
                            try worklist.append(arena, nc);
                            in_worklist[nc] = true;
                            cur_start = @intCast(run_end);
                        }
                    }
                }
            }
        }
    }

    if (num_classes == num) return;

    const class_to_state = try arena.alloc(StateId, num_classes);
    @memset(class_to_state, no_state);
    const mapping = try arena.alloc(StateId, num);

    var new_state_count: StateId = 0;
    for (0..num) |i| {
        const cls = state_cls[i];
        if (class_to_state[cls] == no_state) {
            class_to_state[cls] = new_state_count;
            new_state_count += 1;
        }
        mapping[i] = class_to_state[cls];
    }

    try fst.remapStates(mapping);
}

// ── Tests ──

test "minimize: already minimal" {
    const W = @import("../weight.zig").TropicalWeight;
    const string = @import("../string.zig");
    const allocator = std.testing.allocator;

    var fst = try string.compileString(W, allocator, "abc");
    defer fst.deinit();

    const orig_states = fst.numStates();
    try minimize(W, allocator, &fst);
    try std.testing.expectEqual(orig_states, fst.numStates());
}

test "minimize: merge equivalent states" {
    const W = @import("../weight.zig").TropicalWeight;
    const A = arc_mod.Arc(W);
    const allocator = std.testing.allocator;

    var fst = mutable_fst_mod.MutableFst(W).init(allocator);
    defer fst.deinit();

    _ = try fst.addState(); // 0
    _ = try fst.addState(); // 1
    _ = try fst.addState(); // 2
    fst.setStart(0);
    fst.setFinal(1, W.one);
    fst.setFinal(2, W.one);
    try fst.addArc(0, A.init(1, 1, W.one, 1));
    try fst.addArc(0, A.init(2, 2, W.one, 2));

    try minimize(W, allocator, &fst);
    try std.testing.expectEqual(2, fst.numStates());
}

test "minimize: multi-hop equivalence preserves olabel and weight distinctions" {
    const W = @import("../weight.zig").TropicalWeight;
    const A = arc_mod.Arc(W);
    const allocator = std.testing.allocator;

    // 0 --a:a/0--> 1 --b:x/1--> 3(final)
    // 0 --c:c/0--> 2 --b:y/1--> 4(final)  (3 & 4 merge, 1 & 2 stay separate because olabel differs!)
    // 0 --d:d/0--> 5 --b:x/1--> 6(final)  (1 & 5 merge!)
    var fst = mutable_fst_mod.MutableFst(W).init(allocator);
    defer fst.deinit();
    try fst.addStates(7);
    fst.setStart(0);
    fst.setFinal(3, W.one);
    fst.setFinal(4, W.one);
    fst.setFinal(6, W.one);
    try fst.addArc(0, A.init(1, 1, W.one, 1));
    try fst.addArc(0, A.init(2, 2, W.one, 2));
    try fst.addArc(0, A.init(3, 3, W.one, 5));
    try fst.addArc(1, A.init(10, 100, W.init(1.0), 3));
    try fst.addArc(2, A.init(10, 101, W.init(1.0), 4));
    try fst.addArc(5, A.init(10, 100, W.init(1.0), 6));

    try minimize(W, allocator, &fst);
    // Remaining classes: {0}, {1,5}, {2}, {3,4,6} => 4 states!
    try std.testing.expectEqual(@as(usize, 4), fst.numStates());
}

test "minimize: idempotent" {
    const W = @import("../weight.zig").TropicalWeight;
    const A = arc_mod.Arc(W);
    const allocator = std.testing.allocator;

    var fst = mutable_fst_mod.MutableFst(W).init(allocator);
    defer fst.deinit();

    _ = try fst.addState();
    _ = try fst.addState();
    _ = try fst.addState();
    fst.setStart(0);
    fst.setFinal(1, W.one);
    fst.setFinal(2, W.one);
    try fst.addArc(0, A.init(1, 1, W.one, 1));
    try fst.addArc(0, A.init(2, 2, W.one, 2));

    try minimize(W, allocator, &fst);
    const n1 = fst.numStates();

    try minimize(W, allocator, &fst);
    const n2 = fst.numStates();

    try std.testing.expectEqual(n1, n2);
}
