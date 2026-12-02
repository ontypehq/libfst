const std = @import("std");
const weight_mod = @import("weight.zig");
const arc_mod = @import("arc.zig");
const mutable_fst_mod = @import("mutable-fst.zig");
const fst_mod = @import("fst.zig");
const index_mod = @import("transduce-index.zig");
const transduce_mod = @import("transduce.zig");
const string_mod = @import("string.zig");
const io_text = @import("io/text.zig");
const io_binary = @import("io/binary.zig");
const compose_mod = @import("ops/compose.zig");
const determinize_mod = @import("ops/determinize.zig");
const minimize_mod = @import("ops/minimize.zig");
const rm_epsilon_mod = @import("ops/rm-epsilon.zig");
const shortest_path_mod = @import("ops/shortest-path.zig");
const union_mod = @import("ops/union.zig");
const concat_mod = @import("ops/concat.zig");
const closure_mod = @import("ops/closure.zig");
const invert_mod = @import("ops/invert.zig");
const optimize_mod = @import("ops/optimize.zig");
const rewrite_mod = @import("ops/rewrite.zig");
const difference_mod = @import("ops/difference.zig");
const replace_mod = @import("ops/replace.zig");
const project_mod = @import("ops/project.zig");
const connect_mod = @import("ops/connect.zig");
const reverse_mod = @import("ops/reverse.zig");

const W = weight_mod.TropicalWeight;
const A = arc_mod.Arc(W);
const Label = arc_mod.Label;
const StateId = arc_mod.StateId;
const epsilon = arc_mod.epsilon;
const no_state = arc_mod.no_state;
const MutableFst = mutable_fst_mod.MutableFst(W);
const FrozenFst = fst_mod.Fst(W);
const TransduceIndex = index_mod.TransduceIndex(W);
const TransduceScratch = transduce_mod.TransduceScratch(W);

const alloc = std.heap.c_allocator;

pub const FST_ABI_VERSION: u32 = 2;
pub const FST_NO_STATE: u32 = no_state;
pub const FST_EPSILON: u32 = epsilon;

pub const Fst = opaque {};
pub const FstMutable = opaque {};
pub const FstScratch = opaque {};

const MAGIC_FST: u64 = 0x4C465354_46535432; // "LFSTFST2"
const MAGIC_MUT: u64 = 0x4C465354_4D555432; // "LFSTMUT2"
const MAGIC_SCR: u64 = 0x4C465354_53435232; // "LFSTSCR2"
const MAGIC_FREED: u64 = 0xDEAD_BEEF_DEAD_BEEF;

const FstImpl = struct {
    magic: u64,
    graph: FrozenFst,
    index: TransduceIndex,
};

const FstMutableImpl = struct {
    magic: u64,
    fst: MutableFst,
};

const FstScratchImpl = struct {
    magic: u64,
    scratch: TransduceScratch,
};

pub const FstStatus = enum(c_int) {
    ok = 0,
    err_oom = 1,
    err_invalid_arg = 2,
    err_invalid_state = 3,
    err_io = 4,
    err_invalid_format = 5,
    err_unsupported_version = 6,
    err_no_path = 7,
    err_buffer_too_small = 8,
    err_unbounded = 9,
    err_not_linear = 10,
    err_cycle = 11,
    err_limit_exceeded = 12,
    _,
};

pub const FstClosureType = enum(c_int) {
    star = 0,
    plus = 1,
    ques = 2,
    _,
};

pub const FstProjectSide = enum(c_int) {
    input = 0,
    output = 1,
    _,
};

pub const FstArc = extern struct {
    ilabel: u32,
    olabel: u32,
    weight: f64,
    nextstate: u32,
};

fn unwrapFst(ptr: ?*Fst) ?*FstImpl {
    const raw = ptr orelse return null;
    const impl: *FstImpl = @ptrCast(@alignCast(raw));
    if (std.debug.runtime_safety) std.debug.assert(impl.magic == MAGIC_FST);
    if (impl.magic != MAGIC_FST) return null;
    return impl;
}

fn unwrapConstFst(ptr: ?*const Fst) ?*const FstImpl {
    const raw = ptr orelse return null;
    const impl: *const FstImpl = @ptrCast(@alignCast(raw));
    if (std.debug.runtime_safety) std.debug.assert(impl.magic == MAGIC_FST);
    if (impl.magic != MAGIC_FST) return null;
    return impl;
}

fn unwrapMut(ptr: ?*FstMutable) ?*FstMutableImpl {
    const raw = ptr orelse return null;
    const impl: *FstMutableImpl = @ptrCast(@alignCast(raw));
    if (std.debug.runtime_safety) std.debug.assert(impl.magic == MAGIC_MUT);
    if (impl.magic != MAGIC_MUT) return null;
    return impl;
}

fn unwrapConstMut(ptr: ?*const FstMutable) ?*const FstMutableImpl {
    const raw = ptr orelse return null;
    const impl: *const FstMutableImpl = @ptrCast(@alignCast(raw));
    if (std.debug.runtime_safety) std.debug.assert(impl.magic == MAGIC_MUT);
    if (impl.magic != MAGIC_MUT) return null;
    return impl;
}

fn unwrapScratch(ptr: ?*FstScratch) ?*FstScratchImpl {
    const raw = ptr orelse return null;
    const impl: *FstScratchImpl = @ptrCast(@alignCast(raw));
    if (std.debug.runtime_safety) std.debug.assert(impl.magic == MAGIC_SCR);
    if (impl.magic != MAGIC_SCR) return null;
    return impl;
}

