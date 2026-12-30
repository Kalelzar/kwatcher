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

//! The extern of the module kw-spec-secret:host (src/kw-spec-secret/host.dfl).
//! What it says on the standard error has no value of a secret in it: each is
//! registered with kwspec's `redact.zig` as soon as it is there, which also
//! keeps it out of all that the harness writes.

const std = @import("std");
const redact = @import("../kwspec/redact.zig");
const configs = @import("config.zig");
const mint = @import("mint.zig");
const store = @import("store.zig");

/// Thread-safe, as the client of the store needs.
const gpa = std.heap.smp_allocator;

pub fn refreshToken(ctx: anytype, file: ?[]const u8, user: []const u8) error{OutOfMemory}!?[]const u8 {
    const process_environ = std.Io.Threaded.global_single_threaded.environ.process_environ;
    var threaded: std.Io.Threaded = .init(gpa, .{ .environ = process_environ });
    defer threaded.deinit();
    const io = threaded.io();
    var environ = process_environ.createMap(gpa) catch return error.OutOfMemory;
    defer environ.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var stderr = std.Io.File.stderr().writerStreaming(io, &.{});
    const token = try make(arena_state.allocator(), io, &environ, file, user, &stderr.interface) orelse return null;
    return try ctx.allocator.dupe(u8, token);
}

/// The passwords the store gave, by user: it is asked once for each, not for
/// each case of each spec.
var passwords: std.StringHashMapUnmanaged([]const u8) = .empty;

/// The new token, in `arena`; null when there is none, and then `out` has why.
fn make(arena: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, file: ?[]const u8, user: []const u8, out: *std.Io.Writer) error{OutOfMemory}!?[]const u8 {
    const path = file orelse return none(arena, out, "the harness was given no --secret-config FILE", .{});
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20)) catch |err|
        return none(arena, out, "the config {s} cannot be read: {t}", .{ path, err });
    const config = switch (try configs.read(arena, path, text)) {
        .config => |config| config,
        .wrong => |wrong| return none(arena, out, "the config {s}: {s}", .{ path, wrong }),
    };
    const key_path = config.protocols.secret.key_path.?;
    const key = store.Key.at(gpa, io, environ, key_path) catch |err|
        return none(arena, out, "the key {s} cannot be read or made: {t}", .{ key_path, err });
    if (key.made) try say(arena, out, "made the key {s}; allow-list its kid in the secret store: {s}", .{ key_path, &key.kid });

    const password = passwords.get(user) orelse password: {
        const given = store.fetch(gpa, io, environ, config, user) catch |err|
            return none(arena, out, "the client of the secret store failed: {t}", .{err});
        const password = given orelse {
            const server = config.driver.amqp.server;
            return none(arena, out, "the secret '{s}' did not come in {d} ms: the broker {s}:{d} is not reached, no secret store is there, or none gives it to the kid {s}", .{ user, config.timeout_ms, server.host, server.port, &key.kid });
        };
        try redact.add("password", password);
        try passwords.put(gpa, try gpa.dupe(u8, user), password);
        break :password password;
    };
    const minted = mint.refreshToken(gpa, io, arena, config.keycloak, "token", user, password, config.timeout_ms) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return none(arena, out, "no token can be asked for: {t}", .{err}),
    };
    return switch (minted) {
        .token => |token| token,
        .refused => |why| none(arena, out, "{s}", .{why}),
    };
}

