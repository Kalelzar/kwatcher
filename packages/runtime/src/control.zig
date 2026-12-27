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

//! The control channel (KWSPEC design §5.4): RPCs from a test harness to the
//! SUT's runtime over one fd pair. It exists only in a test-client build
//! (`-Dtest-client`); `Endpoint` is the swap, and in a production build it
//! does nothing.
//!
//! ## The fds
//!
//! `KW_TEST_CONTROL=<read>,<write>` in the SUT's environment, as a test
//! client's `KW_TEST_CLIENT_<KEY>` (kw-core `KWRC.md`, "Test clients"):
//! `<read>` is the fd the SUT reads the harness's calls from, `<write>` the
//! one it writes its replies to. The server owns both. A test-client build
//! without the variable fails `Server.init` (`error.TestClientFdsMissing`).
//!
//! Lifetime: the end of the harness's stream ends the SUT (design §5.4), so
//! a harness that dies leaves none running. When the stream ends, before its
//! header or after it, or can no longer be served, the server shuts down as
//! on a `.shutdown` event: END routes run, the shutdown is recorded and
//! `Server.start` returns. `Live.stop`, on the server's own shutdown, is not
//! such an end.
//!
//! ## The framing
//!
//! Each direction is one KWRC v4 recording naming the driver `control`
//! (`Ops`). The harness writes `call` records, the SUT answers each with one
//! `reply`, in order:
//!
//! - `call`: RPC name `str`, argument count `u32`, the arguments (`str`
//!   each). Its correlation id is the RPC's: for `inject`, the id the
//!   injected event carries.
//! - `reply`: answering span `u64` (the span of the call's correlation id;
//!   0 when the id isn't a `CorrelationID` of this build), outcome `str`,
//!   value count `u32`, the values (`str` each). It carries the call's
//!   correlation id.
//!
//! An RPC is a name and string arguments, and a reply an outcome and string
//! values, so a new RPC (clock mocks, in-flight counts, ...) is a new name
//! with no new op or field: a SUT that doesn't know it answers
//! `unknown-rpc`. Records of other ops are skipped by their length, as
//! anywhere in KWRC.
//!
//! ## RPCs
//!
//! - `inject DRIVER EVENT` (correlation: the event's): puts DRIVER's event
//!   EVENT on the queue now, carrying the call's correlation id (the
//!   harness's synthetic trace), as the driver itself would. The mount whose
//!   key is DRIVER must declare `inject(name, CorrelationID) !void` (cron:
//!   EVENT is `tick:NAME` for a route job, `fire:ID` for a dynamic job).
//!   Outcomes: `ok`,
//!   `unknown-event` (no such mount, a mount that takes no injection, or no
//!   such event; `error.UnknownEvent`), `backpressure` (the queue is full;
//!   `error.QueueFull`), `failed` (any other error; its name is the value).
//!
//! Any RPC: `unknown-rpc` (the value is the name), `bad-arguments` (another
//! number of arguments, more than `max_args`, a field that runs past its
//! record, or a correlation id that is unset or not this build's width).

const std = @import("std");
const core = @import("kw-core");
const tc = core.test_client;
const CorrelationID = core.correlation.CorrelationID;
const File = std.Io.File;

const log = std.log.scoped(.control);

/// Whether this build has the control channel.
pub const enabled = @import("build_config").test_client;

/// The driver the channel's recordings name.
pub const driver_name = "control";

pub const Ops = enum(u16) {
    unknown = 0,
    call = 1,
    reply = 2,
};

pub const Recorder = core.recorder.Recorder(Ops);

/// The outcomes a reply names; the tag is the text on the wire.
pub const Outcome = enum {
    ok,
    @"unknown-event",
    backpressure,
    @"unknown-rpc",
    @"bad-arguments",
    failed,
};

/// The most arguments a call may have, and values a reply.
pub const max_args = 16;

