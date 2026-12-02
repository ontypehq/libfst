const std = @import("std");
const arc_mod = @import("arc.zig");
const mutable_fst_mod = @import("mutable-fst.zig");

const Label = arc_mod.Label;
const StateId = arc_mod.StateId;
const no_state = arc_mod.no_state;
const Allocator = std.mem.Allocator;

const StringTape = enum {
    input,
    output,
};

/// Compile a byte string into a linear-chain FST (acceptor).
/// Each byte becomes a label on an arc. Both ilabel and olabel are the same.
pub fn compileString(comptime W: type, allocator: Allocator, input: []const u8) !mutable_fst_mod.MutableFst(W) {
    return compileStringTransducer(W, allocator, input, input);
}

/// Compile a pair of byte strings into a linear-chain transducer.
/// Input string maps to output string. If lengths differ, shorter side
/// is padded with epsilon transitions.
pub fn compileStringTransducer(comptime W: type, allocator: Allocator, input: []const u8, output: []const u8) !mutable_fst_mod.MutableFst(W) {
    const A = arc_mod.Arc(W);
    var fst = mutable_fst_mod.MutableFst(W).init(allocator);
    errdefer fst.deinit();

    const max_len = @max(input.len, output.len);
    if (max_len == 0) {
        // Empty string: single final state
        const s = try fst.addState();
        fst.setStart(s);
        fst.setFinal(s, W.one);
        return fst;
    }

    // Create states: one per character + final
    try fst.addStates(max_len + 1);
    fst.setStart(0);
    fst.setFinal(@intCast(max_len), W.one);

    for (0..max_len) |i| {
        const il: Label = if (i < input.len) @as(Label, input[i]) + 1 else arc_mod.epsilon;
        const ol: Label = if (i < output.len) @as(Label, output[i]) + 1 else arc_mod.epsilon;
        try fst.addArc(@intCast(i), A.init(il, ol, W.one, @intCast(i + 1)));
    }

    return fst;
}

pub const PrintStringError = error{
    OutOfMemory,
    NotLinearPath,
    CyclicPath,
    InvalidByteLabel,
};

/// Extract a string from a linear-chain acceptor FST.
pub fn printString(comptime W: type, allocator: Allocator, fst: *const mutable_fst_mod.MutableFst(W)) PrintStringError![]u8 {
    return printStringFromTape(W, allocator, fst, .input);
}

/// Extract the output tape string from a linear-chain transducer/FST.
pub fn printOutputString(comptime W: type, allocator: Allocator, fst: *const mutable_fst_mod.MutableFst(W)) PrintStringError![]u8 {
    return printStringFromTape(W, allocator, fst, .output);
}

fn printStringFromTape(
    comptime W: type,
    allocator: Allocator,
    fst: *const mutable_fst_mod.MutableFst(W),
    tape: StringTape,
) PrintStringError![]u8 {
    const start_s = fst.start();
    const num_states = fst.numStates();
    if (start_s == no_state or start_s >= num_states) return error.NotLinearPath;

    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);

    var current = start_s;
    var steps: usize = 0;
    while (true) {
        if (fst.isFinal(current) and fst.numArcs(current) == 0) {
            break;
        }
        const state_arcs = fst.arcs(current);
        if (state_arcs.len != 1) return error.NotLinearPath;
        if (steps >= num_states) return error.CyclicPath;
        steps += 1;

        const a = state_arcs[0];
        const label = switch (tape) {
            .input => a.ilabel,
            .output => a.olabel,
        };
        if (label != arc_mod.epsilon) {
            if (label > 256) return error.InvalidByteLabel;
            // Label = byte + 1 (since 0 = epsilon)
            try result.append(allocator, @intCast(label - 1));
        }
        current = a.nextstate;
        if (current == no_state or current >= num_states) return error.NotLinearPath;
    }

    return try result.toOwnedSlice(allocator);
}

// ── Tests ──

