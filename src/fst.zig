const std = @import("std");
const builtin = @import("builtin");
const arc_mod = @import("arc.zig");
const weight_mod = @import("weight.zig");
const mutable_fst_mod = @import("mutable-fst.zig");

comptime {
    if (builtin.target.cpu.arch.endian() != .little) {
        @compileError("libfst binary v2 SoA format assumes a little-endian host");
    }
}

const Label = arc_mod.Label;
const StateId = arc_mod.StateId;
const epsilon = arc_mod.epsilon;
const no_state = arc_mod.no_state;
const Allocator = std.mem.Allocator;

/// Magic byte sequence for FST binary format: "FST!"
pub const MAGIC_BYTES: [4]u8 = .{ 'F', 'S', 'T', '!' };
pub const FORMAT_VERSION: u16 = 2;

pub const HeaderFlags = packed struct(u8) {
    has_negative_weights: bool = false,
    has_input_epsilons: bool = false,
    has_eps_cycles: bool = false,
    is_byte_alphabet: bool = false,
    _reserved: u4 = 0,
};

/// File header for the frozen FST v2 SoA binary format (32 bytes, 8-byte aligned).
pub const Header = extern struct {
    magic: [4]u8,
    version: u16,
    weight_type: u8,
    flags: HeaderFlags,
    num_states: u32,
    num_arcs: u32,
    start_state: u32,
    _reserved0: u32 = 0,
    _reserved1: u64 = 0,
};

comptime {
    std.debug.assert(@sizeOf(Header) == 32);
    std.debug.assert(@alignOf(Header) == 8);
}

pub const SectionLayout = struct {
    offsets_off: usize,
    finals_off: usize,
    ilabels_off: usize,
    olabels_off: usize,
    nextstates_off: usize,
    weights_off: usize,
    total_size: usize,
};

pub const VerifiedProps = struct {
    has_negative_weights: bool,
    has_input_epsilons: bool,
    is_byte_alphabet: bool,
};

pub const ArcRange = struct {
    start: usize,
    end: usize,
};

/// Weight type discriminator for serialization.
pub fn weightTypeId(comptime W: type) u8 {
    if (W == weight_mod.TropicalWeight) return 0;
    if (W == weight_mod.LogWeight) return 1;
    @compileError("unsupported weight type");
}

fn alignForwardU64(val: u64, comptime alignment: u64) error{InvalidFormat}!u64 {
    const rem = val & (alignment - 1);
    if (rem == 0) return val;
    return std.math.add(u64, val, alignment - rem) catch return error.InvalidFormat;
}

fn computeSectionLayout(num_states: u32, num_arcs: u32) error{InvalidFormat}!SectionLayout {
    const hdr_size: u64 = @sizeOf(Header);
    const offsets_off = hdr_size;
    const offsets_len = std.math.mul(u64, @as(u64, num_states) + 1, @sizeOf(u32)) catch return error.InvalidFormat;
    const finals_off = try alignForwardU64(
        std.math.add(u64, offsets_off, offsets_len) catch return error.InvalidFormat,
        8,
    );
    const finals_len = std.math.mul(u64, num_states, @sizeOf(f64)) catch return error.InvalidFormat;
    const ilabels_off = try alignForwardU64(
        std.math.add(u64, finals_off, finals_len) catch return error.InvalidFormat,
        8,
    );
    const u32_arcs_len = std.math.mul(u64, num_arcs, @sizeOf(u32)) catch return error.InvalidFormat;
    const olabels_off = try alignForwardU64(
        std.math.add(u64, ilabels_off, u32_arcs_len) catch return error.InvalidFormat,
        8,
    );
    const nextstates_off = try alignForwardU64(
        std.math.add(u64, olabels_off, u32_arcs_len) catch return error.InvalidFormat,
        8,
    );
    const weights_off = try alignForwardU64(
        std.math.add(u64, nextstates_off, u32_arcs_len) catch return error.InvalidFormat,
        8,
    );
    const weights_len = std.math.mul(u64, num_arcs, @sizeOf(f64)) catch return error.InvalidFormat;
    const total_u64 = std.math.add(u64, weights_off, weights_len) catch return error.InvalidFormat;

    return .{
        .offsets_off = std.math.cast(usize, offsets_off) orelse return error.InvalidFormat,
        .finals_off = std.math.cast(usize, finals_off) orelse return error.InvalidFormat,
        .ilabels_off = std.math.cast(usize, ilabels_off) orelse return error.InvalidFormat,
        .olabels_off = std.math.cast(usize, olabels_off) orelse return error.InvalidFormat,
        .nextstates_off = std.math.cast(usize, nextstates_off) orelse return error.InvalidFormat,
        .weights_off = std.math.cast(usize, weights_off) orelse return error.InvalidFormat,
        .total_size = std.math.cast(usize, total_u64) orelse return error.InvalidFormat,
    };
}