/// The channel of this build: `Live` in a test-client build, `Absent` in a
/// production one. Both have `open`, `start`, `stop` and `deinit`.
pub const Endpoint = if (enabled) Live else Absent;

/// The production build: no channel, and the environment is not read.
pub const Absent = struct {
    pub fn open(io: std.Io, allocator: std.mem.Allocator, environ: *const std.process.Environ.Map) !Absent {
        _ = io;
        _ = allocator;
        _ = environ;
        return .{};
    }
    pub fn start(self: *Absent, target: anytype) !void {
        _ = self;
        _ = target;
    }
    pub fn stop(self: *Absent) void {
        _ = self;
    }
    pub fn deinit(self: *Absent) void {
        _ = self;
    }
};

/// The test-client build: the channel on the fds `KW_TEST_CONTROL` names.
pub const Live = struct {
    channel: *Channel,
    serving: ?std.Io.Future(void) = null,

    /// Takes the fds the environment names. `allocator` must be
    /// thread-safe.
    pub fn open(io: std.Io, allocator: std.mem.Allocator, environ: *const std.process.Environ.Map) !Live {
        const files = tc.fromEnviron(environ, tc.control_env) catch |e| {
            log.warn("control channel: {s}=<read>,<write> is missing or malformed ({t})", .{ tc.control_env, e });
            return e;
        };
        return .{ .channel = try Channel.create(io, allocator, files[0], files[1]) };
    }

    /// Serves the harness's calls against `target` (`*Server`) on a task of
    /// its own, until `stop` or the end of the harness's stream, which ends
    /// the SUT (`target.controlEnded()`).
    pub fn start(self: *Live, target: anytype) !void {
        std.debug.assert(self.serving == null);
        self.serving = try self.channel.io.concurrent(Serving(@TypeOf(target)).run, .{ self.channel, target });
    }

    /// Stops serving (a call being answered is canceled with it).
    pub fn stop(self: *Live) void {
        if (self.serving) |*task| task.cancel(self.channel.io);
        self.serving = null;
    }

    pub fn deinit(self: *Live) void {
        self.stop();
        self.channel.destroy();
    }
};

fn Serving(comptime Target: type) type {
    return struct {
        fn run(channel: *Channel, target: Target) void {
            const ended = "control channel: the harness's stream ended; shutting down";
            if (channel.serve(target)) {
                log.info(ended, .{});
            } else |e| switch (e) {
                // `Live.stop`: the server is already shutting down.
                error.Canceled => return,
                // The harness ended its stream before its header.
                error.EndOfStream => log.info(ended, .{}),
                else => log.warn("control channel: serving stopped: {t}; shutting down", .{e}),
            }
            target.controlEnded();
        }
    };
}