test "string: compile and print roundtrip" {
    const W = @import("weight.zig").TropicalWeight;
    const allocator = std.testing.allocator;

    var fst = try compileString(W, allocator, "hello");
    defer fst.deinit();

    try std.testing.expectEqual(6, fst.numStates()); // 5 chars + final
    try std.testing.expectEqual(0, fst.start());
    try std.testing.expect(fst.isFinal(5));

    const s = try printString(W, allocator, &fst);
    defer allocator.free(s);
    try std.testing.expectEqualStrings("hello", s);
}

test "string: empty string" {
    const W = @import("weight.zig").TropicalWeight;
    const allocator = std.testing.allocator;

    var fst = try compileString(W, allocator, "");
    defer fst.deinit();

    try std.testing.expectEqual(1, fst.numStates());
    try std.testing.expect(fst.isFinal(0));

    const s = try printString(W, allocator, &fst);
    defer allocator.free(s);
    try std.testing.expectEqual(0, s.len);
}

test "string: transducer different lengths" {
    const W = @import("weight.zig").TropicalWeight;
    const allocator = std.testing.allocator;

    var fst = try compileStringTransducer(W, allocator, "ab", "xyz");
    defer fst.deinit();

    // max(2, 3) = 3 arcs, 4 states
    try std.testing.expectEqual(4, fst.numStates());
    try std.testing.expect(fst.isFinal(3));

    // First arc: a -> x
    const a0 = fst.arcs(0)[0];
    try std.testing.expectEqual('a' + 1, a0.ilabel);
    try std.testing.expectEqual('x' + 1, a0.olabel);

    // Third arc: eps -> z (input exhausted)
    const a2 = fst.arcs(2)[0];
    try std.testing.expectEqual(arc_mod.epsilon, a2.ilabel);
    try std.testing.expectEqual('z' + 1, a2.olabel);
}

test "string: UTF-8 bytes" {
    const W = @import("weight.zig").TropicalWeight;
    const allocator = std.testing.allocator;

    const input = "中"; // 3 UTF-8 bytes: 0xE4, 0xB8, 0xAD
    var fst = try compileString(W, allocator, input);
    defer fst.deinit();

    try std.testing.expectEqual(4, fst.numStates()); // 3 bytes + final

    const s = try printString(W, allocator, &fst);
    defer allocator.free(s);
    try std.testing.expectEqualStrings(input, s);
}

test "string: print output tape for transducer" {
    const W = @import("weight.zig").TropicalWeight;
    const allocator = std.testing.allocator;

    var fst = try compileStringTransducer(W, allocator, "a", "b");
    defer fst.deinit();

    const in_s = try printString(W, allocator, &fst);
    defer allocator.free(in_s);
    try std.testing.expectEqualStrings("a", in_s);

    const out_s = try printOutputString(W, allocator, &fst);
    defer allocator.free(out_s);
    try std.testing.expectEqualStrings("b", out_s);
}

test "string: detects cycles and invalid byte labels" {
    const W = @import("weight.zig").TropicalWeight;
    const A = arc_mod.Arc(W);
    const allocator = std.testing.allocator;

    var cyclic = mutable_fst_mod.MutableFst(W).init(allocator);
    defer cyclic.deinit();
    _ = try cyclic.addState();
    cyclic.setStart(0);
    try cyclic.addArc(0, A.initEpsilon(W.one, 0));
    try std.testing.expectError(error.CyclicPath, printOutputString(W, allocator, &cyclic));

    var bad_lbl = mutable_fst_mod.MutableFst(W).init(allocator);
    defer bad_lbl.deinit();
    try bad_lbl.addStates(2);
    bad_lbl.setStart(0);
    bad_lbl.setFinal(1, W.one);
    try bad_lbl.addArc(0, A.init(257, 257, W.one, 1));
    try std.testing.expectError(error.InvalidByteLabel, printString(W, allocator, &bad_lbl));
}
