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

//! Builds the harness of test/live-specs and runs its spec where no broker
//! listens, with brokers that fall silent, and with configs that are wrong:
//!
//!   live_test DFL     (in the package's directory)
//!
//! Each run ends in `environment`, exit status 3, before a SUT is started, and
//! soon after the config's `timeout_ms`. Its standard error says why, and has no
//! secret of the config; nothing is left of its temporary files. The first run
//! that reads a config makes the key and says its kid; the next have the same.

const std = @import("std");
const net = std.Io.net;

const package = "test/live-specs";
const spec = "a-user-has-a-refresh-token";
/// Where the config and the key are.
const work = "zig/.zig-cache/live_test";
const config = work ++ "/kwspec.json";
/// The harness's directory for temporary files.
const tmp = work ++ "/tmp";

/// What no output may have.
const secrets = [_][]const u8{ "br0ker-s3cr3t", "cl1ent-s3cr3t" };

const login = "\"credentials\":{\"username\":\"harness\",\"password\":\"br0ker-s3cr3t\"}";
const keycloak = "\"keycloak\":{\"upstream\":\"http://127.0.0.1:1\",\"client_id\":\"kwspec\",\"client_secret\":\"cl1ent-s3cr3t\"}";

const timeout_ms = 2000;
/// How much longer than that a run may take, from its start to its exit.
const grace_ms = 3000;

/// A broker that takes each connection, says `says` and then nothing.
const Broker = struct {
    io: std.Io,
    arena: std.mem.Allocator,
    listener: net.Server,
    says: []const u8,
    taken: std.ArrayList(net.Stream) = .empty,

    /// All that a login waits for: `connection.start`, `.tune` and `.open-ok`.
    const welcome = frame("\x00\x0a\x00\x0a" ++ "\x00\x09" ++ "\x00\x00\x00\x00" ++ "\x00\x00\x00\x05PLAIN" ++ "\x00\x00\x00\x05en_US") ++
        frame("\x00\x0a\x00\x1e" ++ "\x07\xff" ++ "\x00\x02\x00\x00" ++ "\x00\x00") ++
        frame("\x00\x0a\x00\x29" ++ "\x00");

    /// The frame of an AMQP method, on the channel 0.
    fn frame(comptime method: []const u8) []const u8 {
        return "\x01\x00\x00" ++ [_]u8{ 0, 0, 0, method.len } ++ method ++ "\xce";
    }

    fn run(broker: *Broker) void {
        const io = broker.io;
        defer for (broker.taken.items) |conn| conn.close(io);
        while (true) {
            const conn = broker.listener.accept(io) catch return;
            broker.taken.append(broker.arena, conn) catch return conn.close(io);
            var writer = conn.writer(io, &.{});
            writer.interface.writeAll(broker.says) catch {};
        }
    }
};