/// The SUT's side of the channel: reads calls, writes replies. One task
/// serves it, so nothing here is locked.
pub const Channel = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    input: File,
    output: File,
    stream: tc.FrameStream,
    out_buffer: [4096]u8,
    out_writer: File.Writer,
    recorder: Recorder,

    /// Takes over `input` (the harness's calls) and `output` (the
    /// replies): they are closed by `destroy`, or here when this fails.
    /// Writes the replies' recording header.
    pub fn create(io: std.Io, allocator: std.mem.Allocator, input: File, output: File) !*Channel {
        errdefer {
            input.close(io);
            output.close(io);
        }
        const self = try allocator.create(Channel);
        errdefer allocator.destroy(self);
        self.* = .{
            .io = io,
            .allocator = allocator,
            .input = input,
            .output = output,
            .stream = undefined,
            .out_buffer = undefined,
            .out_writer = undefined,
            .recorder = undefined,
        };
        self.stream.init(io, input);
        self.out_writer = output.writerStreaming(io, &self.out_buffer);
        self.recorder = try Recorder.init(io, allocator, &self.out_writer.interface, driver_name);
        errdefer self.recorder.deinit();
        try self.out_writer.interface.flush();
        return self;
    }

    pub fn destroy(self: *Channel) void {
        self.input.close(self.io);
        self.output.close(self.io);
        self.recorder.deinit();
        self.allocator.destroy(self);
    }

    /// Answers calls until the harness's stream ends (returns) or breaks
    /// (its error). `target.inject(driver, event, correlation)` serves
    /// `inject`.
    pub fn serve(self: *Channel, target: anytype) !void {
        try self.stream.header(driver_name);
        while (true) {
            const frame = try self.stream.next(self.allocator) orelse return;
            defer self.allocator.free(frame);
            var r = tc.frameReader(Ops, frame, self.allocator);
            const record = try r.next() orelse continue; // an op this build doesn't know
            switch (record.op) {
                .call => try self.answer(&r, record.correlation, target),
                .reply, .unknown => log.warn("control channel: a {t} record from the harness; only calls are served", .{record.op}),
            }
        }
    }

    fn answer(self: *Channel, r: anytype, correlation: []const u8, target: anytype) !void {
        const id = correlationOf(correlation);
        const span: u64 = if (id) |i| i.span_id else 0;
        var args_buf: [max_args][]const u8 = undefined;
        const name, const args = readCall(r, &args_buf) catch {
            return self.reply(correlation, span, .@"bad-arguments", &.{});
        };
        if (std.mem.eql(u8, name, "inject")) {
            if (args.len != 2 or id == null) return self.reply(correlation, span, .@"bad-arguments", &.{});
            target.inject(args[0], args[1], id.?) catch |e| {
                // Any target's error set: compare as `anyerror`.
                const err: anyerror = e;
                return switch (err) {
                    // `Live.stop`: answered as `failed` it would be lost, and
                    // `stop` would wait for the harness.
                    error.Canceled => err,
                    error.UnknownEvent => self.reply(correlation, span, .@"unknown-event", &.{}),
                    error.QueueFull => self.reply(correlation, span, .backpressure, &.{}),
                    else => self.reply(correlation, span, .failed, &.{@errorName(err)}),
                };
            };
            return self.reply(correlation, span, .ok, &.{});
        }
        return self.reply(correlation, span, .@"unknown-rpc", &.{name});
    }

    fn reply(self: *Channel, correlation: []const u8, span: u64, outcome: Outcome, values: []const []const u8) !void {
        try writeReply(&self.recorder, correlation, span, @tagName(outcome), values);
        try self.out_writer.interface.flush();
    }
};

/// A call's name and arguments, the arguments in `buf`; borrowed from the
/// record. `error.InvalidRecording` when they run past it, `error.TooMany`
/// past `buf`.
fn readCall(r: anytype, buf: *[max_args][]const u8) !struct { []const u8, []const []const u8 } {
    const name = try r.str();
    const count = try r.int(u32);
    if (count > buf.len) return error.TooMany;
    for (buf[0..count]) |*a| a.* = try r.str();
    return .{ name, buf[0..count] };
}

/// A `CorrelationID` when `bytes` are one of this build's width and not
/// unset.
pub fn correlationOf(bytes: []const u8) ?CorrelationID {
    const Bytes = @typeInfo(@TypeOf(CorrelationID.toBytes)).@"fn".return_type.?;
    if (bytes.len != @sizeOf(Bytes)) return null;
    const id = CorrelationID.fromBytes(bytes[0..@sizeOf(Bytes)].*);
    return if (id.isUnset()) null else id;
}

pub fn writeCall(rec: *Recorder, correlation: []const u8, name: []const u8, args: []const []const u8) !void {
    try rec.begin(.call, correlation);
    try rec.str(name);
    try rec.int(u32, std.math.cast(u32, args.len) orelse return error.FieldTooLong);
    for (args) |a| try rec.str(a);
    try rec.end();
}

pub fn writeReply(rec: *Recorder, correlation: []const u8, span: u64, outcome: []const u8, values: []const []const u8) !void {
    try rec.begin(.reply, correlation);
    try rec.int(u64, span);
    try rec.str(outcome);
    try rec.int(u32, std.math.cast(u32, values.len) orelse return error.FieldTooLong);
    for (values) |v| try rec.str(v);
    try rec.end();
}