fn mapCommonError(err: anyerror) ?FstStatus {
    return switch (err) {
        error.OutOfMemory => .err_oom,
        error.UnsupportedVersion => .err_unsupported_version,
        error.InvalidMagic, error.WeightTypeMismatch, error.InvalidFormat, error.UnexpectedEof => .err_invalid_format,
        error.NoPath, error.NoAcceptingPath => .err_no_path,
        error.BufferTooSmall => .err_buffer_too_small,
        error.Unbounded, error.DivergentEpsilonClosure => .err_unbounded,
        error.NotLinearPath => .err_not_linear,
        error.CyclicPath, error.CyclicDependency => .err_cycle,
        error.DeterminizeLimitExceeded, error.LabelOverflow => .err_limit_exceeded,
        error.InvalidWeight,
        error.WeightOverflow,
        error.InvalidByteLabel,
        error.UnsupportedTransducerDeterminize,
        error.EpsilonNotAllowed,
        error.InvalidDifferenceInput,
        error.UnsupportedWeightedRewrite,
        error.InvalidRange,
        => .err_invalid_arg,
        else => null,
    };
}

fn mapOpError(err: anyerror) FstStatus {
    return mapCommonError(err) orelse .err_invalid_arg;
}

fn mapIoError(err: anyerror) FstStatus {
    return mapCommonError(err) orelse .err_io;
}

fn boxMutable(m_in: MutableFst) error{OutOfMemory}!*FstMutable {
    var m = m_in;
    errdefer m.deinit();
    const impl = try alloc.create(FstMutableImpl);
    impl.* = .{
        .magic = MAGIC_MUT,
        .fst = m,
    };
    return @ptrCast(impl);
}

fn boxFrozen(g_in: FrozenFst) error{OutOfMemory}!*Fst {
    var g = g_in;
    errdefer g.deinit();
    var idx = try TransduceIndex.build(alloc, &g);
    errdefer idx.deinit();
    const impl = try alloc.create(FstImpl);
    impl.* = .{
        .magic = MAGIC_FST,
        .graph = g,
        .index = idx,
    };
    return @ptrCast(impl);
}

fn sliceFromOptionalConst(ptr: ?[*]const u8, len: usize) ?[]const u8 {
    if (len == 0) return &.{};
    const p = ptr orelse return null;
    return p[0..len];
}

fn sliceFromOptionalMut(ptr: ?[*]u8, len: usize) ?[]u8 {
    if (len == 0) return &.{};
    const p = ptr orelse return null;
    return p[0..len];
}

fn copyBytesOut(str: []const u8, out_buf: ?[*]u8, out_cap: usize, out_len: *usize) FstStatus {
    out_len.* = str.len;
    if (out_cap < str.len) return .err_buffer_too_small;
    if (str.len > 0) {
        @memcpy(out_buf.?[0..str.len], str);
    }
    return .ok;
}

// ── ABI & Diagnostics ──

export fn fst_abi_version() u32 {
    return FST_ABI_VERSION;
}

export fn fst_status_str(status: FstStatus) [*:0]const u8 {
    return switch (status) {
        .ok => "FST_OK",
        .err_oom => "FST_ERR_OOM",
        .err_invalid_arg => "FST_ERR_INVALID_ARG",
        .err_invalid_state => "FST_ERR_INVALID_STATE",
        .err_io => "FST_ERR_IO",
        .err_invalid_format => "FST_ERR_INVALID_FORMAT",
        .err_unsupported_version => "FST_ERR_UNSUPPORTED_VERSION",
        .err_no_path => "FST_ERR_NO_PATH",
        .err_buffer_too_small => "FST_ERR_BUFFER_TOO_SMALL",
        .err_unbounded => "FST_ERR_UNBOUNDED",
        .err_not_linear => "FST_ERR_NOT_LINEAR",
        .err_cycle => "FST_ERR_CYCLE",
        .err_limit_exceeded => "FST_ERR_LIMIT_EXCEEDED",
        _ => "FST_ERR_UNKNOWN",
    };
}

// ── MutableFst lifecycle & construction ──

export fn fst_mutable_new() ?*FstMutable {
    const m = MutableFst.init(alloc);
    return boxMutable(m) catch null;
}

export fn fst_mutable_clone(fst: ?*const FstMutable, out: ?*?*FstMutable) FstStatus {
    if (out) |o| o.* = null;
    const out_ptr = out orelse return .err_invalid_arg;
    const f = unwrapConstMut(fst) orelse return .err_invalid_arg;

    const cloned = f.fst.clone(alloc) catch |err| return mapOpError(err);
    out_ptr.* = boxMutable(cloned) catch return .err_oom;
    return .ok;
}

export fn fst_mutable_free(fst: ?*FstMutable) void {
    const f = unwrapFstOrMutFree(FstMutableImpl, MAGIC_MUT, fst) orelse return;
    f.magic = MAGIC_FREED;
    f.fst.deinit();
    alloc.destroy(f);
}

fn unwrapFstOrMutFree(comptime T: type, comptime magic: u64, ptr: anytype) ?*T {
    const raw = ptr orelse return null;
    const impl: *T = @ptrCast(@alignCast(raw));
    if (std.debug.runtime_safety) std.debug.assert(impl.magic == magic);
    if (impl.magic != magic) return null;
    return impl;
}

