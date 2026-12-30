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

//! The SUT as a subprocess (KWSPEC design §5, §6.1): its temporary directory
//! and config file, its fds, the tasks that read them, and its KWEV log,
//! tailed while it runs.
//!
//! Every fd is read eagerly by a task of its own (§8.4), which puts what
//! arrives in the `Inbox`. The spec runs on one thread, the program's, which
//! takes the inbox's records when a form waits (`run.zig`): nothing a spec
//! sees changes under it.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("kw-core");
const kwev = @import("kw-kwev");
const capture = @import("capture.zig");
const forwarding = @import("forward.zig");
const records = @import("records.zig");
const redact = @import("redact.zig");

const CorrelationID = core.correlation.CorrelationID;
const File = std.Io.File;
const Record = records.Record;
const tc = core.test_client;

/// Milliseconds of a clock that only goes forward.
pub fn nowMs(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

pub const ChannelSpec = struct {
    name: []const u8,
    driver: records.Driver,
    mount: []const u8,
    /// The origin `(passthrough)` forwards its requests to (§10.1), "" for
    /// none.
    upstream: []const u8 = "",
};

pub const Setting = struct { path: []const u8, json: []const u8 };

pub const Options = struct {
    path: []const u8,
    config_file: []const u8,
    channels: []const ChannelSpec,
    /// The suite's, then the spec's: a later one of a path wins.
    settings: []const Setting,
    /// The most the harness holds of what the SUT sends (§8.4).
    buffer_limit: usize = 64 << 20,
};

pub const Arrival = struct { record: *Record, at_ms: i64 };

/// What the reading tasks tell the spec's thread, under `mutex`.
pub const Inbox = struct {
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    /// Counts the changes, so none is missed between a look and a wait.
    version: u64 = 0,
    arrivals: std.ArrayList(Arrival) = .empty,
    /// The outcome of the `inject` call being answered.
    reply: ?*Record = null,
    /// Why the request of the `send` being answered failed.
    request_failed: ?anyerror = null,
    /// The SUT refused its connection when it was last tried.
    refused: bool = false,
    /// The bytes of every record so far: they are kept for the reports.
    held: usize = 0,
    limit: usize,
    overflowed: bool = false,
    /// A stream that broke while the SUT ran, and what the harness was to do
    /// with what came: that it cannot be "read", or "confirmed".
    broken: ?struct { channel: []const u8, cannot_be: []const u8, err: anyerror } = null,
    /// The SUT ended the control channel between two replies: no other comes.
    control_ended: bool = false,
    /// The SUT closed its standard error: it has exited.
    exited: bool = false,
    /// The end of its standard error.
    stderr: std.ArrayList(u8) = .empty,
    /// The traces the spec started.
    roots: std.ArrayList(CorrelationID) = .empty,
    /// When events that restart the settle period were read from the KWEV
    /// log, in order: one time for all that a poll found.
    logged: std.ArrayList(i64) = .empty,

    const stderr_kept = 4096;

    fn change(inbox: *Inbox, io: std.Io) void {
        inbox.version += 1;
        inbox.changed.broadcast(io);
    }

    /// Whether `id` is in one of the spec's traces. A spec that has sent
    /// nothing yet observes startup: everything is its own.
    pub fn inScope(roots: []const CorrelationID, id: ?CorrelationID) bool {
        if (roots.len == 0) return true;
        const got = id orelse return false;
        for (roots) |root| if (root.sameTrace(got)) return true;
        return false;
    }

    /// Something the SUT did.
    pub const Sign = union(enum) {
        record: *const Record,
        /// An event of its KWEV log, by its correlation.
        event: ?CorrelationID,
    };

    /// Whether `sign` restarts the settle period (§6.3): the one rule, for
    /// `await`, `await-all` and the end of a spec. What is in one of the
    /// spec's traces does, and nothing uncorrelated; before the spec's first
    /// send everything does. AMQP's housekeeping never does; the KWEV log has
    /// no events of it.
    pub fn restarts(roots: []const CorrelationID, sign: Sign) bool {
        return switch (sign) {
            .record => |r| !r.housekeeping() and inScope(roots, r.correlation),
            .event => |id| inScope(roots, id),
        };
    }

    /// Adds `record`; false when the harness holds too much already.
    fn put(inbox: *Inbox, io: std.Io, gpa: std.mem.Allocator, record: *Record) !bool {
        inbox.mutex.lockUncancelable(io);
        defer inbox.mutex.unlock(io);
        defer inbox.change(io);
        inbox.held += record.size;
        if (inbox.held > inbox.limit) {
            inbox.overflowed = true;
            return false;
        }
        if (record.driver == .control) {
            inbox.reply = record;
        } else {
            try inbox.arrivals.append(gpa, .{ .record = record, .at_ms = nowMs(io) });
        }
        return true;
    }
};

pub const Channel = struct {
    spec: ChannelSpec,
    /// The harness's ends: what it reads from the SUT, what it writes to it.
    input: File,
    output: File,
    /// The SUT's ends of the same pipes.
    sut_input: File,
    sut_output: File,
    out: union(enum) { none, upstream: records.Upstream, broker: records.Broker, control: records.Control } = .none,
    arena: std.heap.ArenaAllocator,
    reading: ?std.Io.Future(void) = null,
};

/// A request of the SUT's that a task of its own forwards to the upstream of
/// its channel.
pub const Forward = struct {
    request: *Record,
    upstream: []const u8,
    arena: std.heap.ArenaAllocator,
    since_ms: i64,
    /// How long the response is held before it is the outcome (`delay`,
    /// §8.5), in ms; 0 for none.
    delay_ms: u64 = 0,
    task: ?std.Io.Future(void) = null,
    /// The upstream is connected, with its TLS.
    reached: std.atomic.Value(bool) = .init(false),
    /// What became of it, under the inbox's mutex; null until then.
    outcome: ?Outcome = null,
    /// The spec's thread has seen the outcome, and answered the SUT with it.
    done: bool = false,
    /// What `--capture` wants of it, null for nothing.
    captured_as: ?capture.Wanted = null,

    pub const Outcome = union(enum) { response: *Record, failed: anyerror };
};

pub const Process = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    threaded: *std.Io.Threaded,
    /// Of what lives as long as the run and is made on the spec's thread.
    arena: std.heap.ArenaAllocator,
    dir_path: []const u8 = "",
    dir: ?std.Io.Dir = null,
    child: ?std.process.Child = null,
    /// Why the SUT's executable did not start, when `start` failed of that.
    not_started: ?anyerror = null,
    term: ?std.process.Child.Term = null,
    channels: []*Channel = &.{},
    inbox: Inbox,
    stderr_reading: ?std.Io.Future(void) = null,
    log: Log,
    tailing: ?std.Io.Future(void) = null,
    /// Ends `tail`, between two polls: canceled in a read it would leave a
    /// record half read, and `reap` reads on.
    tail_done: std.atomic.Value(bool) = .init(false),
    /// Where the SUT listens, for the `:real` http channel.
    port: u16 = 0,
    http_arena: std.heap.ArenaAllocator,
    requesting: ?std.Io.Future(void) = null,
    /// Every request that was forwarded. The list is the spec's thread's.
    forwards: std.ArrayList(*Forward) = .empty,

    /// Starts the SUT. On an error what was made so far is there for `stop`.
    pub fn start(self: *Process, options: Options) !void {
        const io = self.io;
        const arena = self.arena.allocator();
        self.port = try freePort(io);

        const environ = std.Io.Threaded.global_single_threaded.environ.process_environ;
        var map = try environ.createMap(self.gpa);
        defer map.deinit();

        const tmp = map.get("TMPDIR") orelse map.get("TEMP") orelse map.get("TMP") orelse "/tmp";
        var nonce: u64 = undefined;
        io.random(std.mem.asBytes(&nonce));
        self.dir_path = try std.fs.path.join(arena, &.{ tmp, try arena.print("kwspec-{x:0>16}", .{nonce}) });
        self.dir = try std.Io.Dir.cwd().createDirPathOpen(io, self.dir_path, .{ .open_options = .{ .iterate = true } });
        const config = try configText(arena, options, self.port);
        try self.dir.?.writeFile(io, .{ .sub_path = options.config_file, .data = config });

        // The SUT runs elsewhere, so a relative path is resolved here.
        const exe = std.Io.Dir.cwd().realPathFileAlloc(io, options.path, arena) catch |err| {
            self.not_started = err;
            return err;
        };

        var channels: std.ArrayList(*Channel) = .empty;
        var given: std.ArrayList(File) = .empty;
        for (options.channels) |spec| {
            if (spec.driver == .http) continue; // no fds: a socket
            var name_buf: [128]u8 = undefined;
            try self.open(&channels, &given, &map, spec, try tc.envName(&name_buf, spec.mount));
        }
        try self.open(&channels, &given, &map, .{ .name = "control", .driver = .control, .mount = "" }, tc.control_env);

        self.child = std.process.spawn(io, .{
            .argv = &.{exe},
            .cwd = .{ .dir = self.dir.? },
            .environ_map = &map,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .pipe,
            .inherit_files = given.items,
            .create_no_window = true,
        }) catch |err| {
            for (given.items) |f| f.close(io);
            self.not_started = err;
            return err;
        };
        // The SUT has its own now: a pipe ends when it closes them.
        for (given.items) |f| f.close(io);

        self.stderr_reading = try io.concurrent(readStderr, .{ self, self.child.?.stderr.? });
        for (self.channels) |ch| ch.reading = try io.concurrent(readChannel, .{ self, ch });
        self.log = .{ .gpa = self.gpa, .io = io, .dir = self.dir.? };
        self.tailing = try io.concurrent(tail, .{self});
    }

    /// Makes a channel's pipes, names the SUT's ends in `map` and starts the
    /// harness's recording.
    fn open(self: *Process, channels: *std.ArrayList(*Channel), given: *std.ArrayList(File), map: *std.process.Environ.Map, spec: ChannelSpec, env_name: []const u8) !void {
        const io = self.io;
        const arena = self.arena.allocator();
        const to_sut = try makePipe(self.threaded);
        const from_sut = try makePipe(self.threaded);
        const ch = try arena.create(Channel);
        ch.* = .{
            .spec = spec,
            .input = from_sut[0],
            .output = to_sut[1],
            .sut_input = to_sut[0],
            .sut_output = from_sut[1],
            .arena = .init(self.gpa),
        };
        try channels.append(arena, ch);
        self.channels = channels.items;
        try given.appendSlice(arena, &.{ ch.sut_input, ch.sut_output });
        var buf: [64]u8 = undefined;
        try map.put(env_name, try tc.fdsValue(&buf, ch.sut_input, ch.sut_output));
        switch (spec.driver) {
            .http_client => {
                ch.out = .{ .upstream = undefined };
                try ch.out.upstream.init(io, self.gpa, ch.output, .http_client);
            },
            .amqp => {
                ch.out = .{ .broker = undefined };
                try ch.out.broker.init(io, self.gpa, ch.output, .amqp);
            },
            .control => {
                ch.out = .{ .control = undefined };
                try ch.out.control.init(io, self.gpa, ch.output, .control);
            },
            .cron, .http => {}, // cron reads nothing
        }
    }

    /// Ends the SUT, if it still runs, and every task, and removes its
    /// directory.
    pub fn stop(self: *Process) void {
        const io = self.io;
        if (self.requesting) |*task| task.cancel(io);
        self.requesting = null;
        self.endForwards();
        self.endTail();
        if (self.term == null) self.crash();
        // The pipes end with it, so these return; `reap` closes the one of
        // its standard error, which must not be read then.
        if (self.stderr_reading) |*task| task.await(io);
        self.stderr_reading = null;
        if (self.child != null and self.term == null) _ = self.reap();
        self.child = null;
        for (self.channels) |ch| {
            if (ch.reading) |*task| task.await(io);
            ch.reading = null;
            ch.input.close(io);
            ch.output.close(io);
            switch (ch.out) {
                .none => {},
                inline else => |*out| out.deinit(),
            }
        }
        self.log.close();
        if (self.dir) |dir| {
            dir.close(io);
            self.dir = null;
            // A virus scanner may still hold a file of a process that just
            // ended.
            for (0..20) |_| {
                std.Io.Dir.cwd().deleteTree(io, self.dir_path) catch {
                    io.sleep(.fromMilliseconds(50), .awake) catch {};
                    continue;
                };
                break;
            } else std.log.warn("kwspec: could not remove {s}", .{self.dir_path});
        }
    }

    pub fn deinit(self: *Process) void {
        self.endForwards();
        for (self.forwards.items) |f| f.arena.deinit();
        for (self.channels) |ch| ch.arena.deinit();
        self.log.deinit();
        self.inbox.arrivals.deinit(self.gpa);
        self.inbox.logged.deinit(self.gpa);
        self.inbox.stderr.deinit(self.gpa);
        self.inbox.roots.deinit(self.gpa);
        self.http_arena.deinit();
        self.arena.deinit();
    }

    /// Waits for the exit the inbox reported, and reads the rest of the log.
    pub fn reap(self: *Process) std.process.Child.Term {
        if (self.term) |t| return t;
        self.term = self.child.?.wait(self.io) catch .{ .unknown = 0 };
        self.endTail();
        self.log.poll(.final) catch {};
        return self.term.?;
    }

    fn endTail(self: *Process) void {
        self.tail_done.store(true, .release);
        if (self.tailing) |*task| task.await(self.io);
        self.tailing = null;
    }

    /// Kills the SUT without waiting for it, as a crash would end it.
    pub fn crash(self: *Process) void {
        const child = self.child orelse return;
        const id = child.id orelse return;
        if (builtin.os.tag == .windows) {
            _ = std.os.windows.ntdll.NtTerminateProcess(id, @fromBackingInt(3));
        } else std.posix.kill(id, .KILL) catch {};
    }

    pub fn channel(self: *Process, driver: records.Driver, name: []const u8) ?*Channel {
        for (self.channels) |ch| {
            if (ch.spec.driver == driver and (driver == .control or std.mem.eql(u8, ch.spec.name, name))) return ch;
        }
        return null;
    }

    /// Waits until the inbox changes from `version`, or `until_ms`.
    pub fn waitChange(self: *Process, version: u64, until_ms: i64) void {
        const io = self.io;
        self.inbox.mutex.lockUncancelable(io);
        defer self.inbox.mutex.unlock(io);
        while (self.inbox.version == version) {
            const left = until_ms - nowMs(io);
            if (left <= 0) return;
            self.inbox.changed.waitTimeout(io, &self.inbox.mutex, .{ .duration = .{ .raw = .fromMilliseconds(left), .clock = .awake } }) catch return;
        }
    }

    /// A trace of the spec's own (§6.6), known before anything is sent in it.
    pub fn newRoot(self: *Process, spec: []const u8) !CorrelationID {
        const id: CorrelationID = .newSyntheticRoot(self.io, 0, CorrelationID.hash(spec));
        self.inbox.mutex.lockUncancelable(self.io);
        defer self.inbox.mutex.unlock(self.io);
        try self.inbox.roots.append(self.gpa, id);
        return id;
    }

    pub const Request = struct {
        channel: []const u8,
        method: []const u8,
        target: []const u8,
        headers: []const records.Pair,
        body: ?[]const u8,
        correlation: CorrelationID,
    };

    /// Sends `request` to the SUT's listener on a task of its own; the
    /// response arrives in the inbox, or `request_failed` says why not. On an
    /// error nothing is sent.
    pub fn sendRequest(self: *Process, request: Request) !void {
        self.endRequest();
        self.inbox.mutex.lockUncancelable(self.io);
        self.inbox.request_failed = null;
        self.inbox.refused = false;
        self.inbox.mutex.unlock(self.io);
        const method = std.meta.stringToEnum(std.http.Method, request.method) orelse return error.UnknownMethod;
        const url = try self.http_arena.allocator().print("http://127.0.0.1:{d}{s}", .{ self.port, request.target });
        _ = try std.Uri.parse(url);
        self.requesting = try self.io.concurrent(runRequest, .{ self, request, method, url });
    }

    pub fn endRequest(self: *Process) void {
        if (self.requesting) |*task| task.cancel(self.io);
        self.requesting = null;
    }

    /// Sends the request `r` of the SUT's to the origin `upstream` on a task of
    /// its own, which sets `outcome` and wakes who waits for the inbox. On an
    /// error nothing is sent.
    pub fn forward(self: *Process, r: *Record, upstream: []const u8, delay_ms: u64) !*Forward {
        const arena = self.arena.allocator();
        try self.forwards.ensureUnusedCapacity(arena, 1);
        const f = try arena.create(Forward);
        f.* = .{ .request = r, .upstream = upstream, .arena = .init(self.gpa), .since_ms = nowMs(self.io), .delay_ms = delay_ms };
        errdefer f.arena.deinit();
        const request = try forwarding.requestOf(f.arena.allocator(), upstream, r);
        f.task = try self.io.concurrent(runForward, .{ self, f, request });
        self.forwards.appendAssumeCapacity(f);
        return f;
    }

    fn runForward(self: *Process, f: *Forward, request: forwarding.Request) void {
        const got = forwarding.send(self.gpa, self.io, f.arena.allocator(), request, self.inbox.limit, &f.reached);
        // A response is held on this task, so that nothing else waits for it.
        // A failure is none, and is told at once. Canceled, the run is over.
        if (got) |_| self.hold(f.delay_ms) catch return else |_| {}
        self.inbox.mutex.lockUncancelable(self.io);
        defer self.inbox.mutex.unlock(self.io);
        if (got) |response| {
            self.inbox.held += response.size;
            f.outcome = .{ .response = response };
        } else |err| f.outcome = .{ .failed = err };
        // The harness holds it, as it does what the SUT sends (§8.4).
        if (self.inbox.held > self.inbox.limit or got == error.StreamTooLong) self.inbox.overflowed = true;
        self.inbox.change(self.io);
    }

    /// Waits `ms` at least: one sleep of the system's may end early.
    fn hold(self: *Process, ms: u64) std.Io.Cancelable!void {
        if (ms == 0) return;
        // `nowMs` rounds down, so one more. No run lasts `maxInt(i32)` ms.
        const until = nowMs(self.io) + @as(i64, @intCast(@min(ms, std.math.maxInt(i32)))) + 1;
        while (true) {
            const left = until - nowMs(self.io);
            if (left <= 0) return;
            try self.io.sleep(.fromMilliseconds(left), .awake);
        }
    }

    /// What became of `f`, null while the upstream has not responded.
    pub fn outcomeOf(self: *Process, f: *const Forward) ?Forward.Outcome {
        self.inbox.mutex.lockUncancelable(self.io);
        defer self.inbox.mutex.unlock(self.io);
        return f.outcome;
    }

    fn endForwards(self: *Process) void {
        for (self.forwards.items) |f| {
            if (f.task) |*task| task.cancel(self.io);
            f.task = null;
        }
    }

    fn runRequest(self: *Process, request: Request, method: std.http.Method, url: []const u8) void {
        const io = self.io;
        while (true) {
            const record = self.exchange(request, method, url) catch |err| switch (err) {
                // It has not opened its listener yet. The `send` gives up,
                // and the exit of a SUT that never will is seen.
                error.ConnectionRefused => {
                    self.setRefused(true);
                    io.sleep(.fromMilliseconds(20), .awake) catch return;
                    continue;
                },
                else => {
                    self.inbox.mutex.lockUncancelable(io);
                    defer self.inbox.mutex.unlock(io);
                    self.inbox.request_failed = err;
                    self.inbox.change(io);
                    return;
                },
            };
            _ = self.inbox.put(io, self.gpa, record) catch {};
            return;
        }
    }

    fn setRefused(self: *Process, refused: bool) void {
        self.inbox.mutex.lockUncancelable(self.io);
        defer self.inbox.mutex.unlock(self.io);
        self.inbox.refused = refused;
    }

    fn exchange(self: *Process, request: Request, method: std.http.Method, url: []const u8) !*Record {
        const io = self.io;
        const arena = self.http_arena.allocator();
        var client: std.http.Client = .{ .allocator = self.gpa, .io = io };
        defer client.deinit();
        const id_text = try arena.print("{f}", .{request.correlation});
        var extra: std.ArrayList(std.http.Header) = .empty;
        try extra.append(arena, .{ .name = "x-correlation-id", .value = id_text });
        for (request.headers) |h| try extra.append(arena, .{ .name = h.name, .value = h.value });

        var req = try client.request(method, try std.Uri.parse(url), .{
            .redirect_behavior = .unhandled,
            .keep_alive = false,
            .extra_headers = extra.items,
            .headers = .{ .accept_encoding = .omit },
        });
        defer req.deinit();
        self.setRefused(false); // it is connected
        if (request.body) |body| {
            try req.sendBodyComplete(try arena.dupe(u8, body));
        } else try req.sendBodiless();
        var response = try req.receiveHead(&.{});

        const record = try arena.create(Record);
        var headers: std.ArrayList(records.Pair) = .empty;
        var it = response.head.iterateHeaders();
        while (it.next()) |h| try headers.append(arena, .{ .name = try arena.dupe(u8, h.name), .value = try arena.dupe(u8, h.value) });
        const status = @backingInt(response.head.status);
        const body = response.reader(&.{}).allocRemaining(arena, .unlimited) catch |err| switch (err) {
            error.ReadFailed => return response.bodyErr() orelse err,
            else => return err,
        };
        // What it answers, for the predicates of the driver module.
        var fields: records.Fields = .{ .arena = arena };
        try fields.add("method", try arena.dupe(u8, request.method));
        try fields.addPath(url);
        record.* = .{
            .channel = request.channel,
            .driver = .http,
            .op = "response",
            .correlation = request.correlation,
            .fields = fields.list.items,
            .headers = headers.items,
            .status = status,
            .body = body,
            .size = body.len,
        };
        return record;
    }

    fn readStderr(self: *Process, file: File) void {
        const io = self.io;
        var buf: [1024]u8 = undefined;
        while (true) {
            const n = file.readStreaming(io, &.{&buf}) catch break;
            if (n == 0) break;
            self.inbox.mutex.lockUncancelable(io);
            defer self.inbox.mutex.unlock(io);
            const text = &self.inbox.stderr;
            text.appendSlice(self.gpa, buf[0..n]) catch {};
            if (text.items.len > 2 * Inbox.stderr_kept)
                text.replaceRangeAssumeCapacity(0, redact.cutBefore(text.items, text.items.len - Inbox.stderr_kept), &.{});
        }
        self.inbox.mutex.lockUncancelable(io);
        defer self.inbox.mutex.unlock(io);
        self.inbox.exited = true;
        self.inbox.change(io);
    }

    /// Reads `ch` to its end, or until what comes cannot be read.
    pub fn readChannel(self: *Process, ch: *Channel) void {
        var cannot_be: []const u8 = "read";
        const result = self.readRecords(ch, &cannot_be);
        const io = self.io;
        self.inbox.mutex.lockUncancelable(io);
        defer self.inbox.mutex.unlock(io);
        if (result) {
            // The others may end: the harness waits for no reply on them.
            if (ch.spec.driver != .control) return;
            self.inbox.control_ended = true;
        } else |err| {
            if (self.inbox.broken == null) self.inbox.broken = .{ .channel = ch.spec.name, .cannot_be = cannot_be, .err = err };
        }
        self.inbox.change(io);
    }

    /// Puts the records of `ch` in the inbox until it ends. On an error
    /// `cannot_be` is what the last one cannot be.
    fn readRecords(self: *Process, ch: *Channel, cannot_be: *[]const u8) !void {
        const arena = ch.arena.allocator();
        const stream = try arena.create(tc.FrameStream);
        stream.init(self.io, ch.input);
        stream.header(ch.spec.driver.wireName()) catch |err| switch (err) {
            // It never used the channel (AMQP's fds open with the first
            // publish).
            error.EndOfStream => return if (stream.file_reader.pos == 0) {} else error.TruncatedRecording,
            else => return err,
        };
        while (try stream.next(arena)) |frame| {
            const record = try records.decode(arena, ch.spec.driver, ch.spec.name, frame) orelse continue;
            // Read on when the harness holds too much, so that the SUT is
            // not blocked: the run has failed (§8.4), and says so.
            if (!try self.inbox.put(self.io, self.gpa, record)) continue;
            if (ch.out == .broker) records.confirm(&ch.out.broker, record) catch |err| {
                cannot_be.* = "confirmed";
                return err;
            };
        }
    }

    fn tail(self: *Process) void {
        while (!self.tail_done.load(.acquire)) {
            self.log.poll(.live) catch |err| {
                std.log.warn("kwspec: reading the SUT's KWEV log: {t}", .{err});
                return;
            };
            if (self.log.fresh.items.len > 0) {
                self.inbox.mutex.lockUncancelable(self.io);
                defer self.inbox.mutex.unlock(self.io);
                for (self.log.fresh.items) |id| {
                    if (!Inbox.restarts(self.inbox.roots.items, .{ .event = id })) continue;
                    self.inbox.logged.append(self.gpa, nowMs(self.io)) catch |err| {
                        std.log.warn("kwspec: reading the SUT's KWEV log: {t}", .{err});
                        return;
                    };
                    break;
                }
                self.log.fresh.clearRetainingCapacity();
            }
            self.io.sleep(.fromMilliseconds(poll_ms), .awake) catch return;
        }
    }

    const poll_ms = 25;
};

