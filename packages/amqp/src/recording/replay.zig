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

const std = @import("std");
const log = std.log.scoped(.replay);
const metric = @import("../driver_metrics.zig");

const core = @import("kw-core");
const schema = core.schema;
const Reader = core.reader.Reader;
const CorrelationID = core.event.CorrelationID;

const Client = @import("../client/client.zig");
const ops = @import("ops.zig");
const AmqpOps = ops.Ops;

const OpsReader = Reader(AmqpOps);

const replay_errors = error{
    TruncatedRecording,
    InvalidRecording,
    InvalidCheckpoint,
    UnsupportedOp,
};

/// Replays every finished recording in a directory, oldest first, against
/// the given client.
///
/// A recording interrupted by `error.Disconnected` gets a `.checkpoint`
/// sidecar (byte offset) and is resumed on the next replay pass; corrupt
/// recordings are quarantined as `<name>.bad` so one bad file can never
/// wedge the queue. Successfully replayed recordings are deleted.
pub const ReplayManager = struct {
    replay_dir_path: []const u8,
    io: std.Io,
    replay_dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    client: Client,
    metrics: if (metric.enabled) ?*metric.State else void = if (metric.enabled) null else {},

    pub fn init(io: std.Io, allocator: std.mem.Allocator, replay_dir_path: []const u8, client: Client) !ReplayManager {
        try std.Io.Dir.cwd().createDirPath(io, replay_dir_path);
        var dir = try std.Io.Dir.cwd().openDir(io, replay_dir_path, .{ .iterate = true });
        errdefer dir.close(io);
        return .{
            .io = io,
            .replay_dir = dir,
            .client = client,
            .replay_dir_path = try allocator.dupe(u8, replay_dir_path),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *ReplayManager) void {
        self.replay_dir.close(self.io);
        self.allocator.free(self.replay_dir_path);
    }

    fn nextRecording(self: *ReplayManager, skip: *const std.StringHashMapUnmanaged(void)) !?[]const u8 {
        var it = self.replay_dir.iterate();
        var oldest: ?[]const u8 = null;
        errdefer if (oldest) |o| self.allocator.free(o);
        var oldest_timestamp: ?i64 = null;
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.name, ".rcd")) continue;
            if (skip.contains(entry.name)) continue;

            // Sort by timestamp, then by name to preserve one writer's
            // sequence on same-second rotations. Legacy names are accepted.
            const stem = entry.name[0..(entry.name.len - 4)];
            const ts_end = std.mem.findScalar(u8, stem, '_') orelse stem.len;
            const timestamp = std.fmt.parseInt(i64, stem[0..ts_end], 10) catch continue;

            const is_older = if (oldest_timestamp) |ot|
                timestamp < ot or (timestamp == ot and std.mem.order(u8, entry.name, oldest.?) == .lt)
            else
                true;
            if (is_older) {
                const next = try self.allocator.dupe(u8, entry.name);
                if (oldest) |o| self.allocator.free(o);
                oldest = next;
                oldest_timestamp = timestamp;
            }
        }

        return oldest;
    }

    fn getResumePoint(self: *ReplayManager, path: []const u8) !u64 {
        const file = self.replay_dir.openFile(self.io, path, .{}) catch |e| switch (e) {
            error.FileNotFound => return 0,
            else => return e,
        };
        defer file.close(self.io);

        var buf: [8]u8 = undefined;
        var reader = file.reader(self.io, &.{});
        const bytes = try reader.interface.readSliceShort(&buf);
        if (bytes != 8) return error.InvalidCheckpoint;
        return std.mem.bytesToValue(u64, buf[0..]);
    }

    const lock_stale_ns: i128 = 5 * std.time.ns_per_min;

    /// Try to claim one recording via an atomically-created `<name>.lock`.
    fn claimRecording(self: *ReplayManager, lock_path: []const u8) !?std.Io.File {
        var attempt: u2 = 0;
        while (attempt < 2) : (attempt += 1) {
            const file = self.replay_dir.createFile(self.io, lock_path, .{ .exclusive = true }) catch |e| switch (e) {
                error.PathAlreadyExists => {
                    const stat = self.replay_dir.statFile(self.io, lock_path, .{}) catch |se| switch (se) {
                        // The holder released it between our create and stat.
                        error.FileNotFound => continue,
                        else => return se,
                    };
                    const age: i128 = @intCast(stat.mtime.durationTo(std.Io.Clock.real.now(self.io)).toNanoseconds());
                    if (age < lock_stale_ns) return null;
                    log.warn("Breaking stale claim '{s}' (age {d}s).", .{ lock_path, @divTrunc(age, std.time.ns_per_s) });
                    self.replay_dir.deleteFile(self.io, lock_path) catch |de| switch (de) {
                        error.FileNotFound => {},
                        else => return de,
                    };
                    continue;
                },
                else => return e,
            };
            return file;
        }
        return null;
    }

    /// Move a recording that can never replay out of the queue.
    fn quarantine(self: *ReplayManager, recording: []const u8, prog: []const u8) !void {
        const bad = try std.mem.concat(self.allocator, u8, &.{ recording, ".bad" });
        defer self.allocator.free(bad);
        log.warn("Quarantining corrupt recording '{s}' as '{s}'.", .{ recording, bad });
        try self.replay_dir.rename(recording, self.replay_dir, bad, self.io);
        self.replay_dir.deleteFile(self.io, prog) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }

    pub fn replay(self: *ReplayManager) !void {
        log.debug("Replaying from '{s}'", .{self.replay_dir_path});
        var skip: std.StringHashMapUnmanaged(void) = .{};
        defer {
            var it = skip.keyIterator();
            while (it.next()) |k| self.allocator.free(k.*);
            skip.deinit(self.allocator);
        }
        while (try self.nextRecording(&skip)) |recording| {
            defer self.allocator.free(recording);

            const path = try std.fs.path.resolve(self.allocator, &.{ self.replay_dir_path, recording });
            defer self.allocator.free(path);

            const lock_path = try std.mem.concat(self.allocator, u8, &.{ recording, ".lock" });
            defer self.allocator.free(lock_path);
            const lock = (try self.claimRecording(lock_path)) orelse {
                log.debug("'{s}' is claimed by another replayer; moving on.", .{recording});
                try skip.put(self.allocator, try self.allocator.dupe(u8, recording), {});
                continue;
            };
            defer {
                lock.close(self.io);
                self.replay_dir.deleteFile(self.io, lock_path) catch {};
            }

            log.info("Replaying {s} from '{s}'", .{ recording, path });
            const m = if (metric.enabled) self.metrics else null;
            const started = if (m != null) std.Io.Clock.awake.now(self.io) else null;
            errdefer metric.State.count(m, .replay_failures);

            var player = try Player.init(self.io, self.allocator, self.client, path);

            if (metric.enabled) player.metrics = m;
            var player_open = true;
            defer if (player_open) player.deinit();
            const prog = try std.mem.concat(self.allocator, u8, &.{ recording, ".checkpoint" });
            defer self.allocator.free(prog);
            const resumepoint = self.getResumePoint(prog) catch |e| switch (e) {
                // A corrupt checkpoint shouldn't doom the recording:
                // drop it and replay from the top.
                // We are promising "at least once" delivery.
                error.InvalidCheckpoint => blk: {
                    log.warn("Corrupt checkpoint for '{s}'; replaying from the start.", .{recording});
                    self.replay_dir.deleteFile(self.io, prog) catch {};
                    break :blk 0;
                },
                else => return e,
            };

            if (resumepoint > 0) {
                metric.State.count(m, .replay_resumptions);
                log.info("Resuming from position: {}", .{resumepoint});
            }

            player.resumeFromCheckpoint(resumepoint) catch |e| switch (e) {
                error.Disconnected => {
                    const checkpoint = player.reader.checkpoint();
                    var file = try self.replay_dir.createFile(self.io, prog, .{});
                    defer file.close(self.io);
                    try file.writeStreamingAll(self.io, std.mem.toBytes(checkpoint)[0..]);
                    return e;
                },
                error.TruncatedRecording,
                error.InvalidRecording,
                error.InvalidCheckpoint,
                error.UnsupportedOp,
                => {
                    log.warn("Recording '{s}' is corrupt: {t}", .{ recording, e });
                    player.deinit();
                    player_open = false;
                    try self.quarantine(recording, prog);
                    metric.State.count(m, .replay_failures);
                    continue;
                },
                else => {
                    log.err("Replay failed with: {}", .{e});
                    return e;
                },
            };

            log.info("Replay successful. Deleting file...", .{});
            player.deinit();
            player_open = false;
            try self.replay_dir.deleteFile(self.io, recording);
            self.replay_dir.deleteFile(self.io, prog) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
            if (m) |state| {
                state.increment(.recordings_replayed);
                const elapsed = started.?.durationTo(std.Io.Clock.awake.now(self.io)).toNanoseconds();
                state.replayCompleted(@intCast(std.math.clamp(elapsed, 0, std.math.maxInt(u64))));
            }
        }
        log.debug("No more recordings available... Exiting.", .{});
    }
};