/// Frozen, immutable FST with Structure-of-Arrays CSR memory layout.
/// Thread-safe for concurrent reads.
pub fn Fst(comptime W: type) type {
    const A = arc_mod.Arc(W);

    return struct {
        bytes: []align(8) const u8,
        source: Source,
        allocator: ?Allocator,
        layout: SectionLayout,
        props: VerifiedProps,

        const Self = @This();

        pub const Source = enum {
            owned,
            borrowed,
        };

        pub fn header(self: *const Self) *const Header {
            return @ptrCast(@alignCast(self.bytes.ptr));
        }

        pub fn stateOffsets(self: *const Self) []const u32 {
            const h = self.header();
            const ptr: [*]const u32 = @ptrCast(@alignCast(self.bytes.ptr + self.layout.offsets_off));
            return ptr[0 .. @as(usize, h.num_states) + 1];
        }

        pub fn finalWeights(self: *const Self) []const f64 {
            const h = self.header();
            const ptr: [*]const f64 = @ptrCast(@alignCast(self.bytes.ptr + self.layout.finals_off));
            return ptr[0..h.num_states];
        }

        pub fn ilabels(self: *const Self) []const u32 {
            const h = self.header();
            const ptr: [*]const u32 = @ptrCast(@alignCast(self.bytes.ptr + self.layout.ilabels_off));
            return ptr[0..h.num_arcs];
        }

        pub fn olabels(self: *const Self) []const u32 {
            const h = self.header();
            const ptr: [*]const u32 = @ptrCast(@alignCast(self.bytes.ptr + self.layout.olabels_off));
            return ptr[0..h.num_arcs];
        }

        pub fn nextstates(self: *const Self) []const u32 {
            const h = self.header();
            const ptr: [*]const u32 = @ptrCast(@alignCast(self.bytes.ptr + self.layout.nextstates_off));
            return ptr[0..h.num_arcs];
        }

        pub fn weights(self: *const Self) []const f64 {
            const h = self.header();
            const ptr: [*]const f64 = @ptrCast(@alignCast(self.bytes.ptr + self.layout.weights_off));
            return ptr[0..h.num_arcs];
        }

        // ── Query ──

        pub inline fn start(self: *const Self) StateId {
            return self.header().start_state;
        }

        pub inline fn numStates(self: *const Self) u32 {
            return self.header().num_states;
        }

        pub inline fn totalArcs(self: *const Self) u32 {
            return self.header().num_arcs;
        }

        pub inline fn numArcs(self: *const Self, s: StateId) u32 {
            const offs = self.stateOffsets();
            return offs[@as(usize, s) + 1] - offs[s];
        }

        pub inline fn finalWeight(self: *const Self, s: StateId) W {
            return W.init(self.finalWeights()[s]);
        }

        pub inline fn isFinal(self: *const Self, s: StateId) bool {
            return !self.finalWeight(s).isZero();
        }

        pub inline fn hasNegativeWeights(self: *const Self) bool {
            return self.props.has_negative_weights;
        }

        pub inline fn hasInputEpsilons(self: *const Self) bool {
            return self.props.has_input_epsilons;
        }

        pub inline fn isByteAlphabet(self: *const Self) bool {
            return self.props.is_byte_alphabet;
        }

        pub inline fn stateArcRange(self: *const Self, s: StateId) ArcRange {
            const offs = self.stateOffsets();
            return .{
                .start = offs[s],
                .end = offs[@as(usize, s) + 1],
            };
        }

        pub inline fn ilabelsSlice(self: *const Self, s: StateId) []const u32 {
            const r = self.stateArcRange(s);
            return self.ilabels()[r.start..r.end];
        }

        pub inline fn olabelsSlice(self: *const Self, s: StateId) []const u32 {
            const r = self.stateArcRange(s);
            return self.olabels()[r.start..r.end];
        }

        pub inline fn nextstatesSlice(self: *const Self, s: StateId) []const u32 {
            const r = self.stateArcRange(s);
            return self.nextstates()[r.start..r.end];
        }

        pub inline fn weightsSlice(self: *const Self, s: StateId) []const f64 {
            const r = self.stateArcRange(s);
            return self.weights()[r.start..r.end];
        }

        pub inline fn arcAt(self: *const Self, idx: usize) A {
            return A.init(
                self.ilabels()[idx],
                self.olabels()[idx],
                W.init(self.weights()[idx]),
                self.nextstates()[idx],
            );
        }

        /// Return global arc index range [start, end) for all arcs from state `s`
        /// whose input label equals `ilabel`.
        pub fn arcRangeByIlabel(self: *const Self, s: StateId, ilabel: Label) ArcRange {
            const base = self.stateOffsets()[s];
            const end_all = self.stateOffsets()[@as(usize, s) + 1];
            const state_ils = self.ilabels()[base..end_all];
            const len = state_ils.len;
            if (len == 0) return .{ .start = base, .end = base };

            // O(1) epsilon skip: arcs are sorted by ilabel ascending, so epsilon (0)
            // can only occupy a contiguous prefix starting at index 0.
            if (ilabel == epsilon) {
                if (state_ils[0] != epsilon) return .{ .start = base, .end = base };
                var k: usize = 1;
                while (k < len and state_ils[k] == epsilon) : (k += 1) {}
                return .{ .start = base, .end = base + k };
            }

            if (len <= 16) {
                var i: usize = 0;
                while (i < len and state_ils[i] < ilabel) : (i += 1) {}
                const start_rel = i;
                while (i < len and state_ils[i] == ilabel) : (i += 1) {}
                return .{ .start = base + start_rel, .end = base + i };
            }

            var lo: usize = 0;
            var hi: usize = len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (state_ils[mid] < ilabel) {
                    lo = mid + 1;
                } else {
                    hi = mid;
                }
            }
            const start_rel = lo;
            if (start_rel == len or state_ils[start_rel] != ilabel) {
                return .{ .start = base + start_rel, .end = base + start_rel };
            }

            // Scan short runs linearly; fall back to upper-bound binary search for wide runs.
            var run_end = start_rel + 1;
            const linear_limit = @min(len, start_rel + 9);
            while (run_end < linear_limit and state_ils[run_end] == ilabel) : (run_end += 1) {}
            if (run_end == linear_limit and run_end < len and state_ils[run_end] == ilabel) {
                lo = run_end;
                hi = len;
                while (lo < hi) {
                    const mid = lo + (hi - lo) / 2;
                    if (state_ils[mid] <= ilabel) {
                        lo = mid + 1;
                    } else {
                        hi = mid;
                    }
                }
                run_end = lo;
            }
            return .{ .start = base + start_rel, .end = base + run_end };
        }

        /// Binary search for an arc with the given ilabel from state `s`.
        pub fn findArc(self: *const Self, s: StateId, ilabel: Label) ?A {
            const r = self.arcRangeByIlabel(s, ilabel);
            if (r.start == r.end) return null;
            return self.arcAt(r.start);
        }

        // ── Lifecycle ──

        /// Freeze a MutableFst into an immutable Fst with SoA CSR layout.
        /// Does not mutate `mutable`.
        pub fn fromMutable(allocator: Allocator, mutable: *const mutable_fst_mod.MutableFst(W)) !Self {
            const num_states_usize = mutable.numStates();
            const num_states = std.math.cast(u32, num_states_usize) orelse return error.InvalidFormat;

            const start_s = mutable.start();
            if (num_states == 0) {
                if (start_s != no_state) return error.InvalidFormat;
            } else {
                if (start_s != no_state and start_s >= num_states) return error.InvalidFormat;
            }

            var total_arcs_u64: u64 = 0;
            for (0..num_states_usize) |i| {
                const s: StateId = @intCast(i);
                const fw = mutable.finalWeight(s);
                if (!fw.isValid()) return error.InvalidFormat;
                const arcs = mutable.arcs(s);
                for (arcs) |a| {
                    if (a.nextstate >= num_states) return error.InvalidFormat;
                    if (!a.weight.isValid()) return error.InvalidFormat;
                }
                total_arcs_u64 = std.math.add(u64, total_arcs_u64, arcs.len) catch return error.InvalidFormat;
            }
            const total_arcs = std.math.cast(u32, total_arcs_u64) orelse return error.InvalidFormat;

            const layout = try computeSectionLayout(num_states, total_arcs);
            const bytes = try allocator.alignedAlloc(u8, .@"8", layout.total_size);
            errdefer allocator.free(bytes);
            @memset(bytes, 0);

            const offs_ptr: [*]u32 = @ptrCast(@alignCast(bytes.ptr + layout.offsets_off));
            const finals_ptr: [*]f64 = @ptrCast(@alignCast(bytes.ptr + layout.finals_off));
            const il_ptr: [*]u32 = @ptrCast(@alignCast(bytes.ptr + layout.ilabels_off));
            const ol_ptr: [*]u32 = @ptrCast(@alignCast(bytes.ptr + layout.olabels_off));
            const ns_ptr: [*]u32 = @ptrCast(@alignCast(bytes.ptr + layout.nextstates_off));
            const w_ptr: [*]f64 = @ptrCast(@alignCast(bytes.ptr + layout.weights_off));

            var scratch_arcs: std.ArrayList(A) = .empty;
            defer scratch_arcs.deinit(allocator);

            var has_neg = false;
            var has_input_eps = false;
            var is_byte_alpha = true;

            var ai: u32 = 0;
            for (0..num_states_usize) |i| {
                const s: StateId = @intCast(i);
                offs_ptr[i] = ai;

                const fw = mutable.finalWeight(s).canonicalize();
                finals_ptr[i] = fw.value;
                if (!fw.isZero() and fw.value < 0.0) has_neg = true;

                const src_arcs = mutable.arcs(s);
                scratch_arcs.clearRetainingCapacity();
                try scratch_arcs.appendSlice(allocator, src_arcs);
                std.mem.sort(A, scratch_arcs.items, {}, A.compareByIlabel);

                for (scratch_arcs.items) |a| {
                    const w = a.weight.canonicalize();
                    if (!w.isZero() and w.value < 0.0) has_neg = true;
                    if (a.ilabel == epsilon and !w.isZero()) has_input_eps = true;
                    if (a.ilabel > 256 or a.olabel > 256) is_byte_alpha = false;

                    il_ptr[ai] = a.ilabel;
                    ol_ptr[ai] = a.olabel;
                    ns_ptr[ai] = a.nextstate;
                    w_ptr[ai] = w.value;
                    ai += 1;
                }
            }
            offs_ptr[num_states] = ai;

            const has_eps_cycles = if (has_input_eps)
                try detectInputEpsCycles(num_states, offs_ptr[0 .. @as(usize, num_states) + 1], il_ptr[0..total_arcs], ns_ptr[0..total_arcs], w_ptr[0..total_arcs], allocator)
            else
                false;

            const hdr: *Header = @ptrCast(@alignCast(bytes.ptr));
            hdr.* = .{
                .magic = MAGIC_BYTES,
                .version = FORMAT_VERSION,
                .weight_type = weightTypeId(W),
                .flags = .{
                    .has_negative_weights = has_neg,
                    .has_input_epsilons = has_input_eps,
                    .has_eps_cycles = has_eps_cycles,
                    .is_byte_alphabet = is_byte_alpha,
                },
                .num_states = num_states,
                .num_arcs = total_arcs,
                .start_state = start_s,
            };

            return .{
                .bytes = bytes,
                .source = .owned,
                .allocator = allocator,
                .layout = layout,
                .props = .{
                    .has_negative_weights = has_neg,
                    .has_input_epsilons = has_input_eps,
                    .is_byte_alphabet = is_byte_alpha,
                },
            };
        }

        fn validatePrefixBeforeFullHeader(raw_bytes: []const u8) !void {
            if (raw_bytes.len >= 4 and !std.mem.eql(u8, raw_bytes[0..4], &MAGIC_BYTES)) {
                return error.InvalidMagic;
            }
            if (raw_bytes.len >= 6) {
                const ver = std.mem.readInt(u16, raw_bytes[4..6], .little);
                if (ver != FORMAT_VERSION) return error.UnsupportedVersion;
            }
            if (raw_bytes.len < @sizeOf(Header)) return error.InvalidFormat;
        }

        /// Copy raw (possibly unaligned) serialized bytes into an 8-byte aligned owned Fst.
        pub fn fromBytes(allocator: Allocator, raw_bytes: []const u8) !Self {
            try validatePrefixBeforeFullHeader(raw_bytes);
            var hdr: Header = undefined;
            @memcpy(std.mem.asBytes(&hdr), raw_bytes[0..@sizeOf(Header)]);
            const layout = try validateHeaderAndLayout(&hdr, raw_bytes.len);

            const owned = try allocator.alignedAlloc(u8, .@"8", layout.total_size);
            errdefer allocator.free(owned);
            @memcpy(owned, raw_bytes);

            const props = try validatePayload(owned, &hdr, layout);
            return .{
                .bytes = owned,
                .source = .owned,
                .allocator = allocator,
                .layout = layout,
                .props = props,
            };
        }

        /// Validate an already-owned, 8-byte aligned buffer and take ownership on success.
        /// On error, caller retains ownership of `bytes`.
        pub fn fromBytesOwned(allocator: Allocator, bytes: []align(8) const u8) !Self {
            var fst = try fromBytesBorrowed(bytes);
            fst.source = .owned;
            fst.allocator = allocator;
            return fst;
        }

        /// Validate and wrap a caller-owned 8-byte aligned buffer without copying.
        pub fn fromBytesBorrowed(bytes: []align(8) const u8) !Self {
            try validatePrefixBeforeFullHeader(bytes);
            const hdr: *const Header = @ptrCast(@alignCast(bytes.ptr));
            const layout = try validateHeaderAndLayout(hdr, bytes.len);
            const props = try validatePayload(bytes, hdr, layout);
            return .{
                .bytes = bytes,
                .source = .borrowed,
                .allocator = null,
                .layout = layout,
                .props = props,
            };
        }

        pub fn clone(self: *const Self, allocator: Allocator) !Self {
            const copy = try allocator.alignedAlloc(u8, .@"8", self.bytes.len);
            errdefer allocator.free(copy);
            @memcpy(copy, self.bytes);
            return .{
                .bytes = copy,
                .source = .owned,
                .allocator = allocator,
                .layout = self.layout,
                .props = self.props,
            };
        }

        pub fn deinit(self: *Self) void {
            switch (self.source) {
                .owned => {
                    if (self.allocator) |alloc| {
                        alloc.free(self.bytes);
                    }
                },
                .borrowed => {},
            }
        }

        fn validateHeaderAndLayout(hdr: *const Header, total_len: usize) !SectionLayout {
            if (!std.mem.eql(u8, &hdr.magic, &MAGIC_BYTES)) return error.InvalidMagic;
            if (hdr.version != FORMAT_VERSION) return error.UnsupportedVersion;
            if (hdr.weight_type != weightTypeId(W)) return error.WeightTypeMismatch;
            const layout = try computeSectionLayout(hdr.num_states, hdr.num_arcs);
            if (total_len != layout.total_size) return error.InvalidFormat;
            if (hdr.num_states == 0) {
                if (hdr.start_state != no_state) return error.InvalidFormat;
            } else {
                if (hdr.start_state != no_state and hdr.start_state >= hdr.num_states) return error.InvalidFormat;
            }
            return layout;
        }

        fn validatePayload(bytes: []align(8) const u8, hdr: *const Header, layout: SectionLayout) !VerifiedProps {
            const offs: []const u32 = @as([*]const u32, @ptrCast(@alignCast(bytes.ptr + layout.offsets_off)))[0 .. @as(usize, hdr.num_states) + 1];
            const finals: []const f64 = @as([*]const f64, @ptrCast(@alignCast(bytes.ptr + layout.finals_off)))[0..hdr.num_states];
            const ils: []const u32 = @as([*]const u32, @ptrCast(@alignCast(bytes.ptr + layout.ilabels_off)))[0..hdr.num_arcs];
            const ols: []const u32 = @as([*]const u32, @ptrCast(@alignCast(bytes.ptr + layout.olabels_off)))[0..hdr.num_arcs];
            const nss: []const u32 = @as([*]const u32, @ptrCast(@alignCast(bytes.ptr + layout.nextstates_off)))[0..hdr.num_arcs];
            const ws: []const f64 = @as([*]const f64, @ptrCast(@alignCast(bytes.ptr + layout.weights_off)))[0..hdr.num_arcs];

            if (offs[0] != 0) return error.InvalidFormat;
            if (offs[hdr.num_states] != hdr.num_arcs) return error.InvalidFormat;

            var has_neg = false;
            var has_input_eps = false;
            var is_byte_alpha = true;

            for (0..hdr.num_states) |i| {
                const start_off = offs[i];
                const end_off = offs[i + 1];
                if (end_off < start_off or end_off > hdr.num_arcs) return error.InvalidFormat;

                const fw = W.init(finals[i]);
                if (!fw.isValid()) return error.InvalidFormat;
                if (!fw.isZero() and fw.value < 0.0) has_neg = true;

                var last_il: ?Label = null;
                for (start_off..end_off) |ai| {
                    if (nss[ai] >= hdr.num_states) return error.InvalidFormat;
                    const aw = W.init(ws[ai]);
                    if (!aw.isValid()) return error.InvalidFormat;
                    if (!aw.isZero() and aw.value < 0.0) has_neg = true;

                    const il = ils[ai];
                    if (last_il) |prev| {
                        if (il < prev) return error.InvalidFormat;
                    }
                    last_il = il;

                    if (il == epsilon and !aw.isZero()) has_input_eps = true;
                    if (il > 256 or ols[ai] > 256) is_byte_alpha = false;
                }
            }

            return .{
                .has_negative_weights = has_neg,
                .has_input_epsilons = has_input_eps,
                .is_byte_alphabet = is_byte_alpha,
            };
        }

        fn detectInputEpsCycles(
            num_states: u32,
            offs: []const u32,
            ils: []const u32,
            nss: []const u32,
            ws: []const f64,
            allocator: Allocator,
        ) !bool {
            const color = try allocator.alloc(u8, num_states);
            defer allocator.free(color);
            @memset(color, 0);

            const Frame = struct { s: u32, ai: u32, end: u32 };
            var stack: std.ArrayList(Frame) = .empty;
            defer stack.deinit(allocator);

            for (0..num_states) |i| {
                if (color[i] != 0) continue;
                const s0: u32 = @intCast(i);
                const s0_end = offs[i + 1];
                if (offs[i] == s0_end or ils[offs[i]] != epsilon) {
                    color[i] = 2;
                    continue;
                }

                color[i] = 1;
                try stack.append(allocator, .{ .s = s0, .ai = offs[i], .end = s0_end });
                while (stack.items.len > 0) {
                    const top = &stack.items[stack.items.len - 1];
                    if (top.ai < top.end and ils[top.ai] == epsilon) {
                        const idx = top.ai;
                        top.ai += 1;
                        if (W.init(ws[idx]).isZero()) continue;
                        const nxt = nss[idx];
                        if (color[nxt] == 1) return true;
                        if (color[nxt] == 0) {
                            color[nxt] = 1;
                            try stack.append(allocator, .{ .s = nxt, .ai = offs[nxt], .end = offs[@as(usize, nxt) + 1] });
                        }
                    } else {
                        color[top.s] = 2;
                        _ = stack.pop();
                    }
                }
            }
            return false;
        }
    };
}