/// The SUT's KWEV log (§5.5): a file for each of its consumer threads, in
/// `kwev/` of its directory, followed record by record.
const Log = struct {
    gpa: std.mem.Allocator = undefined,
    io: std.Io = undefined,
    dir: ?std.Io.Dir = null,
    files: std.ArrayList(Followed) = .empty,
    /// The correlation id of each record read since they were last taken.
    fresh: std.ArrayList(?CorrelationID) = .empty,
    /// The last record read, as a report shows it.
    last: std.ArrayList(u8) = .empty,

    const Followed = struct { name: []const u8, file: File, tail: *kwev.Tail };

    fn poll(self: *Log, mode: kwev.Tail.Mode) !void {
        const dir = self.dir orelse return;
        self.discover(dir) catch |err| switch (err) {
            error.FileNotFound => {}, // no log yet
            else => return err,
        };
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        for (self.files.items) |f| {
            // One of a SUT that was stopped at once: a last read would say
            // that it is no log, and leave out the others.
            if (mode == .final and !begun(self.io, f.file)) continue;
            while (try f.tail.next(scratch.allocator(), mode)) |item| {
                const event = switch (item) {
                    .record => |r| r,
                    else => continue,
                };
                try self.fresh.append(self.gpa, try kwev.tools.inspection.recordCid(scratch.allocator(), event.properties));
                self.last.clearRetainingCapacity();
                try self.last.print(self.gpa, "event {d} {f} {s}", .{
                    event.event_id, redact.Start{ .text = event.data, .most = 512 }, event.properties,
                });
            }
        }
    }

    /// Whether the recorder has written the start of `file`, "KWEV", whose
    /// bytes are 0 until then. Not its first byte, which the recorder locks.
    fn begun(io: std.Io, file: File) bool {
        var second: [1]u8 = .{0};
        _ = file.readPositionalAll(io, &second, 1) catch return false;
        return second[0] != 0;
    }

    /// Follows the files it does not follow yet. The recorder renames one
    /// when it is full (`.part` goes), which the open file does not notice.
    fn discover(self: *Log, dir: std.Io.Dir) !void {
        var logs = try dir.openDir(self.io, "kwev", .{ .iterate = true });
        defer logs.close(self.io);
        var it = logs.iterate();
        while (try it.next(self.io)) |entry| {
            const name = std.mem.cutSuffix(u8, entry.name, ".part") orelse entry.name;
            if (std.mem.find(u8, name, "-thread-") == null or self.follows(name)) continue;
            const file = logs.openFile(self.io, entry.name, .{}) catch |err| switch (err) {
                error.FileNotFound => continue, // renamed since: next time
                else => return err,
            };
            errdefer file.close(self.io);
            const t = try self.gpa.create(kwev.Tail);
            errdefer self.gpa.destroy(t);
            t.* = .init(self.gpa, self.io, file);
            const own = try self.gpa.dupe(u8, name);
            errdefer self.gpa.free(own);
            try self.files.append(self.gpa, .{ .name = own, .file = file, .tail = t });
        }
    }

    fn follows(self: *const Log, name: []const u8) bool {
        for (self.files.items) |f| if (std.mem.eql(u8, f.name, name)) return true;
        return false;
    }

    /// Lets the files go, so that they can be removed. `last` stays.
    fn close(self: *Log) void {
        for (self.files.items) |f| {
            f.tail.deinit();
            self.gpa.destroy(f.tail);
            f.file.close(self.io);
            self.gpa.free(f.name);
        }
        self.files.deinit(self.gpa);
        self.files = .empty;
        self.dir = null;
    }

    fn deinit(self: *Log) void {
        self.fresh.deinit(self.gpa);
        self.last.deinit(self.gpa);
    }
};