fn none(arena: std.mem.Allocator, out: *std.Io.Writer, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!?[]const u8 {
    try say(arena, out, fmt, args);
    return null;
}

fn say(arena: std.mem.Allocator, out: *std.Io.Writer, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
    out.writeAll(try redact.redacted(arena, try arena.print("kw-spec-secret: " ++ fmt ++ "\n", args))) catch {};
}

// ---------------------------------------------------------------------------
// In the tests kw-amqp, kw-cron and the runtime are their test-client builds
// (package.dfl): `Far` plays the broker, the store behind it and the timers.

const testing = std.testing;
const core = @import("kw-core");
const kwatcher = @import("kwatcher");
const amqp = @import("kw-amqp");
const protocol = @import("kw-protocol");
const TestUpstream = @import("../kwspec/forward.zig").TestUpstream;

const crypto = protocol.secret.crypto;
const schema = protocol.secret.schema.Secret;
const CorrelationID = core.correlation.CorrelationID;

const test_user = "kw-secret-test-user";
const test_password = "s3cr3t pass&word=";
const broker_password = "hunter2";

/// The far side of the client's mounts.
const Far = struct {
    /// What the store does with a request, or the broker with a connection.
    does: enum { gives, declines, refuses },
    broker: amqp.Client.Test.TestHarness = undefined,
    control: kwatcher.control.Harness = undefined,
    cron_in: [2]std.Io.File = undefined,
    cron_out: [2]std.Io.File = undefined,
    playing: std.Io.Future(anyerror!void) = undefined,
    ticking: std.Io.Future(anyerror!void) = undefined,
    /// The publishes' routing keys, in order.
    published: std.ArrayList([]const u8) = .empty,
    /// The key that was registered, and its kid.
    public_key: []const u8 = "",
    kid: []const u8 = "",
    /// The queue for the store's answers, and its consumer.
    route: []const u8 = "",
    tag: []const u8 = "",
    asked: usize = 0,
    arena: std.mem.Allocator,

    fn start(far: *Far, environ: *std.process.Environ.Map) !void {
        const io = testing.io;
        const tc = core.test_client;
        try far.broker.init(io, testing.allocator);
        try far.control.init(io, testing.allocator);
        far.cron_in = try tc.testPipe();
        far.cron_out = try tc.testPipe();
        var buf: [64]u8 = undefined;
        try environ.put(tc.control_env, try far.control.fdsValue(&buf));
        try environ.put("KW_TEST_CLIENT_AMQP", try far.broker.fdsValue(&buf));
        try environ.put("KW_TEST_CLIENT_CRON", try tc.fdsValue(&buf, far.cron_in[0], far.cron_out[1]));
        far.playing = try io.concurrent(play, .{far});
        far.ticking = try io.concurrent(tick, .{far});
    }

    /// Once the client is gone.
    fn stop(far: *Far) !void {
        const io = testing.io;
        const played = far.playing.cancel(io);
        const ticked = far.ticking.cancel(io);
        far.broker.deinit();
        far.control.deinit();
        far.cron_in[1].close(io);
        far.cron_out[0].close(io);
        for ([_]anyerror!void{ played, ticked }) |ended| ended catch |err| switch (err) {
            error.Canceled, error.EndOfStream, error.BrokenPipe, error.WriteFailed => {},
            else => return err,
        };
    }

    /// Runs the job, which cron would each second.
    fn tick(far: *Far) anyerror!void {
        while (true) {
            const outcome = try far.control.inject("cron", "tick:ask_store", .newSyntheticRoot(testing.io, 0, CorrelationID.hash("test")));
            if (outcome != .ok) return error.NoTick;
            try testing.io.sleep(.fromMilliseconds(20), .awake);
        }
    }

    fn play(far: *Far) anyerror!void {
        while (true) {
            const call = try far.broker.next();
            defer call.deinit(testing.allocator);
            switch (call.entry.record) {
                .ack, .nack => {},
                .open_channel => if (far.does == .refuses) try far.broker.fail(call, .refused) else try far.broker.ack(call),
                .bind => |b| {
                    if (std.mem.startsWith(u8, b.routing_key, "secret.v0.")) {
                        try testing.expectEqualStrings("amq.topic", b.exchange);
                        far.route = try far.arena.dupe(u8, b.routing_key);
                        far.tag = try far.arena.dupe(u8, b.consumer_tag);
                    }
                    try far.broker.ack(call);
                },
                .publish => |p| {
                    try far.broker.ack(call);
                    try far.take(p);
                },
                else => try far.broker.ack(call),
            }
        }
    }

    /// The store: SECRET.md, §4.1 and §4.2.
    fn take(far: *Far, p: anytype) !void {
        try far.published.append(far.arena, try far.arena.print("{s}/{s}", .{ p.exchange, p.routing_key }));
        if (std.mem.eql(u8, p.routing_key, "secret.registration")) {
            const got = try core.codec.decodePayload(schema.Register.V0, testing.allocator, p.body, p.content_type);
            defer got.deinit();
            try testing.expectEqualStrings(crypto.scheme_v0, got.value.scheme);
            try testing.expectEqualStrings("kw-spec-secret", got.value.client.name);
            far.public_key = try far.arena.dupe(u8, got.value.public_key);
            far.kid = try far.arena.dupe(u8, got.value.kid);
            try testing.expectEqualStrings(&crypto.kidHex(crypto.deriveKid(try crypto.decodeKey(far.public_key))), far.kid);
        } else if (std.mem.eql(u8, p.routing_key, "secret.request")) {
            const got = try core.codec.decodePayload(schema.Get.V0, testing.allocator, p.body, p.content_type);
            defer got.deinit();
            try testing.expectEqualStrings(crypto.scheme_v0, got.value.scheme);
            try testing.expectEqualStrings(far.kid, got.value.kid);
            try testing.expectEqualStrings(test_user, got.value.secret_identifier);
            const reply_to = p.reply_to orelse return error.NoReplyTo;
            try testing.expectEqualStrings(try far.arena.print("secret.v0.{s}", .{got.value.client.id}), reply_to);
            far.asked += 1;
            // What is sent to a queue that is not bound is lost.
            if (far.does != .gives or !std.mem.eql(u8, reply_to, far.route)) return;
            const sealed = try crypto.seal(testing.io, far.arena, test_password, try crypto.decodeKey(far.public_key), try crypto.buildAad(far.arena, far.kid, test_user));
            const ciphertext = try far.arena.alloc(u8, std.base64.standard.Encoder.calcSize(sealed.ciphertext.len));
            const answer = try core.codec.encodePayload(schema.Response.V0{
                .scheme = crypto.scheme_v0,
                .kid = far.kid,
                .secret_identifier = test_user,
                .store = .{ .id = "store", .name = "a store", .version = "0" },
                .ephemeral_public_key = &crypto.encodeKey(sealed.ephemeral_public_key),
                .ciphertext = std.base64.standard.Encoder.encode(ciphertext, sealed.ciphertext),
            }, far.arena, .json);
            try far.broker.send(&CorrelationID.newRoot(testing.io, 0, CorrelationID.hash("store")).toBytes(), .{ .deliver = .{
                .consumer_tag = far.tag,
                .delivery_tag = far.asked,
                .redelivered = false,
                .exchange = "amq.topic",
                .routing_key = reply_to,
                .body = answer.body,
                .properties = .{ .content_type = answer.content_type },
            } });
        }
    }
};

/// A directory with a config, and what `make` writes.
const Fixture = struct {
    arena_state: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    environ: std.process.Environ.Map,
    dir: []const u8,
    out: std.Io.Writer.Allocating,

    fn init(f: *Fixture) !void {
        f.arena_state = .init(testing.allocator);
        f.tmp = testing.tmpDir(.{ .iterate = true });
        f.environ = .init(testing.allocator);
        // Not the absolute path: a recording's has to fit in 256 bytes.
        f.dir = try f.arena_state.allocator().print(".zig-cache/tmp/{s}", .{&f.tmp.sub_path});
        f.out = .init(testing.allocator);
        try f.tmp.dir.createDir(testing.io, "tmp", .default_dir);
        try f.environ.put("TMPDIR", try f.path("tmp"));
    }

    fn deinit(f: *Fixture) void {
        var it = passwords.iterator();
        while (it.next()) |entry| {
            gpa.free(entry.key_ptr.*);
            gpa.free(entry.value_ptr.*);
        }
        passwords.clearAndFree(gpa);
        redact.forget();
        f.out.deinit();
        f.environ.deinit();
        f.tmp.cleanup();
        f.arena_state.deinit();
    }

    fn path(f: *Fixture, name: []const u8) ![]const u8 {
        return std.fs.path.join(f.arena_state.allocator(), &.{ f.dir, name });
    }

    /// Writes the config, of a provider at `upstream`.
    fn configure(f: *Fixture, upstream: []const u8, timeout_ms: u32) !void {
        const text = try f.arena_state.allocator().print(
            \\{{"driver":{{"amqp":{{"credentials":{{"username":"harness","password":"{s}"}}}}}},
            \\ "keycloak":{{"upstream":"{s}","client_id":"kwspec test"}}, "timeout_ms":{d}}}
        , .{ broker_password, upstream, timeout_ms });
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "kwspec.json", .data = text });
    }

    fn run(f: *Fixture) !?[]const u8 {
        f.out.clearRetainingCapacity();
        const token = try make(f.arena_state.allocator(), testing.io, &f.environ, try f.path("kwspec.json"), test_user, &f.out.writer);
        for ([_][]const u8{ test_password, "s3cr3t", broker_password, "t0k.en" }) |secret| try testing.expect(std.mem.find(u8, f.out.written(), secret) == null);
        // Nothing of the client's run is left.
        var it = (try f.tmp.dir.openDir(testing.io, "tmp", .{ .iterate = true }));
        defer it.close(testing.io);
        var left = it.iterate();
        try testing.expectEqual(null, try left.next(testing.io));
        return token;
    }
};