export fn fst_mutable_add_state(fst: ?*FstMutable, out_state: ?*u32) FstStatus {
    const f = unwrapMut(fst) orelse return .err_invalid_arg;
    const s = f.fst.addState() catch |err| return mapOpError(err);
    if (out_state) |o| o.* = s;
    return .ok;
}

export fn fst_mutable_set_start(fst: ?*FstMutable, state: u32) FstStatus {
    const f = unwrapMut(fst) orelse return .err_invalid_arg;
    if (state != no_state and state >= f.fst.numStates()) return .err_invalid_state;
    f.fst.setStart(state);
    return .ok;
}

export fn fst_mutable_set_final(fst: ?*FstMutable, state: u32, weight: f64) FstStatus {
    const f = unwrapMut(fst) orelse return .err_invalid_arg;
    if (state >= f.fst.numStates()) return .err_invalid_state;
    const w = W.init(weight);
    if (!w.isValid()) return .err_invalid_arg;
    f.fst.setFinal(state, w.canonicalize());
    return .ok;
}

export fn fst_mutable_add_arc(
    fst: ?*FstMutable,
    src: u32,
    ilabel: u32,
    olabel: u32,
    weight: f64,
    nextstate: u32,
) FstStatus {
    const f = unwrapMut(fst) orelse return .err_invalid_arg;
    const n = f.fst.numStates();
    if (src >= n or nextstate >= n) return .err_invalid_state;
    const w = W.init(weight);
    if (!w.isValid()) return .err_invalid_arg;
    f.fst.addArc(src, A.init(ilabel, olabel, w.canonicalize(), nextstate)) catch |err| return mapOpError(err);
    return .ok;
}

// ── MutableFst queries ──

export fn fst_mutable_start(fst: ?*const FstMutable) u32 {
    const f = unwrapConstMut(fst) orelse return FST_NO_STATE;
    return f.fst.start();
}

export fn fst_mutable_num_states(fst: ?*const FstMutable) u32 {
    const f = unwrapConstMut(fst) orelse return 0;
    return @intCast(f.fst.numStates());
}

export fn fst_mutable_total_arcs(fst: ?*const FstMutable) usize {
    const f = unwrapConstMut(fst) orelse return 0;
    return f.fst.totalArcs();
}

export fn fst_mutable_num_arcs(fst: ?*const FstMutable, state: u32) u32 {
    const f = unwrapConstMut(fst) orelse return 0;
    if (state >= f.fst.numStates()) return 0;
    return @intCast(f.fst.numArcs(state));
}

export fn fst_mutable_final_weight(fst: ?*const FstMutable, state: u32) f64 {
    const f = unwrapConstMut(fst) orelse return W.zero.value;
    if (state >= f.fst.numStates()) return W.zero.value;
    return f.fst.finalWeight(state).value;
}

export fn fst_mutable_get_arcs(
    fst: ?*const FstMutable,
    state: u32,
    buf: ?[*]FstArc,
    cap: usize,
    out_len: ?*usize,
) FstStatus {
    const len_ptr = out_len orelse return .err_invalid_arg;
    len_ptr.* = 0;
    const f = unwrapConstMut(fst) orelse return .err_invalid_arg;
    if (buf == null and cap > 0) return .err_invalid_arg;
    if (state >= f.fst.numStates()) return .err_invalid_state;

    const arcs = f.fst.arcs(state);
    len_ptr.* = arcs.len;
    if (cap < arcs.len) return .err_buffer_too_small;
    if (arcs.len > 0) {
        const dst = buf.?[0..arcs.len];
        for (arcs, 0..) |a, i| {
            dst[i] = .{
                .ilabel = a.ilabel,
                .olabel = a.olabel,
                .weight = a.weight.value,
                .nextstate = a.nextstate,
            };
        }
    }
    return .ok;
}

// ── Frozen Fst lifecycle, I/O & queries ──

export fn fst_freeze(src: ?*const FstMutable, out: ?*?*Fst) FstStatus {
    if (out) |o| o.* = null;
    const out_ptr = out orelse return .err_invalid_arg;
    const s = unwrapConstMut(src) orelse return .err_invalid_arg;

    const frozen = FrozenFst.fromMutable(alloc, &s.fst) catch |err| return mapOpError(err);
    out_ptr.* = boxFrozen(frozen) catch return .err_oom;
    return .ok;
}

export fn fst_free(fst: ?*Fst) void {
    const f = unwrapFstOrMutFree(FstImpl, MAGIC_FST, fst) orelse return;
    f.magic = MAGIC_FREED;
    f.index.deinit();
    f.graph.deinit();
    alloc.destroy(f);
}

export fn fst_load(path: ?[*:0]const u8, out: ?*?*Fst) FstStatus {
    if (out) |o| o.* = null;
    const out_ptr = out orelse return .err_invalid_arg;
    const p = path orelse return .err_invalid_arg;

    var threaded = std.Io.Threaded.init_single_threaded;
    const graph = io_binary.readBinary(W, alloc, threaded.io(), std.mem.span(p)) catch |err| {
        return mapIoError(err);
    };
    out_ptr.* = boxFrozen(graph) catch return .err_oom;
    return .ok;
}