/// The SUT's config file: `settings` in their order, and what the harness
/// decides: where the KWEV log and the listener are.
fn configText(arena: std.mem.Allocator, options: Options, port: u16) ![]const u8 {
    var root: std.json.Value = .{ .object = .empty };
    for (options.settings) |s| {
        const value = std.json.parseFromSliceLeaky(std.json.Value, arena, s.json, .{}) catch return error.InvalidSetting;
        try setPath(arena, &root, s.path, value);
    }
    try setPath(arena, &root, "server.kwev.base_dir", .{ .string = "kwev" });
    for (options.channels) |ch| if (ch.driver == .http) {
        try setPath(arena, &root, try arena.print("driver.{s}.host", .{ch.mount}), .{ .string = "127.0.0.1" });
        try setPath(arena, &root, try arena.print("driver.{s}.port", .{ch.mount}), .{ .integer = port });
    };
    return arena.print("{f}", .{std.json.fmt(root, .{ .whitespace = .indent_2 })});
}

/// Sets the member at `path`, dotted, of `root`, making the objects above it.
fn setPath(arena: std.mem.Allocator, root: *std.json.Value, path: []const u8, value: std.json.Value) !void {
    var at = root;
    var names = std.mem.splitScalar(u8, path, '.');
    while (names.next()) |name| {
        if (at.* != .object) return error.InvalidSetting;
        const slot = try at.object.getOrPut(arena, name);
        const is_last = names.peek() == null;
        if (!slot.found_existing) slot.value_ptr.* = if (is_last) .null else .{ .object = .empty };
        at = slot.value_ptr;
    }
    at.* = value;
}