test "a password comes over SECRET v0, and a token is made of it; the key is made once" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const arena = f.arena_state.allocator();

    var kids: [2][]const u8 = undefined;
    for (&kids, 0..) |*kid, i| {
        var up: TestUpstream = undefined;
        try f.configure(try up.start("HTTP/1.1 200 OK\r\n\r\n{\"access_token\":\"t0k.en-a\",\"expires_in\":60,\"refresh_token\":\"t0k.en\"}"), 20_000);
        defer up.stop();
        up.release.set(testing.io);
        var far: Far = .{ .does = .gives, .arena = arena };
        try far.start(&f.environ);
        const got = f.run();
        try far.stop();
        try testing.expectEqualStrings("t0k.en", (try got) orelse {
            std.debug.print("{s}", .{f.out.written()});
            return error.TestUnexpectedResult;
        });
        kid.* = far.kid;

        // The client's registration, then the store's, then the request.
        var wanted: []const []const u8 = &.{ "amq.direct/client.announce", "amq.topic/secret.registration", "amq.topic/secret.request" };
        for (far.published.items) |route| if (wanted.len > 0 and std.mem.eql(u8, route, wanted[0])) {
            wanted = wanted[1..];
        };
        if (wanted.len > 0) {
            std.debug.print("no {s} in its order\n", .{wanted[0]});
            return error.TestExpectedEqual;
        }

        up.serving.?.await(testing.io);
        up.serving = null;
        try testing.expectStringStartsWith(up.got.items, "POST /realms/local/protocol/openid-connect/token HTTP/1.1\r\n");
        try testing.expectStringEndsWith(up.got.items, "\r\n\r\ngrant_type=password&client_id=kwspec%20test&username=kw-secret-test-user&password=s3cr3t%20pass%26word%3D");

        const made = try arena.print("kw-spec-secret: made the key {s}; allow-list its kid in the secret store: {s}\n", .{ try f.path("kwspec.ed25519"), far.kid });
        try testing.expectEqualStrings(if (i == 0) made else "", f.out.written());
        if (@import("builtin").os.tag != .windows) {
            const stat = try f.tmp.dir.statFile(testing.io, "kwspec.ed25519", .{});
            try testing.expectEqual(0o600, stat.permissions.toMode() & 0o777);
        }
        // All of it is redacted by now, also a token that is not returned.
        for ([_][]const u8{ test_password, "t0k.en", "t0k.en-a" }) |secret| {
            try testing.expect(std.mem.find(u8, try redact.redacted(arena, secret), "s3cr3t") == null);
            try testing.expect(std.mem.find(u8, try redact.redacted(arena, secret), "t0k") == null);
        }
        // The next is as in another run of the harness.
        const kept = passwords.fetchRemove(test_user).?;
        gpa.free(kept.key);
        gpa.free(kept.value);
    }
    try testing.expectEqualStrings(kids[0], kids[1]);
}