export fn fst_from_bytes(bytes: ?[*]const u8, len: usize, out: ?*?*Fst) FstStatus {
    if (out) |o| o.* = null;
    const out_ptr = out orelse return .err_invalid_arg;
    const slice = sliceFromOptionalConst(bytes, len) orelse return .err_invalid_arg;

    const graph = FrozenFst.fromBytes(alloc, slice) catch |err| return mapOpError(err);
    out_ptr.* = boxFrozen(graph) catch return .err_oom;
    return .ok;
}

export fn fst_save(fst: ?*const Fst, path: ?[*:0]const u8) FstStatus {
    const f = unwrapConstFst(fst) orelse return .err_invalid_arg;
    const p = path orelse return .err_invalid_arg;

    var threaded = std.Io.Threaded.init_single_threaded;
    io_binary.writeBinary(W, &f.graph, threaded.io(), std.mem.span(p)) catch |err| {
        return mapIoError(err);
    };
    return .ok;
}

export fn fst_read_text(path: ?[*:0]const u8, out: ?*?*FstMutable) FstStatus {
    if (out) |o| o.* = null;
    const out_ptr = out orelse return .err_invalid_arg;
    const p = path orelse return .err_invalid_arg;

    var threaded = std.Io.Threaded.init_single_threaded;
    const content = std.Io.Dir.cwd().readFileAlloc(
        threaded.io(),
        std.mem.span(p),
        alloc,
        .limited(256 * 1024 * 1024),
    ) catch |err| return mapIoError(err);
    defer alloc.free(content);

    const m = io_text.readText(W, alloc, content) catch |err| return mapOpError(err);
    out_ptr.* = boxMutable(m) catch return .err_oom;
    return .ok;
}

export fn fst_start(fst: ?*const Fst) u32 {
    const f = unwrapConstFst(fst) orelse return FST_NO_STATE;
    return f.graph.start();
}

export fn fst_num_states(fst: ?*const Fst) u32 {
    const f = unwrapConstFst(fst) orelse return 0;
    return f.graph.numStates();
}

export fn fst_total_arcs(fst: ?*const Fst) usize {
    const f = unwrapConstFst(fst) orelse return 0;
    return f.graph.totalArcs();
}

export fn fst_num_arcs(fst: ?*const Fst, state: u32) u32 {
    const f = unwrapConstFst(fst) orelse return 0;
    if (state >= f.graph.numStates()) return 0;
    return f.graph.numArcs(state);
}

export fn fst_final_weight(fst: ?*const Fst, state: u32) f64 {
    const f = unwrapConstFst(fst) orelse return W.zero.value;
    if (state >= f.graph.numStates()) return W.zero.value;
    return f.graph.finalWeight(state).value;
}

export fn fst_get_arcs(
    fst: ?*const Fst,
    state: u32,
    buf: ?[*]FstArc,
    cap: usize,
    out_len: ?*usize,
) FstStatus {
    const len_ptr = out_len orelse return .err_invalid_arg;
    len_ptr.* = 0;
    const f = unwrapConstFst(fst) orelse return .err_invalid_arg;
    if (buf == null and cap > 0) return .err_invalid_arg;
    if (state >= f.graph.numStates()) return .err_invalid_state;

    const r = f.graph.stateArcRange(state);
    const n = r.end - r.start;
    len_ptr.* = n;
    if (cap < n) return .err_buffer_too_small;
    if (n > 0) {
        const ils = f.graph.ilabels();
        const ols = f.graph.olabels();
        const nss = f.graph.nextstates();
        const ws = f.graph.weights();
        const dst = buf.?[0..n];
        for (0..n) |i| {
            const gi = r.start + i;
            dst[i] = .{
                .ilabel = ils[gi],
                .olabel = ols[gi],
                .weight = ws[gi],
                .nextstate = nss[gi],
            };
        }
    }
    return .ok;
}

// ── High-speed byte transduction ──

export fn fst_scratch_new() ?*FstScratch {
    const impl = alloc.create(FstScratchImpl) catch return null;
    impl.* = .{
        .magic = MAGIC_SCR,
        .scratch = TransduceScratch.init(alloc),
    };
    return @ptrCast(impl);
}

export fn fst_scratch_free(scratch: ?*FstScratch) void {
    const s = unwrapFstOrMutFree(FstScratchImpl, MAGIC_SCR, scratch) orelse return;
    s.magic = MAGIC_FREED;
    s.scratch.deinit();
    alloc.destroy(s);
}

export fn fst_transduce(
    fst: ?*const Fst,
    input: ?[*]const u8,
    input_len: usize,
    out_buf: ?[*]u8,
    out_cap: usize,
    out_len: ?*usize,
    scratch: ?*FstScratch,
) FstStatus {
    const len_ptr = out_len orelse return .err_invalid_arg;
    len_ptr.* = 0;

    const f = unwrapConstFst(fst) orelse return .err_invalid_arg;
    const in_slice = sliceFromOptionalConst(input, input_len) orelse return .err_invalid_arg;
    const out_slice = sliceFromOptionalMut(out_buf, out_cap) orelse return .err_invalid_arg;

    var temp_scratch: ?TransduceScratch = null;
    defer if (temp_scratch) |*ts| ts.deinit();

    const ws: *TransduceScratch = if (scratch) |sc| blk: {
        const impl = unwrapScratch(sc) orelse return .err_invalid_arg;
        break :blk &impl.scratch;
    } else blk: {
        temp_scratch = TransduceScratch.init(alloc);
        break :blk &temp_scratch.?;
    };

    var req_len: usize = 0;
    const res = transduce_mod.transduceIntoBuffer(
        W,
        &f.graph,
        &f.index,
        in_slice,
        out_slice,
        &req_len,
        ws,
    ) catch |err| {
        if (err == error.BufferTooSmall) {
            len_ptr.* = req_len;
        }
        return mapOpError(err);
    };

    len_ptr.* = res.len;
    return .ok;
}

