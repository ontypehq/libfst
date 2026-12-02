const std = @import("std");
const libfst = @import("libfst");

const W = libfst.TropicalWeight;
const FrozenFst = libfst.Fst(W);
const TransduceIndex = libfst.TransduceIndex(W);
const epsilon = libfst.epsilon;

const CliError = error{
    InvalidArguments,
};

const Command = union(enum) {
    convert: struct {
        input: []const u8,
        output: []const u8,
    },
    verify: struct {
        file: []const u8,
    },
};

fn printUsage() void {
    std.debug.print(
        \\Usage:
        \\  att2lfst --input <att.txt> --output <libfst.fst>
        \\  att2lfst --verify <libfst.fst>
        \\
    , .{});
}

fn parseArgs(args: []const [:0]const u8) !Command {
    if (args.len == 3 and std.mem.eql(u8, args[1], "--verify")) {
        return .{ .verify = .{ .file = args[2] } };
    }
    if (args.len == 5 and
        std.mem.eql(u8, args[1], "--input") and
        std.mem.eql(u8, args[3], "--output"))
    {
        return .{ .convert = .{
            .input = args[2],
            .output = args[4],
        } };
    }
    return CliError.InvalidArguments;
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    const cmd = parseArgs(args) catch {
        printUsage();
        return CliError.InvalidArguments;
    };

    switch (cmd) {
        .verify => |v| {
            var frozen = try libfst.io_binary.readBinary(W, allocator, io, v.file);
            defer frozen.deinit();

            const t0 = std.Io.Clock.now(.awake, io);
            var index = try TransduceIndex.build(allocator, &frozen);
            defer index.deinit();
            const index_ns = t0.untilNow(io, .awake).toNanoseconds();
            const index_ms = @as(f64, @floatFromInt(index_ns)) / 1_000_000.0;

            std.debug.print(
                "Verified {s} (states={d}, arcs={d}, has_neg={}, has_eps={}, byte_alpha={}, eps_cycles={}, index_ms={d:.3})\n",
                .{
                    v.file,
                    frozen.numStates(),
                    frozen.totalArcs(),
                    frozen.hasNegativeWeights(),
                    frozen.hasInputEpsilons(),
                    frozen.isByteAlphabet(),
                    index.eps_has_cycles,
                    index_ms,
                },
            );
        },
        .convert => |c| {
            const input_data = try std.Io.Dir.cwd().readFileAlloc(
                io,
                c.input,
                allocator,
                .limited(256 * 1024 * 1024),
            );
            defer allocator.free(input_data);

            var mutable = try libfst.io_text.readText(W, allocator, input_data);
            defer mutable.deinit();

            // OpenFst byte-tokenized ATT uses labels in [0..255] with 0 as epsilon.
            // libfst's string helpers and rewrite ops reserve 0 for epsilon and use
            // byte+1 for concrete byte labels. Normalize imported arcs here so converted
            // assets are interoperable with `fst_compile_string` / `fst_print_string`.
            for (0..mutable.numStates()) |sid| {
                const state: u32 = @intCast(sid);
                for (mutable.arcsMut(state)) |*arc| {
                    if (arc.ilabel != epsilon) arc.ilabel += 1;
                    if (arc.olabel != epsilon) arc.olabel += 1;
                }
            }

            var frozen = try FrozenFst.fromMutable(allocator, &mutable);
            defer frozen.deinit();

            try libfst.io_binary.writeBinary(W, &frozen, io, c.output);

            std.debug.print(
                "Converted {s} -> {s} (states={d}, arcs={d})\n",
                .{ c.input, c.output, frozen.numStates(), frozen.totalArcs() },
            );
        },
    }
}