// ---------------------------------------------------------------------------
// The harness's side, for tests (here, the server's and the drivers').

/// A reply as the harness reads it; its slices borrow `frame`.
pub const Reply = struct {
    frame: []u8,
    correlation: []const u8,
    span: u64,
    /// Null for an outcome this build doesn't name.
    outcome: ?Outcome,
    values: []const []const u8,
    values_buf: [max_args][]const u8,

    pub fn deinit(self: *const Reply, allocator: std.mem.Allocator) void {
        allocator.free(self.frame);
    }
};

/// A harness on two pipes: it writes calls and reads the replies.
/// `sut_input`/`sut_output` are the SUT's ends, which the SUT takes over
/// (`fdsValue` names them for its environment).
pub const Harness = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    sut_input: File,
    sut_output: File,
    to_sut: ?File,
    from_sut: File,
    stream: tc.FrameStream,
    header_read: bool = false,
    buffer: [4096]u8,
    writer: File.Writer,
    recorder: Recorder,

    /// Initialises in place and writes the calls' recording header.
    pub fn init(self: *Harness, io: std.Io, allocator: std.mem.Allocator) !void {
        const calls = try tc.testPipe();
        const replies = try tc.testPipe();
        self.* = .{
            .io = io,
            .allocator = allocator,
            .sut_input = calls[0],
            .sut_output = replies[1],
            .to_sut = calls[1],
            .from_sut = replies[0],
            .stream = undefined,
            .buffer = undefined,
            .writer = undefined,
            .recorder = undefined,
        };
        self.stream.init(io, self.from_sut);
        self.writer = calls[1].writerStreaming(io, &self.buffer);
        self.recorder = try Recorder.init(io, allocator, &self.writer.interface, driver_name);
        try self.writer.interface.flush();
    }

    /// Closes the harness's ends (the SUT's are its own).
    pub fn deinit(self: *Harness) void {
        self.close();
        self.from_sut.close(self.io);
        self.recorder.deinit();
    }

    /// Ends the harness's stream of calls.
    pub fn close(self: *Harness) void {
        if (self.to_sut) |f| f.close(self.io);
        self.to_sut = null;
    }

    /// The SUT's ends as `KW_TEST_CONTROL` names them.
    pub fn fdsValue(self: *const Harness, buf: []u8) ![]const u8 {
        return tc.fdsValue(buf, self.sut_input, self.sut_output);
    }

    /// Writes a call.
    pub fn send(self: *Harness, correlation: []const u8, name: []const u8, args: []const []const u8) !void {
        try writeCall(&self.recorder, correlation, name, args);
        try self.writer.interface.flush();
    }

    /// The next reply (free it with `deinit`).
    pub fn reply(self: *Harness) !Reply {
        if (!self.header_read) {
            try self.stream.header(driver_name);
            self.header_read = true;
        }
        while (true) {
            const frame = try self.stream.next(self.allocator) orelse return error.EndOfStream;
            errdefer self.allocator.free(frame);
            var r = tc.frameReader(Ops, frame, self.allocator);
            const record = try r.next() orelse {
                self.allocator.free(frame);
                continue;
            };
            if (record.op != .reply) return error.NotAReply;
            var out: Reply = .{
                .frame = frame,
                .correlation = record.correlation,
                .span = try r.int(u64),
                .outcome = std.meta.stringToEnum(Outcome, try r.str()),
                .values = &.{},
                .values_buf = undefined,
            };
            const count = try r.int(u32);
            if (count > max_args) return error.TooMany;
            for (out.values_buf[0..count]) |*v| v.* = try r.str();
            out.values = out.values_buf[0..count];
            return out;
        }
    }

    /// A call and its reply, which must answer it (its correlation id and
    /// span).
    pub fn call(self: *Harness, correlation: CorrelationID, name: []const u8, args: []const []const u8) !Reply {
        const id = correlation.toBytes();
        try self.send(&id, name, args);
        const got = try self.reply();
        errdefer got.deinit(self.allocator);
        if (!std.mem.eql(u8, &id, got.correlation) or got.span != correlation.span_id) return error.ReplyToAnotherCall;
        return got;
    }

    /// `inject DRIVER EVENT` with `correlation`; its outcome.
    pub fn inject(self: *Harness, driver: []const u8, event: []const u8, correlation: CorrelationID) !Outcome {
        const got = try self.call(correlation, "inject", &.{ driver, event });
        defer got.deinit(self.allocator);
        return got.outcome orelse error.UnknownOutcome;
    }
};

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