pub const StdFst = Fst(weight_mod.TropicalWeight);
pub const LogFst = Fst(weight_mod.LogWeight);

// ── Tests ──

test "fst: freeze and query" {
    const W = weight_mod.TropicalWeight;
    const A = arc_mod.Arc(W);
    const allocator = std.testing.allocator;

    var mfst = mutable_fst_mod.MutableFst(W).init(allocator);
    defer mfst.deinit();

    _ = try mfst.addState(); // 0
    _ = try mfst.addState(); // 1
    _ = try mfst.addState(); // 2
    mfst.setStart(0);
    mfst.setFinal(2, W.one);
    try mfst.addArc(0, A.init(1, 2, W.init(0.5), 1));
    try mfst.addArc(1, A.init(3, 4, W.init(1.0), 2));

    const gen_before = mfst.gen();
    var frozen = try Fst(W).fromMutable(allocator, &mfst);
    defer frozen.deinit();
    try std.testing.expectEqual(gen_before, mfst.gen());

    try std.testing.expectEqual(0, frozen.start());
    try std.testing.expectEqual(3, frozen.numStates());
    try std.testing.expect(frozen.isFinal(2));
    try std.testing.expect(!frozen.isFinal(0));
    try std.testing.expectEqual(1, frozen.numArcs(0));
    try std.testing.expectEqual(1, frozen.numArcs(1));
    try std.testing.expectEqual(0, frozen.numArcs(2));
    try std.testing.expect(!frozen.hasNegativeWeights());
    try std.testing.expect(!frozen.hasInputEpsilons());
    try std.testing.expect(frozen.isByteAlphabet());
}