pub const Player = struct {
    client: *Client,
    reader: *OpsReader,
    allocator: std.mem.Allocator,
    /// Versions 1 to 3 are read for old recordings.
    /// Version 4 is the only format that is produced.
    version: u8 = 0,
    metrics: if (metric.enabled) ?*metric.State else void = if (metric.enabled) null else {},

    string_cache: std.array_hash_map.String([]const u8),

    pub fn init(io: std.Io, allocator: std.mem.Allocator, client: Client, path: []const u8) !Player {
        const reader_ptr = try allocator.create(OpsReader);
        errdefer allocator.destroy(reader_ptr);
        const client_ptr = try allocator.create(Client);
        errdefer allocator.destroy(client_ptr);
        reader_ptr.* = try OpsReader.init(io, allocator, path);
        client_ptr.* = client;

        return .{
            .client = client_ptr,
            .allocator = allocator,
            .reader = reader_ptr,
            .string_cache = .{},
        };
    }

    pub fn deinit(self: *Player) void {
        self.allocator.destroy(self.client);
        self.reader.deinit();
        self.allocator.destroy(self.reader);
        self.string_cache.deinit(self.allocator);
    }

    pub fn read(self: *Player) !void {
        try self.resumeFromCheckpoint(0);
    }

    pub fn resumeFromCheckpoint(self: *Player, checkpoint: u64) !void {
        var isResuming = self.reader.checkpoint() != checkpoint;
        const header = try self.reader.header();
        self.version = header.version;
        // A v4 recording names its driver: another driver's ops would
        // read as amqp ones.
        if (header.version >= 4 and !std.mem.eql(u8, header.driver, ops.driver_name)) return error.InvalidRecording;
        while (!self.reader.atEnd()) {
            const mark = self.reader.checkpoint();
            errdefer self.reader.restore(mark);
            if (mark > checkpoint and isResuming) return error.InvalidCheckpoint;
            isResuming = isResuming and mark != checkpoint;

            // v4 skips records of ops this build doesn't know.
            const record = (try self.reader.next()) orelse break;
            const op = record.op;
            // Empty for v1-v3 recordings, which have no correlation ids.
            const cause = record.correlation;
            switch (op) {
                .bind => try self.readBind(cause),
                .unbind => try self.readUnbind(cause),
                .publish => try self.readPublish(isResuming, cause),
                .open_channel => try self.readOpenChannel(),
                .close_channel => try self.readCloseChannel(),
                .declare_ephemeral_queue => try self.readDeclareEphemeralQueue(),
                .declare_durable_queue => try self.readDeclareDurableQueue(),
                else => |other| {
                    log.err("Op '{s}' is not supported yet.", .{@tagName(other)});
                    return error.UnsupportedOp;
                },
            }
            if (metric.enabled and !(op == .publish and isResuming)) metric.State.replayOperation(self.metrics, op);
        }
    }

    fn link(self: *Player, key: []const u8, val: []const u8) !void {
        try self.string_cache.put(self.allocator, key, val);
    }

    fn follow(self: *Player, key: []const u8) []const u8 {
        return self.string_cache.get(key) orelse key;
    }

    fn readBind(self: *Player, cause: []const u8) !void {
        const queue_name = try self.reader.strOpt();
        const binding_key = try self.reader.str();
        const exchange = try self.reader.str();
        const channel = try self.reader.strOpt();
        const consumer_tag = try self.reader.str();

        const actual_tag = try self.client.bind(
            if (queue_name) |q| self.follow(q) else null,
            binding_key,
            exchange,
            .{
                .channel_name = channel,
                .correlation = cause,
            },
        );

        try self.link(consumer_tag, actual_tag);
    }

    fn readPublish(self: *Player, resuming: bool, cause: []const u8) !void {
        const channel = try self.reader.strOpt();
        const body = try self.reader.str();
        const routing_key = try self.reader.str();
        const exchange = try self.reader.str();
        const reply_to = try self.reader.strOpt();
        const correlation_id = try self.reader.strOpt();
        const expires_at = try self.reader.intOpt(u64);
        const publisher_key = if (self.version >= 2) try self.reader.str() else "";
        const content_type = if (self.version >= 3) try self.reader.str() else schema.content_type_json;
        if (!resuming) {
            // A recorded CorrelationID goes out with its replay bit set. An
            // id that is not one (legacy or foreign) or no id is forwarded
            // as recorded, and `.replay` flags the publish out of band.
            // Printed through the allocator: no assumption on the id's width.
            const marked: ?[]u8 = if (correlation_id) |text|
                if (CorrelationID.parse(text)) |id|
                    try std.fmt.allocPrint(self.allocator, "{f}", .{id.asReplay()})
                else
                    null
            else
                null;
            defer if (marked) |m| self.allocator.free(m);

            const message: schema.SendMessage = .{
                .body = body,
                .options = .{
                    .routing_key = routing_key,
                    .exchange = exchange,
                    .norecord = false,
                    .reply_to = reply_to,
                    .correlation_id = marked orelse correlation_id,
                    .expiration = expires_at,
                    .publisher_key = publisher_key,
                    .content_type = content_type,
                    .replay = true,
                },
            };

            try self.client.publish(
                message,
                .{ .channel_name = channel, .correlation = cause },
            );
        }
    }

    fn readOpenChannel(self: *Player) !void {
        const channel = try self.reader.str();
        try self.client.openChannel(channel);
    }

    fn readCloseChannel(self: *Player) !void {
        const channel = try self.reader.str();
        try self.client.closeChannel(channel);
    }

    fn readDeclareEphemeralQueue(self: *Player) !void {
        const anchor = try self.reader.str();
        const queue_name = try self.client.declareEphemeralQueue();
        try self.link(anchor, queue_name);
    }

    fn readDeclareDurableQueue(self: *Player) !void {
        const queue_name = try self.reader.str();
        _ = try self.client.declareDurableQueue(queue_name);
    }

    fn readUnbind(self: *Player, cause: []const u8) !void {
        const consumer_tag = try self.reader.str();
        const channel = try self.reader.strOpt();

        const actual_tag = self.follow(consumer_tag);

        try self.client.unbind(actual_tag, .{ .channel_name = channel, .correlation = cause });
    }
};