/// Stands in for a server: knows the event `cron tick`, is full for `cron
/// full`, fails `cron broken`, is canceled in `cron canceled`, and remembers
/// what it was given.
const FakeServer = struct {
    driver: [16]u8 = undefined,
    driver_len: usize = 0,
    correlation: CorrelationID = .unset,
    calls: usize = 0,

    pub fn inject(self: *FakeServer, driver: []const u8, event: []const u8, correlation: CorrelationID) !void {
        self.calls += 1;
        @memcpy(self.driver[0..driver.len], driver);
        self.driver_len = driver.len;
        self.correlation = correlation;
        if (!std.mem.eql(u8, driver, "cron")) return error.UnknownEvent;
        if (std.mem.eql(u8, event, "tick")) return;
        if (std.mem.eql(u8, event, "full")) return error.QueueFull;
        if (std.mem.eql(u8, event, "broken")) return error.Broken;
        if (std.mem.eql(u8, event, "canceled")) return error.Canceled;
        return error.UnknownEvent;
    }
};

const Served = struct {
    fn run(channel: *Channel, target: *FakeServer) anyerror!void {
        return channel.serve(target);
    }
};

test "inject answers ok, unknown-event, backpressure or failed, echoing the call's correlation id and span" {
    const io = testing.io;
    var h: Harness = undefined;
    try h.init(io, testing.allocator);
    defer h.deinit();
    const channel = try Channel.create(io, testing.allocator, h.sut_input, h.sut_output);
    defer channel.destroy();
    var fake: FakeServer = .{};
    var task = try io.concurrent(Served.run, .{ channel, &fake });
    var pending = true;
    defer if (pending) task.cancel(io) catch {};

    const id = CorrelationID.newSyntheticRoot(io, 0, CorrelationID.hash("harness"));
    try testing.expectEqual(Outcome.ok, try h.inject("cron", "tick", id));
    // The event is the harness's: its id as sent, synthetic flag included.
    try testing.expectEqual(id, fake.correlation);
    try testing.expect(fake.correlation.isSynthetic());
    try testing.expectEqualStrings("cron", fake.driver[0..fake.driver_len]);

    try testing.expectEqual(Outcome.@"unknown-event", try h.inject("cron", "nope", id));
    try testing.expectEqual(Outcome.@"unknown-event", try h.inject("amqp", "tick", id));
    try testing.expectEqual(Outcome.backpressure, try h.inject("cron", "full", id));
    {
        const got = try h.call(id, "inject", &.{ "cron", "broken" });
        defer got.deinit(testing.allocator);
        try testing.expectEqual(Outcome.failed, got.outcome.?);
        try testing.expectEqualStrings("Broken", got.values[0]);
    }

    // The harness ends its stream: serving ends without an error.
    h.close();
    pending = false;
    try task.await(io);
    try testing.expectEqual(@as(usize, 5), fake.calls);
}