// ── In-place mutating operations ──

export fn fst_union(a: ?*FstMutable, b: ?*const FstMutable) FstStatus {
    const fa = unwrapMut(a) orelse return .err_invalid_arg;
    const fb = unwrapConstMut(b) orelse return .err_invalid_arg;
    union_mod.union_(W, &fa.fst, &fb.fst) catch |err| return mapOpError(err);
    return .ok;
}

export fn fst_concat(a: ?*FstMutable, b: ?*const FstMutable) FstStatus {
    const fa = unwrapMut(a) orelse return .err_invalid_arg;
    const fb = unwrapConstMut(b) orelse return .err_invalid_arg;
    concat_mod.concat(W, &fa.fst, &fb.fst) catch |err| return mapOpError(err);
    return .ok;
}

export fn fst_closure(fst: ?*FstMutable, ctype: FstClosureType) FstStatus {
    const f = unwrapMut(fst) orelse return .err_invalid_arg;
    const ztype: closure_mod.ClosureType = switch (ctype) {
        .star => .star,
        .plus => .plus,
        .ques => .ques,
        _ => return .err_invalid_arg,
    };
    closure_mod.closure(W, &f.fst, ztype) catch |err| return mapOpError(err);
    return .ok;
}

export fn fst_invert(fst: ?*FstMutable) FstStatus {
    const f = unwrapMut(fst) orelse return .err_invalid_arg;
    invert_mod.invert(W, &f.fst);
    return .ok;
}

export fn fst_project(fst: ?*FstMutable, side: FstProjectSide) FstStatus {
    const f = unwrapMut(fst) orelse return .err_invalid_arg;
    const zside: project_mod.ProjectType = switch (side) {
        .input => .input,
        .output => .output,
        _ => return .err_invalid_arg,
    };
    project_mod.project(W, &f.fst, zside);
    return .ok;
}

export fn fst_erase_output(fst: ?*FstMutable) FstStatus {
    const f = unwrapMut(fst) orelse return .err_invalid_arg;
    project_mod.eraseOutput(W, &f.fst);
    return .ok;
}

export fn fst_minimize(fst: ?*FstMutable) FstStatus {
    const f = unwrapMut(fst) orelse return .err_invalid_arg;
    minimize_mod.minimize(W, alloc, &f.fst) catch |err| return mapOpError(err);
    return .ok;
}

// ── Constructive operations ──

export fn fst_compose(a: ?*const FstMutable, b: ?*const FstMutable, out: ?*?*FstMutable) FstStatus {
    if (out) |o| o.* = null;
    const out_ptr = out orelse return .err_invalid_arg;
    const fa = unwrapConstMut(a) orelse return .err_invalid_arg;
    const fb = unwrapConstMut(b) orelse return .err_invalid_arg;

    const res = compose_mod.compose(W, alloc, &fa.fst, &fb.fst) catch |err| return mapOpError(err);
    out_ptr.* = boxMutable(res) catch return .err_oom;
    return .ok;
}

export fn fst_compose_frozen(a: ?*const FstMutable, b: ?*const Fst, out: ?*?*FstMutable) FstStatus {
    if (out) |o| o.* = null;
    const out_ptr = out orelse return .err_invalid_arg;
    const fa = unwrapConstMut(a) orelse return .err_invalid_arg;
    const fb = unwrapConstFst(b) orelse return .err_invalid_arg;

    const res = compose_mod.compose(W, alloc, &fa.fst, &fb.graph) catch |err| return mapOpError(err);
    out_ptr.* = boxMutable(res) catch return .err_oom;
    return .ok;
}

export fn fst_determinize(fst: ?*const FstMutable, out: ?*?*FstMutable) FstStatus {
    if (out) |o| o.* = null;
    const out_ptr = out orelse return .err_invalid_arg;
    const f = unwrapConstMut(fst) orelse return .err_invalid_arg;

    const res = determinize_mod.determinize(W, alloc, &f.fst) catch |err| return mapOpError(err);
    out_ptr.* = boxMutable(res) catch return .err_oom;
    return .ok;
}

export fn fst_rm_epsilon(fst: ?*const FstMutable, out: ?*?*FstMutable) FstStatus {
    if (out) |o| o.* = null;
    const out_ptr = out orelse return .err_invalid_arg;
    const f = unwrapConstMut(fst) orelse return .err_invalid_arg;

    const res = rm_epsilon_mod.rmEpsilon(W, alloc, &f.fst) catch |err| return mapOpError(err);
    out_ptr.* = boxMutable(res) catch return .err_oom;
    return .ok;
}

export fn fst_shortest_path(fst: ?*const FstMutable, out: ?*?*FstMutable) FstStatus {
    if (out) |o| o.* = null;
    const out_ptr = out orelse return .err_invalid_arg;
    const f = unwrapConstMut(fst) orelse return .err_invalid_arg;

    const res = shortest_path_mod.shortestPath(W, alloc, &f.fst) catch |err| return mapOpError(err);
    out_ptr.* = boxMutable(res) catch return .err_oom;
    return .ok;
}

