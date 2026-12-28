// This file is part of the kwatcher project.
//
// Copyright (C) 2025-2026 Borislav Atanasov
//
// This program is free software: you can redistribute it and/or modify it
// under the terms of the GNU General Public License as published by the Free
// Software Foundation, version 3 of the License only.
//
// This program is distributed in the hope that it will be useful, but WITHOUT
// ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
// FITNESS FOR A PARTICULAR PURPOSE. See the GNU General Public License for
// more details.
//
// You should have received a copy of the GNU General Public License along
// with this program. If not, see <https://www.gnu.org/licenses/>.

//! The `kwev` CLI — argv plumbing over `kwev.tools`: parse flags, build a
//! `tools.Ctx`, call the library, render results to stdout and collected
//! diagnostics to stderr.

const std = @import("std");
const builtin = @import("builtin");

const core = @import("kw-core");
const kwev = @import("kw-kwev");
const tools = kwev.tools;
const render = tools.render;

pub fn main(init: std.process.Init) void {
    // `init.gpa` is leak-checked in Debug; `init.io` is the default threaded
    // Io the fan-out helpers and every file operation go through.
    juicyMain(init.gpa, init.io, init.minimal.args, init.environ_map) catch |e| {
        // usage() already printed its own diagnostic.
        if (e != error.BadArguments) std.log.err("Application error: {}", .{e});
        std.process.exit(1);
    };
}

const Cmd = enum {
    dump,
    inspect,
    consolidate,
    train,
    graph,
    query,
    keygen,
    encrypt,
    decrypt,
};

const commands = std.StaticStringMap(Cmd).initComptime(&.{
    .{ "dump", .dump },
    .{ "inspect", .inspect },
    .{ "consolidate", .consolidate },
    .{ "train", .train },
    .{ "graph", .graph },
    .{ "query", .query },
    .{ "keygen", .keygen },
    .{ "encrypt", .encrypt },
    .{ "decrypt", .decrypt },
});

pub fn juicyMain(allocator: std.mem.Allocator, io: std.Io, process_args: std.process.Args, environ: *const std.process.Environ.Map) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    // `iterate()` is POSIX-only; the allocating form works on Windows too.
    var arg_it = try process_args.iterateAllocator(arena.allocator());
    defer arg_it.deinit();

    var stdout_buffer: [64 * 1024]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buffer);
    const stdout = &stdout_writer.interface;
    defer stdout.flush() catch {};

    var stderr_buffer: [1024]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writer(io, &stderr_buffer);
    const stderr = &stderr_writer.interface;
    defer stderr.flush() catch {};

    _ = arg_it.skip();

    const command = arg_it.next() orelse return usage(stderr);
    const cmd = commands.get(command) orelse return usage(stderr);
    if (cmd == .keygen) {
        const key = try kwev.crypt.Key.generate(io);
        return stdout.print("{s}\n", .{&key.toText()});
    }
    const file = arg_it.next() orelse return usage(stderr);

    var diag = tools.Diagnostics.init(arena.allocator());
    const ctx = tools.Ctx{
        .arena = arena.allocator(),
        // The tools' pool workers allocate from `gpa`, so it must be the
        // thread-safe root allocator, never the arena.
        .gpa = allocator,
        .io = io,
        .dir = .cwd(),
        .diag = &diag,
    };
    const args = try collectArgs(ctx.arena, &arg_it, file);

    // Render collected diagnostics even when the command fails — that is
    // where the human-readable detail for the returned error lives.
    const result: anyerror!void = switch (cmd) {
        .dump => cmdDump(ctx, stdout, args),
        .inspect => cmdInspect(ctx, stdout, args),
        .consolidate => cmdConsolidate(ctx, stdout, stderr, args),
        .train => cmdTrain(ctx, stdout, stderr, args),
        .graph => cmdGraph(ctx, stdout, stderr, args),
        .query => cmdQuery(ctx, stdout, stderr, args),
        .encrypt => cmdEncrypt(ctx, stdout, stderr, environ, args),
        .decrypt => cmdDecrypt(ctx, stdout, stderr, environ, args),
        .keygen => unreachable,
    };
    render.diagnostics(stderr, &diag) catch {};
    return result;
}