const LoggingClient = @import("../client/logging_client.zig");
const Recorder = core.recorder.Recorder;

/// The cause every record of the fixture carries unless a test says otherwise.
const fixture_cause: [32]u8 = @splat(0xC0);

/// The fixture recording: a channel, an ephemeral queue bound to a route, a
/// publish, and the unbind.
const Fixture = struct {
    /// 4 through the `Recorder`; 1-3 as the old recorder wrote them.
    version: u8 = 4,
    /// Bytes cut off the end.
    truncate_by: usize = 0,
    /// The publish's own `correlation_id` property.
    correlation_id: ?[]const u8 = "cafebabe",
    /// v4: every record's correlation id.
    cause: []const u8 = &fixture_cause,
    /// v4: the header's driver name.
    driver: []const u8 = ops.driver_name,
};

fn writeRecording(dir: std.Io.Dir, name: []const u8, fixture: Fixture) !void {
    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    if (fixture.version >= 4) try writeV4Fixture(&w, fixture) else try writeLegacyFixture(&w, fixture);

    const file = try dir.createFile(std.testing.io, name, .{});
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, buf[0 .. w.end - fixture.truncate_by]);
}

fn writeV4Fixture(w: *std.Io.Writer, fixture: Fixture) !void {
    var rec = try Recorder(AmqpOps).init(std.testing.io, std.testing.allocator, w, fixture.driver);
    defer rec.deinit();

    try rec.begin(.open_channel, fixture.cause);
    try rec.str("__publish");
    try rec.end();

    try rec.begin(.declare_ephemeral_queue, fixture.cause);
    try rec.str("anchor #0");
    try rec.end();

    try rec.begin(.bind, fixture.cause);
    try rec.strOpt("anchor #0");
    try rec.str("test.route");
    try rec.str("amq.direct");
    try rec.strOpt(null);
    try rec.str("anchor #1");
    try rec.end();

    try rec.begin(.publish, fixture.cause);
    try rec.strOpt(null); // channel
    try rec.str("{\"hello\":true}");
    try rec.str("test.route");
    try rec.str("amq.direct");
    try rec.strOpt(null); // reply_to
    try rec.strOpt(fixture.correlation_id);
    try rec.intOpt(u64, null); // expiration
    try rec.str("test-publisher");
    try rec.str("application/json");
    try rec.end();

    try rec.begin(.unbind, fixture.cause);
    try rec.str("anchor #1");
    try rec.strOpt(null);
    try rec.end();
}