/// A port nothing listens on (until someone else takes it).
fn freePort(io: std.Io) !u16 {
    const any: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try any.listen(io, .{});
    defer listener.deinit(io);
    return listener.socket.address.getPort();
}

/// A pipe as two files: `[0]` reads what `[1]` writes, both blocking. The
/// child inherits neither unless it is given it (`inherit_files`).
fn makePipe(threaded: *std.Io.Threaded) ![2]File {
    if (builtin.os.tag == .windows) {
        const handles = try threaded.windowsCreatePipe(.{
            .server = .{ .mode = .{ .IO = .SYNCHRONOUS_NONALERT } },
            .client = .{ .mode = .{ .IO = .SYNCHRONOUS_NONALERT } },
            .outbound = true,
            .quota = 64 << 10,
        });
        return .{
            .{ .handle = handles[1], .flags = .{ .nonblocking = false } },
            .{ .handle = handles[0], .flags = .{ .nonblocking = false } },
        };
    }
    const fds = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    return .{
        .{ .handle = fds[0], .flags = .{ .nonblocking = false } },
        .{ .handle = fds[1], .flags = .{ .nonblocking = false } },
    };
}

// ---------------------------------------------------------------------------

const testing = std.testing;

test "the config file holds the suite's settings, the spec's over them, and the harness's" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const text = try configText(arena.allocator(), .{
        .path = "",
        .config_file = "",
        .channels = &.{.{ .name = "public", .driver = .http, .mount = "public" }},
        .settings = &.{
            .{ .path = "driver.upstream.timeout_ms", .json = "5000" },
            .{ .path = "driver.upstream.base_uri", .json = "\"http://up\"" },
            .{ .path = "driver.upstream.timeout_ms", .json = "300" },
        },
    }, 4242);
    const Config = struct {
        server: struct { kwev: struct { base_dir: []const u8 } },
        driver: struct {
            upstream: struct { timeout_ms: u32, base_uri: []const u8 },
            public: struct { host: []const u8, port: u16 },
        },
    };
    const got = try std.json.parseFromSliceLeaky(Config, arena.allocator(), text, .{});
    try testing.expectEqual(300, got.driver.upstream.timeout_ms);
    try testing.expectEqualStrings("http://up", got.driver.upstream.base_uri);
    try testing.expectEqual(4242, got.driver.public.port);
    try testing.expectEqualStrings("kwev", got.server.kwev.base_dir);

    const bad = [_]Setting{ .{ .path = "a", .json = "nope" }, .{ .path = "server.kwev", .json = "1" } };
    for (bad) |s| {
        try testing.expectError(error.InvalidSetting, configText(arena.allocator(), .{ .path = "", .config_file = "", .channels = &.{}, .settings = &.{s} }, 1));
    }
}