fn collectArgs(
    allocator: std.mem.Allocator,
    arg_it: *std.process.Args.Iterator,
    first: []const u8,
) ![]const []const u8 {
    var args = std.ArrayList([]const u8).empty;
    try args.append(allocator, first);
    while (arg_it.next()) |arg| {
        try args.append(allocator, arg);
    }
    return args.items;
}

/// "--name=value" -> "value"; null if `arg` is anything else.
fn flagValue(arg: []const u8, comptime flag: []const u8) ?[]const u8 {
    const prefix = flag ++ "=";
    if (std.mem.startsWith(u8, arg, prefix)) return arg[prefix.len..];
    return null;
}

fn cmdDump(ctx: tools.Ctx, stdout: *std.Io.Writer, args: []const []const u8) !void {
    const result = try tools.dump.run(ctx.arena, ctx.io, ctx.dir, args[0]);
    try render.dump(stdout, result);
}

fn cmdInspect(ctx: tools.Ctx, stdout: *std.Io.Writer, args: []const []const u8) !void {
    const insp = try tools.inspection.inspect(ctx, args[0]);
    try render.inspection(stdout, &insp, args[0]);
}

fn cmdConsolidate(ctx: tools.Ctx, stdout: *std.Io.Writer, stderr: *std.Io.Writer, args: []const []const u8) !void {
    var opts = tools.consolidate.Options{};
    var inputs = std.ArrayList([]const u8).empty;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--compress")) {
            opts.compression = .zstd;
        } else if (flagValue(arg, "--compress")) |mode| {
            opts.compression = std.meta.stringToEnum(kwev.structures.CompressionType, mode) orelse
                return usage(stderr);
        } else if (flagValue(arg, "--dict")) |path| {
            opts.dict_path = path;
        } else {
            try inputs.append(ctx.arena, arg);
        }
    }
    // A dictionary is only meaningful for a compressed archive; an explicit
    // --compress=none contradiction is the library's error to report.
    if (opts.dict_path != null and opts.compression == null) opts.compression = .zstd;
    if (inputs.items.len < 2) return usage(stderr);
    const result = try tools.consolidate.run(ctx, inputs.items[0], inputs.items[1..], opts);
    try render.consolidateSummary(stdout, inputs.items[0], result, opts);
}

fn cmdTrain(ctx: tools.Ctx, stdout: *std.Io.Writer, stderr: *std.Io.Writer, args: []const []const u8) !void {
    var opts = tools.train.Options{};
    var inputs = std.ArrayList([]const u8).empty;
    for (args) |arg| {
        if (flagValue(arg, "--dict-id")) |v| {
            opts.dict_id = try std.fmt.parseInt(u16, v, 10);
        } else if (flagValue(arg, "--dict-version")) |v| {
            opts.dict_version = try std.fmt.parseInt(u16, v, 10);
        } else if (flagValue(arg, "--max-size")) |v| {
            opts.max_size = try std.fmt.parseInt(usize, v, 10);
        } else {
            try inputs.append(ctx.arena, arg);
        }
    }
    if (inputs.items.len < 2) return usage(stderr);
    const result = try tools.train.run(ctx, inputs.items[0], inputs.items[1..], opts);
    try render.trainSummary(stdout, inputs.items[0], result, opts);
}

fn cmdGraph(ctx: tools.Ctx, stdout: *std.Io.Writer, stderr: *std.Io.Writer, args: []const []const u8) !void {
    if (args.len < 2) return usage(stderr);
    const output = args[0];
    const result = try tools.graph.run(ctx, args[1..]);
    try tools.archive.writeAtomic(ctx.arena, ctx.io, ctx.dir, output, result.dot);
    try render.graphSummary(stdout, output, result);
}

fn cmdQuery(ctx: tools.Ctx, stdout: *std.Io.Writer, stderr: *std.Io.Writer, args: []const []const u8) !void {
    var output: ?[]const u8 = null;
    var rest = std.ArrayList([]const u8).empty;
    for (args) |arg| {
        if (flagValue(arg, "--out")) |path| {
            output = path;
        } else {
            try rest.append(ctx.arena, arg);
        }
    }
    // <correlation-id> plus at least one input.
    if (rest.items.len < 2) return usage(stderr);
    const target = core.correlation.CorrelationID.parse(rest.items[0]) orelse {
        try stderr.print(
            "query: '{s}' is not a correlation id (expected 64 hex characters)\n",
            .{rest.items[0]},
        );
        return error.BadArguments;
    };

    const result = try tools.query.run(ctx, target, rest.items[1..]);
    if (result.matches.len == 0) {
        try render.queryListing(stdout, result);
        return;
    }
    if (output) |out| {
        const size = try tools.query.writeArchive(ctx, &result, out);
        try render.queryWriteSummary(stdout, out, result, size);
    } else {
        try render.queryListing(stdout, result);
    }
}