export fn fst_connect(fst: ?*const FstMutable, out: ?*?*FstMutable) FstStatus {
    if (out) |o| o.* = null;
    const out_ptr = out orelse return .err_invalid_arg;
    const f = unwrapConstMut(fst) orelse return .err_invalid_arg;

    const res = connect_mod.connect(W, alloc, &f.fst) catch |err| return mapOpError(err);
    out_ptr.* = boxMutable(res) catch return .err_oom;
    return .ok;
}

export fn fst_reverse(fst: ?*const FstMutable, out: ?*?*FstMutable) FstStatus {
    if (out) |o| o.* = null;
    const out_ptr = out orelse return .err_invalid_arg;
    const f = unwrapConstMut(fst) orelse return .err_invalid_arg;

    const res = reverse_mod.reverse(W, alloc, &f.fst) catch |err| return mapOpError(err);
    out_ptr.* = boxMutable(res) catch return .err_oom;
    return .ok;
}

export fn fst_optimize(fst: ?*const FstMutable, out: ?*?*FstMutable) FstStatus {
    if (out) |o| o.* = null;
    const out_ptr = out orelse return .err_invalid_arg;
    const f = unwrapConstMut(fst) orelse return .err_invalid_arg;

    const res = optimize_mod.optimize(W, alloc, &f.fst) catch |err| return mapOpError(err);
    out_ptr.* = boxMutable(res) catch return .err_oom;
    return .ok;
}

export fn fst_difference(a: ?*const FstMutable, b: ?*const FstMutable, out: ?*?*FstMutable) FstStatus {
    if (out) |o| o.* = null;
    const out_ptr = out orelse return .err_invalid_arg;
    const fa = unwrapConstMut(a) orelse return .err_invalid_arg;
    const fb = unwrapConstMut(b) orelse return .err_invalid_arg;

    const res = difference_mod.difference(W, alloc, &fa.fst, &fb.fst) catch |err| return mapOpError(err);
    out_ptr.* = boxMutable(res) catch return .err_oom;
    return .ok;
}

export fn fst_cdrewrite(
    tau: ?*const FstMutable,
    lambda: ?*const FstMutable,
    rho: ?*const FstMutable,
    sigma: ?*const FstMutable,
    out: ?*?*FstMutable,
) FstStatus {
    if (out) |o| o.* = null;
    const out_ptr = out orelse return .err_invalid_arg;
    const ft = unwrapConstMut(tau) orelse return .err_invalid_arg;
    const fl = unwrapConstMut(lambda) orelse return .err_invalid_arg;
    const fr = unwrapConstMut(rho) orelse return .err_invalid_arg;
    const fs = unwrapConstMut(sigma) orelse return .err_invalid_arg;

    const res = rewrite_mod.cdrewrite(W, alloc, &ft.fst, &fl.fst, &fr.fst, &fs.fst) catch |err| {
        return mapOpError(err);
    };
    out_ptr.* = boxMutable(res) catch return .err_oom;
    return .ok;
}

export fn fst_replace(
    root: ?*const FstMutable,
    labels: ?[*]const u32,
    fsts: ?[*]const ?*const FstMutable,
    num_pairs: usize,
    out: ?*?*FstMutable,
) FstStatus {
    if (out) |o| o.* = null;
    const out_ptr = out orelse return .err_invalid_arg;
    const fr = unwrapConstMut(root) orelse return .err_invalid_arg;
    if (num_pairs > 0 and (labels == null or fsts == null)) return .err_invalid_arg;

    const pairs = alloc.alloc(replace_mod.ReplacePair(W), num_pairs) catch return .err_oom;
    defer alloc.free(pairs);

    for (0..num_pairs) |i| {
        const sub = unwrapConstMut(fsts.?[i]) orelse return .err_invalid_arg;
        pairs[i] = .{
            .label = labels.?[i],
            .fst = &sub.fst,
        };
    }

    const res = replace_mod.replace(W, alloc, &fr.fst, pairs) catch |err| return mapOpError(err);
    out_ptr.* = boxMutable(res) catch return .err_oom;
    return .ok;
}

// ── String utilities ──

export fn fst_compile_string(input: ?[*]const u8, len: usize, out: ?*?*FstMutable) FstStatus {
    return fst_compile_string_pair(input, len, input, len, out);
}

export fn fst_compile_string_pair(
    input: ?[*]const u8,
    input_len: usize,
    output: ?[*]const u8,
    output_len: usize,
    out: ?*?*FstMutable,
) FstStatus {
    if (out) |o| o.* = null;
    const out_ptr = out orelse return .err_invalid_arg;
    const in_slice = sliceFromOptionalConst(input, input_len) orelse return .err_invalid_arg;
    const out_slice = sliceFromOptionalConst(output, output_len) orelse return .err_invalid_arg;

    const m = string_mod.compileStringTransducer(W, alloc, in_slice, out_slice) catch |err| {
        return mapOpError(err);
    };
    out_ptr.* = boxMutable(m) catch return .err_oom;
    return .ok;
}