test "fst: findArc and arcRangeByIlabel lookup" {
    const W = weight_mod.TropicalWeight;
    const A = arc_mod.Arc(W);
    const allocator = std.testing.allocator;

    var mfst = mutable_fst_mod.MutableFst(W).init(allocator);
    defer mfst.deinit();

    _ = try mfst.addState();
    _ = try mfst.addState();
    mfst.setStart(0);
    mfst.setFinal(1, W.one);
    try mfst.addArc(0, A.init(15, 150, W.one, 1));
    try mfst.addArc(0, A.init(10, 100, W.one, 1));
    try mfst.addArc(0, A.init(10, 101, W.one, 1));
    try mfst.addArc(0, A.init(5, 50, W.one, 1));

    var frozen = try Fst(W).fromMutable(allocator, &mfst);
    defer frozen.deinit();

    const found = frozen.findArc(0, 10);
    try std.testing.expect(found != null);
    try std.testing.expectEqual(10, found.?.ilabel);

    const not_found = frozen.findArc(0, 7);
    try std.testing.expect(not_found == null);

    const r10 = frozen.arcRangeByIlabel(0, 10);
    try std.testing.expectEqual(@as(usize, 2), r10.end - r10.start);
    try std.testing.expectEqual(@as(Label, 10), frozen.ilabels()[r10.start]);
    try std.testing.expectEqual(@as(Label, 10), frozen.ilabels()[r10.start + 1]);

    const r_eps = frozen.arcRangeByIlabel(0, epsilon);
    try std.testing.expectEqual(r_eps.start, r_eps.end);

    const r_missing = frozen.arcRangeByIlabel(0, 11);
    try std.testing.expectEqual(r_missing.start, r_missing.end);
}