test "the store is asked once for each user" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try passwords.put(gpa, try gpa.dupe(u8, test_user), try gpa.dupe(u8, test_password));
    for ([_]struct { answer: []const u8, says: []const u8 }{
        .{ .answer = "HTTP/1.1 200 OK\r\n\r\n{\"refresh_token\":\"t0k.en\"}", .says = "" },
        .{ .answer = "HTTP/1.1 200 OK\r\n\r\n{\"access_token\":\"t0k.en\"}", .says = " gave the client kwspec test in the realm local no refresh token\n" },
        .{ .answer = "HTTP/1.1 200 OK\r\n\r\ns3cr3t", .says = " gave the client kwspec test in the realm local no refresh token\n" },
        .{ .answer = "HTTP/1.1 401 Unauthorized\r\n\r\n{\"error\":\"invalid_grant\",\"error_description\":\"s3cr3t pass&word=\"}", .says = " answered 401 invalid_grant to the password grant of the client kwspec test in the realm local\n" },
        .{ .answer = "HTTP/1.1 400 Bad Request\r\n\r\n{\"error\":\"s3cr3t\"}", .says = " answered 400 without an error code to the password grant of the client kwspec test in the realm local\n" },
        .{ .answer = "", .says = " cannot be reached, or failed: HttpConnectionClosing\n" },
    }) |case| {
        var up: TestUpstream = undefined;
        try f.configure(try up.start(case.answer), 20_000);
        defer up.stop();
        up.release.set(testing.io);
        const got = try f.run();
        try testing.expectEqual(case.says.len == 0, got != null);
        try testing.expectStringEndsWith(f.out.written(), case.says);
    }
    // One that takes the request and says nothing.
    var up: TestUpstream = undefined;
    try f.configure(try up.start(""), 200);
    defer up.stop();
    try testing.expectEqual(null, try f.run());
    try testing.expectStringEndsWith(f.out.written(), " did not respond in 200 ms\n");
}