/// v1-v3 as the old recorder wrote them: native-endian `usize` lengths,
/// unframed op tags, `null` written as `""`, `u1` presence bytes. A v1
/// publish ends at the expiration, v2 adds the publisher key, v3 the
/// content type.
fn writeLegacyFixture(w: *std.Io.Writer, fixture: Fixture) !void {
    const L = struct {
        w: *std.Io.Writer,
        fn op(self: @This(), o: AmqpOps) !void {
            try self.w.writeAll(&std.mem.toBytes(@backingInt(o)));
        }
        fn str(self: @This(), s: []const u8) !void {
            try self.w.writeAll(&std.mem.toBytes(s.len));
            try self.w.writeAll(s);
        }
        fn strOpt(self: @This(), s: ?[]const u8) !void {
            try self.str(s orelse "");
        }
        fn byteOpt(self: @This(), comptime T: type, v: ?T) !void {
            try self.w.writeAll(&std.mem.toBytes(@as(u1, @intFromBool(v != null))));
            if (v) |value| try self.w.writeAll(&std.mem.toBytes(value));
        }
    };
    const rec: L = .{ .w = w };
    try w.writeAll("KWRC");
    try w.writeAll(&.{fixture.version});
    try w.writeAll(&std.mem.toBytes(@as(i64, 1000)));

    try rec.op(.open_channel);
    try rec.str("__publish");

    try rec.op(.declare_ephemeral_queue);
    try rec.str("anchor #0");

    try rec.op(.bind);
    try rec.strOpt("anchor #0");
    try rec.str("test.route");
    try rec.str("amq.direct");
    try rec.strOpt(null);
    try rec.str("anchor #1");

    try rec.op(.publish);
    try rec.strOpt(null); // channel
    try rec.str("{\"hello\":true}");
    try rec.str("test.route");
    try rec.str("amq.direct");
    try rec.strOpt(null); // reply_to
    try rec.strOpt(fixture.correlation_id);
    try rec.byteOpt(u64, null); // expiration
    if (fixture.version >= 2) try rec.str("test-publisher");
    if (fixture.version >= 3) try rec.str("application/json");

    try rec.op(.unbind);
    try rec.str("anchor #1");
    try rec.strOpt(null);
}