test "fst: fromBytes roundtrip and unaligned copy" {
    const W = weight_mod.TropicalWeight;
    const A = arc_mod.Arc(W);
    const allocator = std.testing.allocator;

    var mfst = mutable_fst_mod.MutableFst(W).init(allocator);
    defer mfst.deinit();

    _ = try mfst.addState();
    _ = try mfst.addState();
    mfst.setStart(0);
    mfst.setFinal(1, W.init(2.5));
    try mfst.addArc(0, A.init(1, 2, W.init(3.0), 1));

    var frozen1 = try Fst(W).fromMutable(allocator, &mfst);
    defer frozen1.deinit();

    var frozen2 = try Fst(W).fromBytesBorrowed(frozen1.bytes);
    try std.testing.expectEqual(frozen1.start(), frozen2.start());
    try std.testing.expectEqual(frozen1.numStates(), frozen2.numStates());
    try std.testing.expectApproxEqAbs(
        frozen1.finalWeight(1).value,
        frozen2.finalWeight(1).value,
        0.001,
    );
    _ = &frozen2;

    // Unaligned input bytes must copy safely into aligned storage
    const unaligned_storage = try allocator.alloc(u8, frozen1.bytes.len + 1);
    defer allocator.free(unaligned_storage);
    @memcpy(unaligned_storage[1..], frozen1.bytes);
    var frozen3 = try Fst(W).fromBytes(allocator, unaligned_storage[1..]);
    defer frozen3.deinit();
    try std.testing.expectEqual(frozen1.numStates(), frozen3.numStates());
    try std.testing.expectEqual(frozen1.totalArcs(), frozen3.totalArcs());
}