test "the log of a SUT that was stopped before it wrote any has no record, and is no error" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "kwev", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "kwev/sut-thread-1.kwev.part", .data = &@as([64]u8, @splat(0)) });
    try tmp.dir.writeFile(io, .{ .sub_path = "kwev/sut-thread-2.kwev.part", .data = "" });
    var log: Log = .{ .gpa = testing.allocator, .io = io, .dir = tmp.dir };
    defer log.deinit();
    defer log.close();
    try log.poll(.live);
    try log.poll(.final);
    try testing.expectEqual(2, log.files.items.len);
    try testing.expectEqual(0, log.fresh.items.len);
}

test "what restarts the settle period: the spec's traces, all before its first send, AMQP's housekeeping never" {
    const io = testing.io;
    const root: CorrelationID = .newSyntheticRoot(io, 0, 1);
    const own = root.hop(io, 2);
    const other: CorrelationID = .newRoot(io, 0, 1);
    for ([_]struct { ?CorrelationID, bool, bool }{
        // Its correlation; whether it does before the first send, and after.
        .{ own, true, true },
        .{ other, true, false },
        .{ null, true, false },
    }) |case| {
        const id, const before, const after = case;
        for ([_]struct { []const CorrelationID, bool }{ .{ &.{}, before }, .{ &.{ .newSyntheticRoot(io, 0, 1), root }, after } }) |sent| {
            const roots, const want = sent;
            try testing.expectEqual(want, Inbox.restarts(roots, .{ .event = id }));
            for ([_]struct { records.Driver, []const u8 }{ .{ .http, "response" }, .{ .http_client, "request" }, .{ .cron, "scheduled" }, .{ .amqp, "publish" } }) |r| {
                try testing.expectEqual(want, Inbox.restarts(roots, .{ .record = &.{ .channel = "", .driver = r[0], .op = r[1], .correlation = id } }));
            }
            for ([_][]const u8{ "open_channel", "close_channel", "declare_ephemeral_queue", "declare_durable_queue", "bind", "unbind", "ack", "nack" }) |op| {
                try testing.expect(!Inbox.restarts(roots, .{ .record = &.{ .channel = "", .driver = .amqp, .op = op, .correlation = id } }));
            }
        }
    }
}

test "past its limit the inbox takes no record, and says so" {
    var inbox: Inbox = .{ .limit = 100 };
    defer inbox.arrivals.deinit(testing.allocator);
    var record: Record = .{ .channel = "amqp", .driver = .amqp, .op = "publish", .correlation = null, .size = 60 };
    try testing.expect(try inbox.put(testing.io, testing.allocator, &record));
    try testing.expect(!inbox.overflowed);
    try testing.expect(!try inbox.put(testing.io, testing.allocator, &record));
    try testing.expect(inbox.overflowed);
    try testing.expectEqual(1, inbox.arrivals.items.len);
    try testing.expectEqual(2, inbox.version);
}