fn runReplay(dir_path: []const u8, out: []u8) !usize {
    var w = std.Io.Writer.fixed(out);
    var logging = LoggingClient.init(std.testing.io, &w);

    var manager = try ReplayManager.init(std.testing.io, std.testing.allocator, dir_path, logging.client());
    defer manager.deinit();
    try manager.replay();
    return w.end;
}

test "replay round-trips a v3 recording and deletes it" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    try writeRecording(tmp.dir, "1000_dcc_aa.rcd", .{ .version = 3 });

    var out: [4096]u8 = undefined;
    const n = try runReplay(dir_path, &out);
    const logged = out[0..n];

    // Publish went through with its recorded fields.
    try std.testing.expect(std.mem.find(u8, logged, "publish(test.route)") != null);
    try std.testing.expect(std.mem.find(u8, logged, "correlation_id(cafebabe)") != null);
    // Anchor #0 resolved to the logging client's ephemeral queue name.
    try std.testing.expect(std.mem.find(u8, logged, "queue(ephemeral)") != null);
    // Anchor #1 resolved to the logging client's consumer tag on unbind.
    try std.testing.expect(std.mem.find(u8, logged, "unbind(consumer_tag)") != null);

    // Consumed recordings are deleted.
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "1000_dcc_aa.rcd", .{}));
}