fn printTapeCommon(
    fst: ?*const FstMutable,
    out_buf: ?[*]u8,
    out_cap: usize,
    out_len: ?*usize,
    comptime output_tape: bool,
) FstStatus {
    const len_ptr = out_len orelse return .err_invalid_arg;
    len_ptr.* = 0;
    const f = unwrapConstMut(fst) orelse return .err_invalid_arg;
    if (out_buf == null and out_cap > 0) return .err_invalid_arg;

    const str = if (output_tape)
        string_mod.printOutputString(W, alloc, &f.fst) catch |err| return mapOpError(err)
    else
        string_mod.printString(W, alloc, &f.fst) catch |err| return mapOpError(err);
    defer alloc.free(str);

    return copyBytesOut(str, out_buf, out_cap, len_ptr);
}

export fn fst_print_string(
    fst: ?*const FstMutable,
    out_buf: ?[*]u8,
    out_cap: usize,
    out_len: ?*usize,
) FstStatus {
    return printTapeCommon(fst, out_buf, out_cap, out_len, false);
}

export fn fst_print_output_string(
    fst: ?*const FstMutable,
    out_buf: ?[*]u8,
    out_cap: usize,
    out_len: ?*usize,
) FstStatus {
    return printTapeCommon(fst, out_buf, out_cap, out_len, true);
}

// ── Tests ──

test "c-api: abi version and status strings" {
    try std.testing.expectEqual(@as(u32, 2), fst_abi_version());
    try std.testing.expectEqualStrings("FST_OK", std.mem.span(fst_status_str(.ok)));
    try std.testing.expectEqualStrings("FST_ERR_BUFFER_TOO_SMALL", std.mem.span(fst_status_str(.err_buffer_too_small)));
    try std.testing.expectEqualStrings("FST_ERR_UNSUPPORTED_VERSION", std.mem.span(fst_status_str(.err_unsupported_version)));
    try std.testing.expectEqualStrings("FST_ERR_UNKNOWN", std.mem.span(fst_status_str(@enumFromInt(99))));
}

test "c-api: mutable validation, NaN/-inf rejected, compile pair, erase output" {
    const m: ?*FstMutable = fst_mutable_new();
    try std.testing.expect(m != null);
    defer fst_mutable_free(m);

    var s0: u32 = 99;
    var s1: u32 = 99;
    try std.testing.expectEqual(FstStatus.ok, fst_mutable_add_state(m, &s0));
    try std.testing.expectEqual(FstStatus.ok, fst_mutable_add_state(m, &s1));
    try std.testing.expectEqual(FstStatus.ok, fst_mutable_set_start(m, s0));
    try std.testing.expectEqual(FstStatus.err_invalid_state, fst_mutable_set_start(m, 99));
    try std.testing.expectEqual(FstStatus.err_invalid_arg, fst_mutable_set_final(m, s1, std.math.nan(f64)));
    try std.testing.expectEqual(FstStatus.err_invalid_arg, fst_mutable_set_final(m, s1, -std.math.inf(f64)));
    try std.testing.expectEqual(FstStatus.ok, fst_mutable_set_final(m, s1, 0.0));
    try std.testing.expectEqual(FstStatus.err_invalid_arg, fst_mutable_add_arc(m, s0, 'a' + 1, 'b' + 1, std.math.nan(f64), s1));
    try std.testing.expectEqual(FstStatus.err_invalid_state, fst_mutable_add_arc(m, s0, 'a' + 1, 'b' + 1, 1.0, 42));
    try std.testing.expectEqual(FstStatus.ok, fst_mutable_add_arc(m, s0, 'a' + 1, 'b' + 1, 1.5, s1));
    try std.testing.expectEqual(@as(usize, 1), fst_mutable_total_arcs(m));

    var frozen: ?*Fst = null;
    try std.testing.expectEqual(FstStatus.ok, fst_freeze(m, &frozen));
    defer fst_free(frozen);
    try std.testing.expect(frozen != null);

    var arc_buf: [2]FstArc = undefined;
    var arc_len: usize = 0;
    try std.testing.expectEqual(FstStatus.ok, fst_get_arcs(frozen, 0, &arc_buf, 2, &arc_len));
    try std.testing.expectEqual(@as(usize, 1), arc_len);
    try std.testing.expectEqual(@as(u32, 'b' + 1), arc_buf[0].olabel);

    // compile_string_pair & erase_output
    var pair: ?*FstMutable = null;
    try std.testing.expectEqual(FstStatus.ok, fst_compile_string_pair("abc", 3, "xy", 2, &pair));
    defer fst_mutable_free(pair);

    var out_buf: [8]u8 = undefined;
    var out_len: usize = 0;
    try std.testing.expectEqual(FstStatus.ok, fst_print_output_string(pair, &out_buf, out_buf.len, &out_len));
    try std.testing.expectEqualStrings("xy", out_buf[0..out_len]);

    try std.testing.expectEqual(FstStatus.ok, fst_erase_output(pair));
    try std.testing.expectEqual(FstStatus.ok, fst_print_output_string(pair, &out_buf, out_buf.len, &out_len));
    try std.testing.expectEqual(@as(usize, 0), out_len);
}

test "c-api: self-aliasing union and concat succeed without UAF" {
    var a: ?*FstMutable = null;
    try std.testing.expectEqual(FstStatus.ok, fst_compile_string("x", 1, &a));
    defer fst_mutable_free(a);

    try std.testing.expectEqual(FstStatus.ok, fst_union(a, a));
    try std.testing.expectEqual(FstStatus.ok, fst_concat(a, a));
    try std.testing.expect(fst_mutable_num_states(a) > 2);
}