/// `--key=<file>` or `--key-env=<variable>`; null for any other argument.
/// The key itself is never an argument, where other users could read it.
fn keyFlag(ctx: tools.Ctx, stderr: *std.Io.Writer, environ: *const std.process.Environ.Map, arg: []const u8) !?kwev.crypt.Key {
    const text = if (flagValue(arg, "--key")) |path|
        try ctx.dir.readFileAlloc(ctx.io, path, ctx.arena, .limited(4096))
    else if (flagValue(arg, "--key-env")) |name|
        environ.get(name) orelse {
            try stderr.print("{s} is not set\n", .{name});
            return error.BadArguments;
        }
    else
        return null;
    return kwev.crypt.Key.parse(text) catch {
        try stderr.writeAll("not a payload key (expected the output of `kwev keygen`)\n");
        return error.BadArguments;
    };
}

fn cmdEncrypt(ctx: tools.Ctx, stdout: *std.Io.Writer, stderr: *std.Io.Writer, environ: *const std.process.Environ.Map, args: []const []const u8) !void {
    var key: ?kwev.crypt.Key = null;
    var inputs = std.ArrayList([]const u8).empty;
    for (args) |arg| {
        if (try keyFlag(ctx, stderr, environ, arg)) |k| key = k else try inputs.append(ctx.arena, arg);
    }
    if (key == null or inputs.items.len == 0) return usage(stderr);
    for (try tools.archive.collectInputs(ctx.arena, ctx.io, ctx.dir, inputs.items, ctx.diag)) |path| {
        if (std.mem.endsWith(u8, path, ".part")) {
            try ctx.diag.warn("{s}: unfinished file skipped", .{path});
            continue;
        }
        // One file at a time, and its memory with it.
        var arena = std.heap.ArenaAllocator.init(ctx.gpa);
        defer arena.deinit();
        var one = ctx;
        one.arena = arena.allocator();
        switch (try tools.encrypt.inPlace(one, &key.?, path)) {
            .unchanged => try stdout.print("{s}: nothing to encrypt\n", .{path}),
            .encrypted => |r| try stdout.print("{s}: {d} record(s), {d} -> {d} bytes\n", .{
                path, r.records, r.bytes_before, r.bytes_after,
            }),
        }
        try stdout.flush();
    }
}

fn cmdDecrypt(ctx: tools.Ctx, stdout: *std.Io.Writer, stderr: *std.Io.Writer, environ: *const std.process.Environ.Map, args: []const []const u8) !void {
    var keys = std.ArrayList(kwev.crypt.Key).empty;
    var rest = std.ArrayList([]const u8).empty;
    for (args) |arg| {
        if (try keyFlag(ctx, stderr, environ, arg)) |k| try keys.append(ctx.arena, k) else try rest.append(ctx.arena, arg);
    }
    if (keys.items.len == 0 or rest.items.len < 2) return usage(stderr);
    const opts = tools.consolidate.Options{ .compression = .zstd, .open = keys.items };
    const result = try tools.consolidate.run(ctx, rest.items[0], rest.items[1..], opts);
    try render.consolidateSummary(stdout, rest.items[0], result, opts);
}

fn usage(stderr: *std.Io.Writer) error{BadArguments} {
    stderr.print(
        \\Usage: kwev <dump|inspect> <filepath>
        \\       kwev consolidate [--compress[=zstd|none]] [--dict=<dict.kwev>] <output> <input...>
        \\       kwev train [--dict-id=N] [--dict-version=N] [--max-size=N] <output.kwev> <input...>
        \\       kwev graph <output.dot> <input...>
        \\       kwev query [--out=<file.kwev>] <correlation-id> <input...>
        \\       kwev keygen
        \\       kwev encrypt --key=<file>|--key-env=<NAME> <file|dir...>      (in place)
        \\       kwev decrypt --key=<file>|--key-env=<NAME> [--key...] <output> <input...>
        \\
    , .{}) catch {};
    return error.BadArguments;
}