test "replay plays a v4 recording and hands each record's cause to the client" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir_path);
    // Wider than today's CorrelationID: the cause is opaque bytes.
    var cause: [48]u8 = undefined;
    for (&cause, 0..) |*b, i| b.* = @intCast(i);
    try writeRecording(tmp.dir, "1000_dcc_v4.rcd", .{ .cause = &cause });

    var out = std.Io.Writer.Allocating.init(a);
    defer out.deinit();
    var logging = LoggingClient.init(io, &out.writer);
    // Topology and publishes go through the logging client; the swapped
    // entries first check the cause they were handed.
    const S = struct {
        threadlocal var real: Client = undefined;
        threadlocal var want: []const u8 = undefined;
        threadlocal var seen: u32 = 0;
        fn check(got: []const u8) !void {
            try std.testing.expectEqualSlices(u8, want, got);
            seen += 1;
        }
        fn bind(_: *anyopaque, q: ?[]const u8, route: []const u8, exchange: []const u8, opts: Client.BindOpts) anyerror![]const u8 {
            try check(opts.correlation);
            return real.bind(q, route, exchange, opts);
        }
        fn unbind(_: *anyopaque, tag: []const u8, opts: Client.ChannelOpts) anyerror!void {
            try check(opts.correlation);
            return real.unbind(tag, opts);
        }
        fn publish(_: *anyopaque, msg: schema.SendMessage, opts: Client.ChannelOpts) anyerror!void {
            try check(opts.correlation);
            return real.publish(msg, opts);
        }
    };
    S.real = logging.client();
    S.want = &cause;
    var c = logging.client();
    var v = c.vtable.*;
    v.bind = S.bind;
    v.unbind = S.unbind;
    v.publish = S.publish;
    c.vtable = &v;

    var manager = try ReplayManager.init(io, a, dir_path, c);
    defer manager.deinit();
    try manager.replay();

    try std.testing.expectEqual(3, S.seen);
    const logged = out.written();
    try std.testing.expect(std.mem.find(u8, logged, "publish(test.route)") != null);
    try std.testing.expect(std.mem.find(u8, logged, "correlation_id(cafebabe)") != null);
    try std.testing.expect(std.mem.find(u8, logged, "content_type(application/json)") != null);
    try std.testing.expect(std.mem.find(u8, logged, "queue(ephemeral)") != null);
    try std.testing.expect(std.mem.find(u8, logged, "unbind(consumer_tag)") != null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "1000_dcc_v4.rcd", .{}));
}

test "replay counts executed operations and resumes from a failed publish" {
    // The checkpoint is a byte offset: v4 records are framed, v3 are not.
    try expectResumesFromFailedPublish(3);
    try expectResumesFromFailedPublish(4);
}