fn expectInvalidFrozenBytes(comptime W: type, allocator: Allocator, frozen: *const Fst(W), mutate: anytype) !void {
    const bytes = try allocator.alignedAlloc(u8, .@"8", frozen.bytes.len);
    defer allocator.free(bytes);
    @memcpy(bytes, frozen.bytes);
    mutate(bytes);
    try std.testing.expectError(error.InvalidFormat, Fst(W).fromBytesBorrowed(bytes));
}

test "fst: fromBytes rejects corrupted payloads and flags forgery" {
    const W = weight_mod.TropicalWeight;
    const A = arc_mod.Arc(W);
    const allocator = std.testing.allocator;

    var mfst = mutable_fst_mod.MutableFst(W).init(allocator);
    defer mfst.deinit();
    _ = try mfst.addState();
    _ = try mfst.addState();
    mfst.setStart(0);
    try mfst.addArc(0, A.init(1, 1, W.init(-2.0), 1));
    try mfst.addArc(0, A.init(2, 2, W.one, 1));

    var frozen = try Fst(W).fromMutable(allocator, &mfst);
    defer frozen.deinit();

    // Forged header flags must not be trusted
    {
        const bytes = try allocator.alignedAlloc(u8, .@"8", frozen.bytes.len);
        defer allocator.free(bytes);
        @memcpy(bytes, frozen.bytes);
        const hdr: *Header = @ptrCast(@alignCast(bytes.ptr));
        hdr.flags.has_negative_weights = false;
        var parsed = try Fst(W).fromBytesBorrowed(bytes);
        defer parsed.deinit();
        try std.testing.expect(parsed.hasNegativeWeights());
    }

    // Invalid arc offset range
    try expectInvalidFrozenBytes(W, allocator, &frozen, struct {
        fn mutate(bytes: []align(8) u8) void {
            const offs: [*]u32 = @ptrCast(@alignCast(bytes.ptr + @sizeOf(Header)));
            offs[0] = 3;
        }
    }.mutate);

    // Invalid nextstate
    try expectInvalidFrozenBytes(W, allocator, &frozen, struct {
        fn mutate(bytes: []align(8) u8) void {
            const layout = computeSectionLayout(2, 2) catch unreachable;
            const nss: [*]u32 = @ptrCast(@alignCast(bytes.ptr + layout.nextstates_off));
            nss[0] = 99;
        }
    }.mutate);

    // Unsorted ilabels
    try expectInvalidFrozenBytes(W, allocator, &frozen, struct {
        fn mutate(bytes: []align(8) u8) void {
            const layout = computeSectionLayout(2, 2) catch unreachable;
            const ils: [*]u32 = @ptrCast(@alignCast(bytes.ptr + layout.ilabels_off));
            ils[0] = 2;
            ils[1] = 1;
        }
    }.mutate);

    // v1 version rejected with UnsupportedVersion
    {
        const bytes = try allocator.alignedAlloc(u8, .@"8", frozen.bytes.len);
        defer allocator.free(bytes);
        @memcpy(bytes, frozen.bytes);
        const hdr: *Header = @ptrCast(@alignCast(bytes.ptr));
        hdr.version = 1;
        try std.testing.expectError(error.UnsupportedVersion, Fst(W).fromBytesBorrowed(bytes));
    }
}