test "c-api: transduce empty input (NULL, 0), buffer-too-small contract, and scratch NULL vs reusable" {
    var m: ?*FstMutable = null;
    try std.testing.expectEqual(FstStatus.ok, fst_compile_string_pair(null, 0, "hello", 5, &m));
    defer fst_mutable_free(m);

    var f: ?*Fst = null;
    try std.testing.expectEqual(FstStatus.ok, fst_freeze(m, &f));
    defer fst_free(f);

    var req_len: usize = 0;
    var small_buf = [3]u8{ 0xAA, 0xAA, 0xAA };
    // NULL scratch path
    try std.testing.expectEqual(
        FstStatus.err_buffer_too_small,
        fst_transduce(f, null, 0, &small_buf, small_buf.len, &req_len, null),
    );
    try std.testing.expectEqual(@as(usize, 5), req_len);
    try std.testing.expectEqualSlices(u8, &.{ 0xAA, 0xAA, 0xAA }, &small_buf);

    // Zero-cap size query
    req_len = 0;
    try std.testing.expectEqual(
        FstStatus.err_buffer_too_small,
        fst_transduce(f, null, 0, null, 0, &req_len, null),
    );
    try std.testing.expectEqual(@as(usize, 5), req_len);

    // Exact buffer with reusable scratch
    const scr = fst_scratch_new();
    try std.testing.expect(scr != null);
    defer fst_scratch_free(scr);

    var ok_buf: [5]u8 = undefined;
    try std.testing.expectEqual(
        FstStatus.ok,
        fst_transduce(f, null, 0, &ok_buf, ok_buf.len, &req_len, scr),
    );
    try std.testing.expectEqual(@as(usize, 5), req_len);
    try std.testing.expectEqualStrings("hello", &ok_buf);
}

test "c-api: v1 bytes rejected, cycles return ERR_CYCLE / ERR_UNBOUNDED, save/load roundtrip" {
    // Fake v1 header bytes (24 bytes): magic "FST!" LE + version=1
    var v1_hdr: [24]u8 = @splat(0);
    v1_hdr[0] = 'F';
    v1_hdr[1] = 'S';
    v1_hdr[2] = 'T';
    v1_hdr[3] = '!';
    v1_hdr[4] = 1; // version = 1
    v1_hdr[5] = 0;
    var out_f: ?*Fst = null;
    try std.testing.expectEqual(FstStatus.err_unsupported_version, fst_from_bytes(&v1_hdr, v1_hdr.len, &out_f));
    try std.testing.expect(out_f == null);

    // Self-loop print_output_string -> FST_ERR_CYCLE
    const loop_m = fst_mutable_new();
    defer fst_mutable_free(loop_m);
    var s0: u32 = 0;
    try std.testing.expectEqual(FstStatus.ok, fst_mutable_add_state(loop_m, &s0));
    try std.testing.expectEqual(FstStatus.ok, fst_mutable_set_start(loop_m, s0));
    try std.testing.expectEqual(FstStatus.ok, fst_mutable_add_arc(loop_m, s0, 0, 0, 0.0, s0));
    var out_buf: [8]u8 = undefined;
    var out_len: usize = 0;
    try std.testing.expectEqual(FstStatus.err_cycle, fst_print_output_string(loop_m, &out_buf, 8, &out_len));

    // Negative epsilon cycle -> FST_ERR_UNBOUNDED on fst_transduce
    const neg_m = fst_mutable_new();
    defer fst_mutable_free(neg_m);
    _ = fst_mutable_add_state(neg_m, &s0);
    try std.testing.expectEqual(FstStatus.ok, fst_mutable_set_start(neg_m, s0));
    try std.testing.expectEqual(FstStatus.ok, fst_mutable_set_final(neg_m, s0, 0.0));
    try std.testing.expectEqual(FstStatus.ok, fst_mutable_add_arc(neg_m, s0, 0, 'x' + 1, -1.0, s0));
    var neg_f: ?*Fst = null;
    try std.testing.expectEqual(FstStatus.ok, fst_freeze(neg_m, &neg_f));
    defer fst_free(neg_f);
    try std.testing.expectEqual(FstStatus.err_unbounded, fst_transduce(neg_f, null, 0, &out_buf, 8, &out_len, null));

    // Save + load roundtrip
    var str_m: ?*FstMutable = null;
    try std.testing.expectEqual(FstStatus.ok, fst_compile_string_pair("hi", 2, "yo", 2, &str_m));
    defer fst_mutable_free(str_m);
    var str_f: ?*Fst = null;
    try std.testing.expectEqual(FstStatus.ok, fst_freeze(str_m, &str_f));
    defer fst_free(str_f);

    const path = "/tmp/libfst_v2_c_api_roundtrip.fst";
    try std.testing.expectEqual(FstStatus.ok, fst_save(str_f, path));
    defer std.Io.Dir.cwd().deleteFile(std.Io.Threaded.global_single_threaded.io(), path) catch {};

    var loaded: ?*Fst = null;
    try std.testing.expectEqual(FstStatus.ok, fst_load(path, &loaded));
    defer fst_free(loaded);

    try std.testing.expectEqual(FstStatus.ok, fst_transduce(loaded, "hi", 2, &out_buf, 8, &out_len, null));
    try std.testing.expectEqualStrings("yo", out_buf[0..out_len]);
}