test "a kid that is not allow-listed, a broker that refuses: no token, and why" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const arena = f.arena_state.allocator();
    try f.configure("http://127.0.0.1:1", 1000);
    const key = try store.Key.at(testing.allocator, testing.io, &f.environ, try f.path("kwspec.ed25519"));
    try testing.expect(key.made);
    for ([_]@FieldType(Far, "does"){ .declines, .refuses }) |does| {
        var far: Far = .{ .does = does, .arena = arena };
        try far.start(&f.environ);
        const got = f.run();
        try far.stop();
        try testing.expectEqual(null, try got);
        try testing.expectEqualStrings(try arena.print("kw-spec-secret: the secret 'kw-secret-test-user' did not come in 1000 ms: the broker localhost:5672 is not reached, no secret store is there, or none gives it to the kid {s}\n", .{&key.kid}), f.out.written());
        // It asks again, though not each time the job runs.
        if (does == .declines) try testing.expect(far.asked > 1 and far.asked <= 1 + 50 / 5);
    }
}

test "what is wrong before the store is asked is said" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const arena = f.arena_state.allocator();
    try testing.expectEqual(null, try make(arena, testing.io, &f.environ, null, test_user, &f.out.writer));
    try testing.expectEqualStrings("kw-spec-secret: the harness was given no --secret-config FILE\n", f.out.written());
    try testing.expectEqual(null, try f.run());
    try testing.expectStringEndsWith(f.out.written(), "kwspec.json cannot be read: FileNotFound\n");
    try f.configure("auth.example", 1000);
    try testing.expectEqual(null, try f.run());
    try testing.expectStringEndsWith(f.out.written(), "kwspec.json: `keycloak.upstream` is not an origin, http://HOST[:PORT] or https://HOST[:PORT]\n");
    // A key that a crash left half written.
    try f.configure("https://auth.example", 1000);
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "kwspec.ed25519", .data = "" });
    try testing.expectEqual(null, try f.run());
    try testing.expectStringEndsWith(f.out.written(), "kwspec.ed25519 cannot be read or made: InvalidKeyFile\n");
    // A directory for temporary files whose name the framework has no room for.
    try f.tmp.dir.deleteFile(testing.io, "kwspec.ed25519");
    try f.environ.put("TMPDIR", try f.path(&@as([100]u8, @splat('d'))));
    try testing.expectEqual(null, try f.run());
    try testing.expectStringEndsWith(f.out.written(), "kw-spec-secret: the client of the secret store failed: TemporaryDirectoryNameTooLong\n");
}