const Case = struct {
    /// The config; null for none.
    text: ?[]const u8,
    says: []const u8,
    /// It gets as far as the store, and the kid comes after `says`.
    asks: bool = false,
    makes: bool = false,
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const cwd = std.Io.Dir.cwd();
    const args = try init.minimal.args.toSlice(arena);

    const built = try std.process.run(arena, io, .{ .argv = &.{ args[1], "build", "harness" }, .cwd = .{ .path = package } });
    const said = "executable 'harness' (";
    const at = std.mem.find(u8, built.stderr, said);
    if (!built.term.success() or at == null) {
        std.debug.print("live_test: dfl build of {s} fails:\n{s}\n", .{ package, built.stderr });
        return 1;
    }
    const cache = std.mem.cutScalar(u8, built.stderr[at.? + said.len ..], ')').?[0];
    const harness = try arena.print("{s}/{s}/zig-out/bin/harness{s}", .{ package, cache, @import("builtin").target.exeFileExt() });

    try cwd.deleteTree(io, work);
    try cwd.createDirPath(io, tmp);
    try init.environ_map.put("TMPDIR", tmp);

    const any: net.IpAddress = .{ .ip4 = .loopback(0) };
    // One is silent from the start, the other once it has let the client in.
    var brokers: [2]Broker = undefined;
    for (&brokers, [_][]const u8{ "", Broker.welcome }) |*broker, says| broker.* = .{ .io = io, .arena = arena, .listener = try any.listen(io, .{}), .says = says };
    var serving: [brokers.len]std.Io.Future(void) = undefined;
    for (&serving, &brokers) |*task, *broker| task.* = try io.concurrent(Broker.run, .{broker});

    var cases: std.ArrayList(Case) = .empty;
    try cases.appendSlice(arena, &.{
        .{ .text = null, .says = "kw-spec-secret: the harness was given no --secret-config FILE\n" },
        .{ .text = "{\"driver\":{\"amqp\":{\"credentials\":{\"password\":\"br0ker-s3cr3t\"}}}," ++ keycloak ++ "}", .says = "kw-spec-secret: the config " ++ config ++ ": `driver.amqp.credentials.username` is missing\n" },
    });
    // Nothing listens on port 1.
    for ([_]u16{ 1, 1, brokers[0].listener.socket.address.getPort(), brokers[1].listener.socket.address.getPort() }, 0..) |port, i| try cases.append(arena, .{
        .text = try arena.print("{{\"driver\":{{\"amqp\":{{\"server\":{{\"host\":\"127.0.0.1\",\"port\":{d}}},{s}}}}},{s},\"timeout_ms\":{d}}}", .{ port, login, keycloak, timeout_ms }),
        .says = try arena.print("kw-spec-secret: the secret 'kw-secret-test-user' did not come in {d} ms: the broker 127.0.0.1:{d} is not reached, no secret store is there, or none gives it to the kid ", .{ timeout_ms, port }),
        .asks = true,
        .makes = i == 0,
    });

    var failures: usize = 0;
    var kid: []const u8 = "";
    const made = "kw-spec-secret: made the key " ++ work ++ "/kwspec.ed25519; allow-list its kid in the secret store: ";
    for (cases.items, 0..) |case, i| {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{ harness, "--spec", spec, "--seed", "7", "--sut", "no-such-sut" });
        if (case.text) |text| {
            try cwd.writeFile(io, .{ .sub_path = config, .data = text });
            try argv.appendSlice(arena, &.{ "--secret-config", config });
        }
        const began: std.Io.Timestamp = .now(io, .awake);
        const got = try std.process.run(arena, io, .{ .argv = argv.items, .environ_map = init.environ_map });
        const took_ms = began.durationTo(.now(io, .awake)).toMilliseconds();
        var wrong = !std.meta.eql(got.term, .{ .exited = 3 }) or took_ms > timeout_ms + grace_ms;
        for (secrets) |secret| for ([_][]const u8{ got.stdout, got.stderr }) |text| {
            wrong = wrong or std.mem.find(u8, text, secret) != null;
        };
        for ([_][]const u8{ case.says, "environment: the spec '" ++ spec ++ "': live-refresh-token made no value for the live argument rt of its case 1 of 5, seed 7\n" }) |text| {
            wrong = wrong or std.mem.find(u8, got.stderr, text) == null;
        }
        const makes = after(got.stderr, made);
        wrong = wrong or (makes.len > 0) != case.makes;
        if (case.makes) kid = makes;
        if (case.asks) wrong = wrong or kid.len != 64 or !std.mem.eql(u8, after(got.stderr, case.says), kid);
        var dir = try cwd.openDir(io, tmp, .{ .iterate = true });
        defer dir.close(io);
        var left = dir.iterate();
        wrong = wrong or try left.next(io) != null;
        if (!wrong) continue;
        failures += 1;
        std.debug.print("live_test: run {d}: {f} after {d} ms\n{s}{s}\n", .{ i + 1, got.term, took_ms, got.stdout, got.stderr });
    }

    for (&serving, &brokers, 1..) |*task, *broker, i| {
        task.cancel(io);
        broker.listener.deinit(io);
        if (broker.taken.items.len > 0) continue;
        failures += 1;
        std.debug.print("live_test: the broker {d} has seen no harness\n", .{i});
    }
    return @intFromBool(failures > 0);
}

/// What follows `start` in `text`, to the end of the line; nothing without it.
fn after(text: []const u8, start: []const u8) []const u8 {
    const at = std.mem.find(u8, text, start) orelse return "";
    return std.mem.sliceTo(text[at + start.len ..], '\n');
}