fn expectResumesFromFailedPublish(version: u8) !void {
    const SimulatedBroker = struct {
        sends: u32 = 0,

        fn publish(ptr: *anyopaque, message: schema.SendMessage, _: Client.ChannelOpts) !void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            try std.testing.expectEqualStrings("test-publisher", message.options.publisher_key);
            self.sends += 1;
            if (self.sends == 1) return error.Disconnected;
        }
    };
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    const filename = "1000_dcc_resume.rcd";
    try writeRecording(tmp.dir, filename, .{ .version = version });

    var out: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&out);
    var logging = LoggingClient.init(io, &w);
    // Topology goes through the existing logging client. Swap only publish;
    // use a fixture-local send count so the borrowed logging receiver stays valid.
    var broker: SimulatedBroker = .{};
    const S = struct {
        threadlocal var target: *SimulatedBroker = undefined;
        fn publish(_: *anyopaque, msg: schema.SendMessage, opts: Client.ChannelOpts) !void {
            return SimulatedBroker.publish(target, msg, opts);
        }
    };
    S.target = &broker;
    var c = logging.client();
    var v = c.vtable.*;
    v.publish = S.publish;
    c.vtable = &v;

    var state: metric.State = .{};
    var manager = try ReplayManager.init(io, a, path, c);
    defer manager.deinit();
    if (metric.enabled) manager.metrics = &state;
    try std.testing.expectError(error.Disconnected, manager.replay());
    _ = try tmp.dir.statFile(io, filename ++ ".checkpoint", .{});
    if (metric.enabled) {
        const sample = state.snapshot().?;
        try std.testing.expectEqual(1, sample.get(.replay_failures));
        try std.testing.expectEqual(0, sample.get(.recordings_replayed));
        try std.testing.expectEqual(0, sample.replayed_operations[@backingInt(AmqpOps.publish)]);
    }

    try manager.replay();
    try std.testing.expectEqual(2, broker.sends);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, filename, .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, filename ++ ".checkpoint", .{}));
    if (metric.enabled) {
        const sample = state.snapshot().?;
        try std.testing.expectEqual(1, sample.get(.recordings_replayed));
        try std.testing.expectEqual(1, sample.get(.replay_resumptions));
        try std.testing.expectEqual(1, sample.get(.replay_failures));
        try std.testing.expectEqual(1, sample.replayed_operations[@backingInt(AmqpOps.publish)]);
        try std.testing.expectEqual(2, sample.replayed_operations[@backingInt(AmqpOps.bind)]);
        try std.testing.expectEqual(0, sample.publishes_accepted);
        try std.testing.expect(sample.last_replay_duration_nanoseconds > 0);
    } else try std.testing.expectEqual(null, state.snapshot());
}

test "replay accepts v1 recordings without a publisher key" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    try writeRecording(tmp.dir, "1000_dcc_v1.rcd", .{ .version = 1 });

    var out: [4096]u8 = undefined;
    const n = try runReplay(dir_path, &out);
    try std.testing.expect(std.mem.find(u8, out[0..n], "publish(test.route)") != null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "1000_dcc_v1.rcd", .{}));
}

test "replay accepts v2 recordings without a content type" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    try writeRecording(tmp.dir, "1000_dcc_v2.rcd", .{ .version = 2 });

    var out: [4096]u8 = undefined;
    const n = try runReplay(dir_path, &out);
    // The missing field defaults to JSON, matching what a v2 build published.
    try std.testing.expect(std.mem.find(u8, out[0..n], "content_type(application/json)") != null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "1000_dcc_v2.rcd", .{}));
}

test "corrupt recordings are quarantined and later files still replay" {
    // A torn tail in either format, and a v4 recording of another driver.
    for ([_]Fixture{
        .{ .version = 3, .truncate_by = 7 },
        .{ .version = 4, .truncate_by = 7 },
        .{ .version = 4, .driver = "http-client" },
    }) |bad| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(dir_path);

        // Oldest file is corrupt; the newer one is fine.
        try writeRecording(tmp.dir, "1000_dcc_bad.rcd", bad);
        try writeRecording(tmp.dir, "2000_dcc_ok.rcd", .{ .version = bad.version });

        var out: [4096]u8 = undefined;
        const n = try runReplay(dir_path, &out);

        _ = try tmp.dir.statFile(std.testing.io, "1000_dcc_bad.rcd.bad", .{});
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "1000_dcc_bad.rcd", .{}));
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "2000_dcc_ok.rcd", .{}));
        try std.testing.expect(std.mem.find(u8, out[0..n], "publish(test.route)") != null);
    }
}

test "a live claim skips the file; other files still replay" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    try writeRecording(tmp.dir, "1000_dcc_claimed.rcd", .{ .version = 3 });
    try writeRecording(tmp.dir, "2000_dcc_free.rcd", .{ .version = 3 });
    // Another replayer holds a fresh claim on the oldest file.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "1000_dcc_claimed.rcd.lock", .data = "" });

    var out: [4096]u8 = undefined;
    _ = try runReplay(dir_path, &out);

    // The claimed file was left alone; the free one was consumed.
    _ = try tmp.dir.statFile(std.testing.io, "1000_dcc_claimed.rcd", .{});
    _ = try tmp.dir.statFile(std.testing.io, "1000_dcc_claimed.rcd.lock", .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "2000_dcc_free.rcd", .{}));
}