test "an unknown RPC, bad arguments and records of other ops never reach the server" {
    const io = testing.io;
    var h: Harness = undefined;
    try h.init(io, testing.allocator);
    defer h.deinit();
    const channel = try Channel.create(io, testing.allocator, h.sut_input, h.sut_output);
    defer channel.destroy();
    var fake: FakeServer = .{};
    var task = try io.concurrent(Served.run, .{ channel, &fake });
    var pending = true;
    defer if (pending) task.cancel(io) catch {};

    const id = CorrelationID.newSyntheticRoot(io, 0, CorrelationID.hash("harness"));
    {
        // A later RPC this build doesn't serve: the same framing, a name.
        const got = try h.call(id, "advance-clock", &.{"30"});
        defer got.deinit(testing.allocator);
        try testing.expectEqual(Outcome.@"unknown-rpc", got.outcome.?);
        try testing.expectEqualStrings("advance-clock", got.values[0]);
    }
    {
        const got = try h.call(id, "inject", &.{"cron"});
        defer got.deinit(testing.allocator);
        try testing.expectEqual(Outcome.@"bad-arguments", got.outcome.?);
    }
    {
        var many: [max_args + 1][]const u8 = @splat("x");
        const got = try h.call(id, "inject", &many);
        defer got.deinit(testing.allocator);
        try testing.expectEqual(Outcome.@"bad-arguments", got.outcome.?);
    }
    // An id that isn't this build's CorrelationID, and an unset one: the
    // event would carry no trace.
    for ([_][]const u8{ "short", &CorrelationID.unset.toBytes() }) |bytes| {
        try h.send(bytes, "inject", &.{ "cron", "tick" });
        const got = try h.reply();
        defer got.deinit(testing.allocator);
        try testing.expectEqual(Outcome.@"bad-arguments", got.outcome.?);
        try testing.expectEqualStrings(bytes, got.correlation);
        try testing.expectEqual(@as(u64, 0), got.span);
    }
    {
        // A record of an op a later harness might send is skipped by its
        // length; the call after it is answered.
        const Wider = enum(u16) { unknown, call, reply, ping };
        var aw: std.Io.Writer.Allocating = .init(testing.allocator);
        defer aw.deinit();
        var rec = try core.recorder.Recorder(Wider).init(io, testing.allocator, &aw.writer, driver_name);
        defer rec.deinit();
        aw.clearRetainingCapacity(); // the record alone: the harness's recording has its header
        try rec.begin(.ping, "x");
        try rec.str("ignored");
        try rec.end();
        try h.writer.interface.writeAll(aw.written());
        try h.writer.interface.flush();
        try testing.expectEqual(Outcome.ok, try h.inject("cron", "tick", id));
    }
    h.close();
    pending = false;
    try task.await(io);
    try testing.expectEqual(@as(usize, 1), fake.calls);
}

test "a cancelation that reaches an inject ends serving, not answered as a failure" {
    const io = testing.io;
    var h: Harness = undefined;
    try h.init(io, testing.allocator);
    defer h.deinit();
    const channel = try Channel.create(io, testing.allocator, h.sut_input, h.sut_output);
    defer channel.destroy();
    var fake: FakeServer = .{};
    var task = try io.concurrent(Served.run, .{ channel, &fake });
    var pending = true;
    defer if (pending) task.cancel(io) catch {};

    const id = CorrelationID.newSyntheticRoot(io, 0, CorrelationID.hash("harness"));
    try h.send(&id.toBytes(), "inject", &.{ "cron", "canceled" });
    h.close();
    pending = false;
    try testing.expectError(error.Canceled, task.await(io));
}

test "the endpoint of this build: the control channel only with -Dtest-client" {
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    if (!enabled) {
        // Production: the environment is not even read.
        try environ.put(tc.control_env, "not fds");
        var e = try Endpoint.open(testing.io, testing.allocator, &environ);
        e.deinit();
        return;
    }
    try testing.expectError(error.TestClientFdsMissing, Endpoint.open(testing.io, testing.allocator, &environ));
    try environ.put(tc.control_env, "3");
    try testing.expectError(error.InvalidTestClientFds, Endpoint.open(testing.io, testing.allocator, &environ));
}