test "a stale claim is broken and the file replays" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    try writeRecording(tmp.dir, "1000_dcc_stale.rcd", .{ .version = 3 });
    const stale_lock = try tmp.dir.createFile(std.testing.io, "1000_dcc_stale.rcd.lock", .{});
    const past: std.Io.Timestamp = .fromNanoseconds(std.Io.Clock.real.now(std.testing.io).toNanoseconds() - 10 * std.time.ns_per_min);
    try stale_lock.setTimestamps(std.testing.io, .{ .access_timestamp = .{ .new = past }, .modify_timestamp = .{ .new = past } });
    stale_lock.close(std.testing.io);

    var out: [4096]u8 = undefined;
    _ = try runReplay(dir_path, &out);

    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "1000_dcc_stale.rcd", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "1000_dcc_stale.rcd.lock", .{}));
}

test "replay skips part, checkpoint, and bad files and orders by timestamp" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    try writeRecording(tmp.dir, "50_dcc_b.rcd", .{ .version = 3 });
    try writeRecording(tmp.dir, "9_dcc_a.rcd", .{ .version = 3 });
    // Distractors that must never be touched.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "77_dcc_c.rcd.part", .data = "garbage" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "50_dcc_b.rcd.bad", .data = "garbage" });

    var out: [8192]u8 = undefined;
    const n = try runReplay(dir_path, &out);
    _ = n;

    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "9_dcc_a.rcd", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "50_dcc_b.rcd", .{}));
    _ = try tmp.dir.statFile(std.testing.io, "77_dcc_c.rcd.part", .{});
    _ = try tmp.dir.statFile(std.testing.io, "50_dcc_b.rcd.bad", .{});
}

test "replay flags every publish and sets is_replay on a recorded CorrelationID" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const original = CorrelationID.newSyntheticRoot(io, 3, 4);
    try std.testing.expect(!original.isReplay());
    const real_id = try std.fmt.allocPrint(a, "{f}", .{original});
    defer a.free(real_id);
    const marked_id = try std.fmt.allocPrint(a, "{f}", .{original.asReplay()});
    defer a.free(marked_id);

    // A CorrelationID, an id from elsewhere, an empty id and no id at all. A
    // real id goes out marked; the others as recorded. All carry the replay
    // flag. v1-v3 wrote an empty id the same as none; v4 keeps them apart.
    const recorded = [_]?[]const u8{ real_id, "cafebabe", "", null };
    const published = [_][]const u8{ marked_id, "cafebabe", "", "default" };
    for (0..2 * recorded.len) |i| {
        const version: u8 = if (i < recorded.len) 3 else 4;
        const id = recorded[i % recorded.len];
        const want_id = if (version < 4 and id != null and id.?.len == 0) "default" else published[i % recorded.len];
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const dir_path = try tmp.dir.realPathFileAlloc(io, ".", a);
        defer a.free(dir_path);
        try writeRecording(tmp.dir, "1000_dcc_id.rcd", .{ .version = version, .correlation_id = id });

        var out = std.Io.Writer.Allocating.init(a);
        defer out.deinit();
        var logging = LoggingClient.init(io, &out.writer);
        var manager = try ReplayManager.init(io, a, dir_path, logging.client());
        defer manager.deinit();
        try manager.replay();

        const expected = try std.fmt.allocPrint(a, "correlation_id({s}) replay(true)", .{want_id});
        defer a.free(expected);
        try std.testing.expect(std.mem.find(u8, out.written(), expected) != null);

        // Read the published id back out of the log: a recorded
        // CorrelationID reads as a replay and keeps the rest of itself.
        if (id != null and CorrelationID.parse(id.?) != null) {
            const prefix = "correlation_id(";
            const start = std.mem.find(u8, out.written(), prefix).? + prefix.len;
            const end = std.mem.find(u8, out.written()[start..], ") replay(true)").? + start;
            const sent = CorrelationID.parse(out.written()[start..end]).?;
            try std.testing.expect(sent.isReplay());
            try std.testing.expect(sent.isSynthetic());
            try std.testing.expectEqual(original.asReplay(), sent);
        }
    }
}

comptime {
    std.testing.refAllDecls(@This());
}
