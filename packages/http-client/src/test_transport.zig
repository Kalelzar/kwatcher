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

//! The KWSPEC test client of http-client (design §8.1, §9.1): a `Transport`
//! that hands each request to a test harness as a KWRC v4 `request` record
//! and blocks until the harness answers it with a `response` or `error`
//! record. `default.zig` constructs it instead of `StdTransport` in a build
//! with `-Dtest-client`; everything above the transport (routes, engine,
//! middleware, recording) is the same in both builds.
//!
//! ## The fds
//!
//! The harness starts the SUT with one fd pair per mount and names it in the
//! SUT's environment:
//!
//! ```
//! KW_TEST_CLIENT_<KEY>=<read>,<write>
//! ```
//!
//! - `<KEY>` is the mount's driver key, upper-cased: the mount `.github` reads
//!   `KW_TEST_CLIENT_GITHUB`.
//! - `<read>` is the fd the SUT reads the harness's records from, `<write>`
//!   the fd it writes its own records to. Both are decimal; on Windows they
//!   are the values of inheritable handles.
//! - The SUT owns both fds and closes them when the mount stops.
//! - A test-client build whose mount has no such variable fails to start
//!   that mount (`error.TestClientFdsMissing`); a malformed value is
//!   `error.InvalidTestClientFds`.
//!
//! ## The records
//!
//! Each direction is one KWRC v4 recording (kw-core `src/utils/KWRC.md`)
//! whose header names the driver `http-client`, with `recording.zig`'s ops:
//!
//! - SUT to harness: one `request` (method, URL, headers, body, route) per
//!   call, carrying the correlation id of the event behind the call (a call
//!   made outside any event gets a new trace rooted at the route). Headers
//!   are sent as they go on the wire, secret ones too (the harness plays the
//!   upstream), plus the body's `content-type`. After the route comes which
//!   of them are secret, for what the harness writes to a file.
//! - Harness to SUT: a `response` (status, headers, body) or an `error`
//!   (refused, timeout, other) naming the span of the request it answers and
//!   carrying the request's correlation id. A call takes the first answer
//!   with its correlation id and span (spans of different traces can be
//!   equal; calls of one event share its id, and are answered in the order
//!   they were made). An answer for no waiting call is logged and dropped.
//! - An `error` record fails the call with `error.ConnectionRefused`,
//!   `error.Timeout` or `error.ConnectionResetByPeer`
//!   (`recording.ErrorKind.toError`).
//! - No answer within the call's `timeout_ms` (when it is not 0) fails the
//!   call with `error.Timeout`, as the real transport's timeout would.
//! - The response reaches the route as the harness sent it: redirects are
//!   not followed (the harness answers with the response the route gets).
//! - When the harness's stream ends, every waiting and later call fails with
//!   `error.TestHarnessClosed` (a torn or corrupt record: the reader's
//!   error). A write to the harness that fails does the same.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("kw-core");
const CorrelationID = core.correlation.CorrelationID;
const config_mod = @import("config.zig");
const transport_mod = @import("transport.zig");
const recording = @import("recording.zig");

const Transport = transport_mod.Transport;
const Wire = transport_mod.Wire;
const Exchange = transport_mod.Exchange;
const Header = transport_mod.Header;
const File = std.Io.File;

const log = std.log.scoped(.http_client);

/// The environment variable naming a mount's fds is this prefix and the
/// mount's driver key, upper-cased.
pub const env_prefix = "KW_TEST_CLIENT_";

/// The environment variable naming the fds of the mount `key`, in `buf`.
pub fn envName(buf: []u8, key: []const u8) error{NameTooLong}![]const u8 {
    const len = env_prefix.len + key.len;
    if (len > buf.len) return error.NameTooLong;
    @memcpy(buf[0..env_prefix.len], env_prefix);
    for (key, buf[env_prefix.len..len]) |c, *o| o.* = std.ascii.toUpper(c);
    return buf[0..len];
}

/// The files of `<read>,<write>`: `[0]` is read, `[1]` written.
pub fn parseFds(text: []const u8) error{InvalidTestClientFds}![2]File {
    const comma = std.mem.findScalar(u8, text, ',') orelse return error.InvalidTestClientFds;
    return .{ try fileOf(text[0..comma]), try fileOf(text[comma + 1 ..]) };
}

fn fileOf(text: []const u8) error{InvalidTestClientFds}!File {
    const n = std.fmt.parseInt(usize, std.mem.trim(u8, text, " "), 10) catch return error.InvalidTestClientFds;
    const handle: File.Handle = if (builtin.os.tag == .windows) handle: {
        if (n == 0) return error.InvalidTestClientFds;
        break :handle @ptrFromInt(n);
    } else std.math.cast(File.Handle, n) orelse return error.InvalidTestClientFds;
    return .{ .handle = handle, .flags = .{ .nonblocking = false } };
}

/// A KWRC v4 recording of http-client read off an fd as it arrives, one
/// whole record at a time.
pub const RecordStream = struct {
    file_reader: File.Reader,
    buffer: [4096]u8,

    /// Initialises in place: the reader points into `self`.
    pub fn init(self: *RecordStream, io: std.Io, file: File) void {
        self.file_reader = file.readerStreaming(io, &self.buffer);
    }

    /// Reads the recording's header: a v4 recording of http-client. A
    /// stream that ends in it is `error.TestHarnessClosed`.
    pub fn header(self: *RecordStream, allocator: std.mem.Allocator) !void {
        // "KWRC", the version, the timestamp, the driver name's length.
        var head: [15 + recording.driver_name.len]u8 = undefined;
        try self.read(head[0..15]);
        if (std.mem.readInt(u16, head[13..15], .little) != recording.driver_name.len) return error.InvalidRecording;
        try self.read(head[15..]);
        var reader: recording.Reader = .{ .buffer = &head, .allocator = allocator };
        _ = try recording.readHeader(&reader);
    }

    /// The next record, whole (its length, fields and CRC), allocated in
    /// `allocator`; null when the stream ends between records. A stream
    /// that ends inside one is `error.TruncatedRecording`.
    pub fn next(self: *RecordStream, allocator: std.mem.Allocator) !?[]u8 {
        const r = &self.file_reader.interface;
        const len = r.takeInt(u32, .little) catch |e| switch (e) {
            error.EndOfStream => return if (r.bufferedLen() == 0) null else error.TruncatedRecording,
            error.ReadFailed => return self.failure(),
        };
        const frame = try allocator.alloc(u8, 4 + @as(usize, len) + 4);
        errdefer allocator.free(frame);
        std.mem.writeInt(u32, frame[0..4], len, .little);
        r.readSliceAll(frame[4..]) catch |e| switch (e) {
            error.EndOfStream => return error.TruncatedRecording,
            error.ReadFailed => return self.failure(),
        };
        return frame;
    }

    fn read(self: *RecordStream, buf: []u8) !void {
        self.file_reader.interface.readSliceAll(buf) catch |e| switch (e) {
            error.EndOfStream => return error.TestHarnessClosed,
            error.ReadFailed => return self.failure(),
        };
    }

    fn failure(self: *RecordStream) anyerror {
        return self.file_reader.err orelse error.ReadFailed;
    }
};

/// A record read off the stream (`RecordStream.next`) and parsed: `entry`
/// borrows `frame`, its header lists are allocated.
pub const Received = struct {
    frame: []u8,
    entry: recording.Entry,

    /// Parses `frame` (taking it over); null when its op is not one this
    /// build knows (the frame is freed).
    pub fn parse(allocator: std.mem.Allocator, frame: []u8) !?Received {
        errdefer allocator.free(frame);
        var reader: recording.Reader = .{ .buffer = frame, .allocator = allocator, .version = 4 };
        const entry = try recording.next(&reader, allocator) orelse {
            allocator.free(frame);
            return null;
        };
        return .{ .frame = frame, .entry = entry };
    }

    pub fn deinit(self: Received, allocator: std.mem.Allocator) void {
        switch (self.entry.record) {
            .request => |r| allocator.free(r.headers),
            .response => |r| allocator.free(r.headers),
            .@"error" => {},
        }
        allocator.free(self.frame);
    }

    /// The span a `response` or `error` answers.
    fn answers(self: Received) ?u64 {
        return switch (self.entry.record) {
            .request => null,
            .response => |r| r.span,
            .@"error" => |f| f.span,
        };
    }
};

/// The test client of one mount, on the fds the harness named for it in the
/// environment (see the top of this file), as `default.zig` constructs it
/// (`base_transport.zig`; `StdTransport`'s `forMount` has the same type).
pub fn forMount(io: std.Io, allocator: std.mem.Allocator, conf: *const config_mod.Config, mount: transport_mod.Mount) anyerror!transport_mod.Owned {
    _ = conf;
    var buf: [128]u8 = undefined;
    const name = try envName(&buf, mount.key);
    const value = mount.environ.get(name) orelse {
        log.warn("test client: mount '{s}' has no harness fds: {s}=<read>,<write> is not set", .{ mount.key, name });
        return error.TestClientFdsMissing;
    };
    const files = try parseFds(value);
    var tt = try TestTransport.init(io, allocator, files[0], files[1]);
    return .{ .transport = tt.transport(), .destroy = destroyOwned, .allocator = allocator };
}

/// The peer frees itself, with the allocator it was created with.
fn destroyOwned(ptr: *anyopaque, allocator: std.mem.Allocator) void {
    _ = allocator;
    var tt: TestTransport = .{ .peer = @ptrCast(@alignCast(ptr)) };
    tt.deinit();
}

pub const TestTransport = struct {
    peer: *Peer,

    /// Takes over `input` (the harness's records) and `output` (this
    /// side's): they are closed by `deinit`, or here when this fails.
    /// `allocator` must be thread-safe. Writes the recording's header and
    /// starts the task that reads the harness's answers.
    pub fn init(io: std.Io, allocator: std.mem.Allocator, input: File, output: File) !TestTransport {
        errdefer {
            input.close(io);
            output.close(io);
        }
        const peer = try allocator.create(Peer);
        errdefer allocator.destroy(peer);
        peer.* = .{
            .io = io,
            .allocator = allocator,
            .input = input,
            .output = output,
            .out_writer = undefined,
            .out_buffer = undefined,
            .recorder = undefined,
            .stream = undefined,
            .reading = undefined,
        };
        peer.out_writer = output.writerStreaming(io, &peer.out_buffer);
        peer.recorder = try recording.Recorder.init(io, allocator, &peer.out_writer.interface, recording.driver_name);
        errdefer peer.recorder.deinit();
        try peer.out_writer.interface.flush();
        peer.stream.init(io, input);
        peer.reading = try io.concurrent(Peer.readAnswers, .{peer});
        return .{ .peer = peer };
    }

    /// Stops reading and closes both fds. No call may be in flight.
    pub fn deinit(self: *TestTransport) void {
        const peer = self.peer;
        const io = peer.io;
        peer.reading.cancel(io);
        peer.input.close(io);
        peer.output.close(io);
        peer.recorder.deinit();
        std.debug.assert(peer.waiting.items.len == 0);
        peer.waiting.deinit(peer.allocator);
        peer.allocator.destroy(peer);
    }

    pub fn transport(self: *TestTransport) Transport {
        return .{ .ptr = self.peer, .vtable = &.{ .open = Peer.open } };
    }
};

/// One call waiting for its answer.
const Call = struct {
    /// The correlation id its request carries, which its answer carries too:
    /// spans of different traces can be equal.
    correlation: []const u8,
    span: u64,
    answer: ?Received = null,

    /// Whether `received`, an answer naming `span`, answers this call.
    fn takes(call: *const Call, received: Received, span: u64) bool {
        return call.answer == null and call.span == span and
            std.mem.eql(u8, call.correlation, received.entry.correlation);
    }
};

const Peer = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    input: File,
    output: File,
    out_writer: File.Writer,
    out_buffer: [4096]u8,
    recorder: recording.Recorder,
    stream: RecordStream,
    /// `readAnswers`, until `deinit` cancels it or the stream ends.
    reading: std.Io.Future(void),
    /// Guards the recorder and its writer.
    write_mutex: std.Io.Mutex = .init,
    /// Guards `waiting` and `gone`.
    mutex: std.Io.Mutex = .init,
    /// Broadcast when a call gets its answer, or the harness is gone.
    answered: std.Io.Condition = .init,
    /// The calls waiting for their answers, oldest first.
    waiting: std.ArrayList(*Call) = .empty,
    /// Why the harness can't be reached any more: every waiting and later
    /// call fails with it.
    gone: ?anyerror = null,

    fn open(ptr: *anyopaque, wire: Wire, allocator: std.mem.Allocator) anyerror!Exchange {
        const peer: *Peer = @ptrCast(@alignCast(ptr));
        const io = peer.io;

        // The id of the event behind the call; a call made outside any
        // event gets a new trace rooted at the route.
        const cause = if (wire.correlation.isUnset())
            CorrelationID.newRoot(io, 0, CorrelationID.hash(wire.route))
        else
            wire.correlation;
        const id = cause.toBytes();

        // The request as it would go on the wire: a streamed body is read
        // as the real transport would send it.
        const body: ?[]const u8, const content_type: ?[]const u8 = switch (wire.body) {
            .none => .{ null, null },
            .buffered => |b| .{ b.bytes, b.content_type },
            .stream => |s| .{ try s.reader.allocRemaining(allocator, .unlimited), s.content_type },
        };
        var headers: std.ArrayList(recording.Header) = try .initCapacity(allocator, wire.headers.len + 1);
        // One more for the body's `content-type`, which is none.
        const secrets = try allocator.alloc(u8, wire.headers.len + 1);
        @memset(secrets, 0);
        for (wire.headers, secrets[0..wire.headers.len]) |h, *secret| {
            headers.appendAssumeCapacity(.{ .name = h.name, .value = h.value });
            secret.* = @intFromBool(h.secret);
        }
        if (content_type) |ct| {
            for (wire.headers) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, "content-type")) break;
            } else headers.appendAssumeCapacity(.{ .name = "content-type", .value = ct });
        }

        const deadline: std.Io.Timeout = if (wire.timeout_ms == 0) .none else (std.Io.Timeout{ .duration = .{
            .raw = .fromMilliseconds(std.math.cast(i64, wire.timeout_ms) orelse std.math.maxInt(i64)),
            .clock = .awake,
        } }).toDeadline(io);

        // Waiting before the request goes out, so no answer is missed.
        var call: Call = .{ .correlation = &id, .span = cause.span_id };
        {
            try peer.mutex.lock(io);
            defer peer.mutex.unlock(io);
            if (peer.gone) |e| return e;
            try peer.waiting.append(peer.allocator, &call);
        }
        defer peer.forget(&call);

        try peer.send(&id, .{ .request = .{
            .method = wire.method,
            .url = wire.url,
            .headers = headers.items,
            .body = body,
            .route = wire.route,
            .secrets = secrets[0..headers.items.len],
        } });

        try peer.mutex.lock(io);
        defer peer.mutex.unlock(io);
        while (call.answer == null) {
            if (peer.gone) |e| return e;
            peer.answered.waitTimeout(io, &peer.mutex, deadline) catch |e| switch (e) {
                error.Timeout => if (call.answer == null) return error.Timeout,
                error.Canceled => return e,
            };
        }
        const answer = call.answer.?;
        call.answer = null;
        defer answer.deinit(peer.allocator);
        return switch (answer.entry.record) {
            .response => |r| exchangeOf(r, allocator),
            .@"error" => |f| f.kind.toError(),
            .request => unreachable, // never delivered (`deliver`)
        };
    }

    /// Takes `call` off the waiting list, with any answer it didn't take.
    fn forget(peer: *Peer, call: *Call) void {
        peer.mutex.lockUncancelable(peer.io);
        defer peer.mutex.unlock(peer.io);
        for (peer.waiting.items, 0..) |c, i| if (c == call) {
            _ = peer.waiting.orderedRemove(i);
            break;
        };
        if (call.answer) |a| a.deinit(peer.allocator);
    }

    /// Writes one record and flushes it. A failed write means the harness
    /// is gone.
    fn send(peer: *Peer, id: []const u8, record: recording.Record) !void {
        const failed: anyerror = failed: {
            try peer.write_mutex.lock(peer.io);
            defer peer.write_mutex.unlock(peer.io);
            recording.write(&peer.recorder, id, record) catch |e| switch (e) {
                error.WriteFailed => break :failed peer.out_writer.err orelse e,
                // Nothing of the record was written (`Recorder.end`).
                else => return e,
            };
            peer.out_writer.interface.flush() catch |e| break :failed peer.out_writer.err orelse e;
            return;
        };
        log.err("test client: writing to the harness failed ({t}); every call fails from now on", .{failed});
        peer.end(error.TestHarnessClosed);
        return error.TestHarnessClosed;
    }

    fn end(peer: *Peer, err: anyerror) void {
        peer.mutex.lockUncancelable(peer.io);
        defer peer.mutex.unlock(peer.io);
        if (peer.gone == null) peer.gone = err;
        peer.answered.broadcast(peer.io);
    }

    /// The reading task: hands each answer to its call until the stream
    /// ends or breaks, then fails every waiting and later call.
    fn readAnswers(peer: *Peer) void {
        const err = peer.readUntilEnd();
        switch (err) {
            error.TestHarnessClosed, error.Canceled => {},
            else => log.err("test client: reading the harness's records failed: {t}", .{err}),
        }
        peer.end(err);
    }

    fn readUntilEnd(peer: *Peer) anyerror {
        peer.stream.header(peer.allocator) catch |e| return e;
        while (true) {
            const frame = (peer.stream.next(peer.allocator) catch |e| return e) orelse return error.TestHarnessClosed;
            const received = (Received.parse(peer.allocator, frame) catch |e| return e) orelse continue;
            peer.deliver(received);
        }
    }

    fn deliver(peer: *Peer, received: Received) void {
        const span = received.answers() orelse {
            log.warn("test client: the harness sent a request record; only response and error records answer calls", .{});
            return received.deinit(peer.allocator);
        };
        peer.mutex.lockUncancelable(peer.io);
        defer peer.mutex.unlock(peer.io);
        for (peer.waiting.items) |call| {
            if (call.takes(received, span)) {
                call.answer = received;
                peer.answered.broadcast(peer.io);
                return;
            }
        }
        log.warn("test client: an answer for span {x} that no call waits for: dropped", .{span});
        received.deinit(peer.allocator);
    }
};

/// The harness's response as the exchange the route reads, in the scope's
/// `allocator`.
fn exchangeOf(r: recording.Response, allocator: std.mem.Allocator) !Exchange {
    const headers = try allocator.alloc(Header, r.headers.len);
    for (r.headers, headers) |h, *o| o.* = .{
        .name = try allocator.dupe(u8, h.name),
        .value = try allocator.dupe(u8, h.value),
    };
    const reader = try allocator.create(std.Io.Reader);
    reader.* = .fixed(try allocator.dupe(u8, r.body));
    return .{
        .status = r.status,
        .headers = headers,
        .reader = reader,
        .ctx = reader,
        .release_fn = releaseNothing,
    };
}

/// Everything of the exchange is in the scope's arena.
fn releaseNothing(ctx: *anyopaque) void {
    _ = ctx;
}

// ---------------------------------------------------------------------------
// The harness's side, for tests: here and in `driver.zig`.

const testing = std.testing;

/// A pipe as two files: `[0]` reads what `[1]` writes. Blocking on both
/// ends, as the harness's fds are.
pub fn testPipe() ![2]File {
    if (builtin.os.tag == .windows) {
        const handles = try testing.io_instance.windowsCreatePipe(.{
            .server = .{ .mode = .{ .IO = .SYNCHRONOUS_NONALERT } },
            .client = .{ .mode = .{ .IO = .SYNCHRONOUS_NONALERT } },
            .outbound = true,
        });
        // outbound: the server end writes, the client end reads.
        return .{
            .{ .handle = handles[1], .flags = .{ .nonblocking = false } },
            .{ .handle = handles[0], .flags = .{ .nonblocking = false } },
        };
    } else {
        const fds = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
        return .{
            .{ .handle = fds[0], .flags = .{ .nonblocking = false } },
            .{ .handle = fds[1], .flags = .{ .nonblocking = false } },
        };
    }
}

/// A test harness on two pipes: it reads the SUT's requests and writes its
/// answers. `sut_input`/`sut_output` are the SUT's ends, for
/// `TestTransport.init` (or the environment, `fdsValue`).
pub const TestHarness = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    sut_input: File,
    sut_output: File,
    from_sut: File,
    to_sut: ?File,
    stream: RecordStream,
    header_read: bool = false,
    writer: File.Writer,
    buffer: [4096]u8,
    recorder: recording.Recorder,

    /// Initialises in place and writes the harness's recording header.
    pub fn init(self: *TestHarness, io: std.Io, allocator: std.mem.Allocator) !void {
        const requests = try testPipe();
        const answers = try testPipe();
        self.* = .{
            .io = io,
            .allocator = allocator,
            .sut_input = answers[0],
            .sut_output = requests[1],
            .from_sut = requests[0],
            .to_sut = answers[1],
            .stream = undefined,
            .writer = undefined,
            .buffer = undefined,
            .recorder = undefined,
        };
        self.writer = answers[1].writerStreaming(io, &self.buffer);
        self.stream.init(io, self.from_sut);
        self.recorder = try recording.Recorder.init(io, allocator, &self.writer.interface, recording.driver_name);
        try self.writer.interface.flush();
    }

    /// Closes the harness's ends (the SUT's are the transport's).
    pub fn deinit(self: *TestHarness) void {
        self.close();
        self.from_sut.close(self.io);
        self.recorder.deinit();
    }

    /// Ends the harness's stream to the SUT.
    pub fn close(self: *TestHarness) void {
        if (self.to_sut) |f| f.close(self.io);
        self.to_sut = null;
    }

    /// The transport on the SUT's ends.
    pub fn transport(self: *TestHarness) !TestTransport {
        return TestTransport.init(self.io, self.allocator, self.sut_input, self.sut_output);
    }

    /// The SUT's ends as the environment names them: `<read>,<write>`.
    pub fn fdsValue(self: *const TestHarness, buf: []u8) ![]const u8 {
        return std.fmt.bufPrint(buf, "{d},{d}", .{ handleValue(self.sut_input), handleValue(self.sut_output) });
    }

    fn handleValue(f: File) usize {
        return if (builtin.os.tag == .windows) @intFromPtr(f.handle) else @intCast(f.handle);
    }

    /// The SUT's next request (free it with `deinit`).
    pub fn request(self: *TestHarness) !Received {
        if (!self.header_read) {
            try self.stream.header(self.allocator);
            self.header_read = true;
        }
        while (true) {
            const frame = try self.stream.next(self.allocator) orelse return error.EndOfStream;
            const received = try Received.parse(self.allocator, frame) orelse continue;
            if (received.entry.record != .request) {
                received.deinit(self.allocator);
                return error.NotARequest;
            }
            return received;
        }
    }

    /// Answers `req` with `record` (a `response` or `error` naming its span).
    pub fn answer(self: *TestHarness, req: Received, record: recording.Record) !void {
        try recording.write(&self.recorder, req.entry.correlation, record);
        try self.writer.interface.flush();
    }

    /// The span of `req`'s correlation id, which its answer names.
    pub fn spanOf(req: Received) !u64 {
        const Bytes = @typeInfo(@TypeOf(CorrelationID.toBytes)).@"fn".return_type.?;
        if (req.entry.correlation.len != @sizeOf(Bytes)) return error.UnexpectedCorrelationWidth;
        return CorrelationID.fromBytes(req.entry.correlation[0..@sizeOf(Bytes)].*).span_id;
    }
};

fn findHeader(headers: []const recording.Header, name: []const u8) ?[]const u8 {
    for (headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
    return null;
}

fn wireFor(correlation: CorrelationID, timeout_ms: u64) Wire {
    return .{
        .method = .GET,
        .url = "http://upstream.test/thing",
        .headers = &.{},
        .body = .none,
        .timeout_ms = timeout_ms,
        .redirects = .{ .max = 0, .cross_origin = false },
        .route = "thing",
        .correlation = correlation,
    };
}

fn callOnce(tp: Transport, wire: Wire, allocator: std.mem.Allocator) anyerror!Exchange {
    return tp.open(wire, allocator);
}

test "a call goes to the harness as a request record; the harness's response is the exchange" {
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var h: TestHarness = undefined;
    try h.init(io, testing.allocator);
    defer h.deinit();
    var tt = try h.transport();
    defer tt.deinit();

    const cause = CorrelationID.newRoot(io, 1, 0xcafe);
    var body = "{\"n\":1}".*;
    var wire = wireFor(cause, 0);
    wire.method = .POST;
    wire.headers = &.{
        .{ .name = "Authorization", .value = "Bearer token", .secret = true },
        .{ .name = "x-correlation-id", .value = "abc" },
    };
    wire.body = .{ .buffered = .{ .content_type = "application/json", .bytes = &body } };
    var call = try io.concurrent(callOnce, .{ tt.transport(), wire, arena.allocator() });
    var pending = true;
    defer if (pending) {
        if (call.cancel(io)) |_| {} else |_| {}
    };

    const req = try h.request();
    defer req.deinit(testing.allocator);
    const cause_bytes = cause.toBytes();
    try testing.expectEqualSlices(u8, &cause_bytes, req.entry.correlation);
    const r = req.entry.record.request;
    try testing.expectEqual(std.http.Method.POST, r.method);
    try testing.expectEqualStrings("http://upstream.test/thing", r.url);
    try testing.expectEqualStrings("thing", r.route);
    try testing.expectEqualStrings("{\"n\":1}", r.body orelse return error.BodyMissing);
    // As on the wire: the credential too (the harness is the upstream), and
    // the body's content type.
    try testing.expectEqualStrings("Bearer token", findHeader(r.headers, "authorization") orelse return error.HeaderMissing);
    try testing.expectEqualStrings("application/json", findHeader(r.headers, "content-type") orelse return error.HeaderMissing);
    // Which of the three is secret.
    try testing.expectEqualSlices(u8, &.{ 1, 0, 0 }, r.secrets orelse return error.SecretsMissing);

    try h.answer(req, .{ .response = .{
        .span = try TestHarness.spanOf(req),
        .status = .created,
        .headers = &.{.{ .name = "x-made", .value = "yes" }},
        .body = "made",
    } });
    pending = false;
    const ex = try call.await(io);
    defer ex.release();
    try testing.expectEqual(std.http.Status.created, ex.status);
    try testing.expectEqualStrings("x-made", ex.headers[0].name);
    try testing.expectEqualStrings("yes", ex.headers[0].value);
    try testing.expectEqualStrings("made", try ex.reader.allocRemaining(arena.allocator(), .unlimited));
}

test "an error record fails the call with its kind's error; no answer in time is the call's timeout" {
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var h: TestHarness = undefined;
    try h.init(io, testing.allocator);
    defer h.deinit();
    var tt = try h.transport();
    defer tt.deinit();

    for ([_]recording.ErrorKind{ .refused, .timeout, .other }) |kind| {
        var call = try io.concurrent(callOnce, .{ tt.transport(), wireFor(CorrelationID.newRoot(io, 1, 2), 0), arena.allocator() });
        const req = try h.request();
        defer req.deinit(testing.allocator);
        try h.answer(req, .{ .@"error" = .{ .span = try TestHarness.spanOf(req), .kind = kind } });
        try testing.expectError(kind.toError(), call.await(io));
        try testing.expectEqual(kind, recording.ErrorKind.of(kind.toError()));
    }

    // No answer within the call's timeout: the call's own timeout.
    var late_call = try io.concurrent(callOnce, .{ tt.transport(), wireFor(CorrelationID.newRoot(io, 1, 3), 50), arena.allocator() });
    const late_req = try h.request();
    defer late_req.deinit(testing.allocator);
    try testing.expectError(error.Timeout, late_call.await(io));
    // Its answer, too late, goes to no call; the next call gets its own.
    try h.answer(late_req, .{ .response = .{ .span = try TestHarness.spanOf(late_req), .status = .ok, .headers = &.{}, .body = "late" } });
    var next = try io.concurrent(callOnce, .{ tt.transport(), wireFor(CorrelationID.newRoot(io, 1, 4), 0), arena.allocator() });
    const req = try h.request();
    defer req.deinit(testing.allocator);
    try h.answer(req, .{ .response = .{ .span = try TestHarness.spanOf(req), .status = .ok, .headers = &.{}, .body = "on time" } });
    const ex = try next.await(io);
    defer ex.release();
    try testing.expectEqualStrings("on time", try ex.reader.allocRemaining(arena.allocator(), .unlimited));
}

test "answers pair with calls by span, in any order" {
    const io = testing.io;
    // One scope per call, as the engine gives each call its own.
    var arenas: [3]std.heap.ArenaAllocator = @splat(.init(testing.allocator));
    defer for (&arenas) |*a| a.deinit();
    var h: TestHarness = undefined;
    try h.init(io, testing.allocator);
    defer h.deinit();
    var tt = try h.transport();
    defer tt.deinit();

    var first = try io.concurrent(callOnce, .{ tt.transport(), wireFor(CorrelationID.newRoot(io, 1, 5), 0), arenas[0].allocator() });
    const req1 = try h.request();
    defer req1.deinit(testing.allocator);
    var second = try io.concurrent(callOnce, .{ tt.transport(), wireFor(CorrelationID.newRoot(io, 1, 6), 0), arenas[1].allocator() });
    const req2 = try h.request();
    defer req2.deinit(testing.allocator);
    try testing.expect(try TestHarness.spanOf(req1) != try TestHarness.spanOf(req2));

    try h.answer(req2, .{ .response = .{ .span = try TestHarness.spanOf(req2), .status = .ok, .headers = &.{}, .body = "second" } });
    try h.answer(req1, .{ .response = .{ .span = try TestHarness.spanOf(req1), .status = .ok, .headers = &.{}, .body = "first" } });
    const ex2 = try second.await(io);
    const ex1 = try first.await(io);
    try testing.expectEqualStrings("first", try ex1.reader.allocRemaining(arenas[2].allocator(), .unlimited));
    try testing.expectEqualStrings("second", try ex2.reader.allocRemaining(arenas[2].allocator(), .unlimited));
}

test "answers pair with calls by correlation id: calls of two traces with the same span get their own answers" {
    const io = testing.io;
    var arenas: [3]std.heap.ArenaAllocator = @splat(.init(testing.allocator));
    defer for (&arenas) |*a| a.deinit();
    var h: TestHarness = undefined;
    try h.init(io, testing.allocator);
    defer h.deinit();
    var tt = try h.transport();
    defer tt.deinit();

    // Two traces whose events happen to have the same span id.
    var cause1 = CorrelationID.newRoot(io, 1, 9);
    var cause2 = CorrelationID.newRoot(io, 2, 10);
    cause2.span_id = cause1.span_id;
    cause1.entropy = 1;
    cause2.entropy = 2;
    try testing.expect(!cause1.sameTrace(cause2));

    var first = try io.concurrent(callOnce, .{ tt.transport(), wireFor(cause1, 0), arenas[0].allocator() });
    const req1 = try h.request();
    defer req1.deinit(testing.allocator);
    var second = try io.concurrent(callOnce, .{ tt.transport(), wireFor(cause2, 0), arenas[1].allocator() });
    const req2 = try h.request();
    defer req2.deinit(testing.allocator);
    try testing.expectEqual(try TestHarness.spanOf(req1), try TestHarness.spanOf(req2));

    // The second trace's answer first: it is not the first call's.
    try h.answer(req2, .{ .response = .{ .span = try TestHarness.spanOf(req2), .status = .created, .headers = &.{}, .body = "second" } });
    try h.answer(req1, .{ .response = .{ .span = try TestHarness.spanOf(req1), .status = .ok, .headers = &.{}, .body = "first" } });
    const ex1 = try first.await(io);
    const ex2 = try second.await(io);
    try testing.expectEqual(std.http.Status.ok, ex1.status);
    try testing.expectEqual(std.http.Status.created, ex2.status);
    try testing.expectEqualStrings("first", try ex1.reader.allocRemaining(arenas[2].allocator(), .unlimited));
    try testing.expectEqualStrings("second", try ex2.reader.allocRemaining(arenas[2].allocator(), .unlimited));
}

test "the harness ending its stream fails the waiting call and every later one" {
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var h: TestHarness = undefined;
    try h.init(io, testing.allocator);
    defer h.deinit();
    var tt = try h.transport();
    defer tt.deinit();

    var call = try io.concurrent(callOnce, .{ tt.transport(), wireFor(CorrelationID.newRoot(io, 1, 7), 0), arena.allocator() });
    const req = try h.request();
    req.deinit(testing.allocator);
    h.close();
    try testing.expectError(error.TestHarnessClosed, call.await(io));
    try testing.expectError(error.TestHarnessClosed, tt.transport().open(wireFor(CorrelationID.newRoot(io, 1, 8), 0), arena.allocator()));
}

test "a mount's fds come from KW_TEST_CLIENT_<KEY>" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("KW_TEST_CLIENT_GITHUB_API", try envName(&buf, "github_api"));
    try testing.expectError(error.NameTooLong, envName(buf[0..16], "github"));

    const files = try parseFds("3,4");
    const want: [2]usize = .{ 3, 4 };
    for (files, want) |f, n| try testing.expectEqual(n, TestHarness.handleValue(f));
    for ([_][]const u8{ "", "3", "3;4", "x,4", "3,", "-1,4" }) |bad| {
        try testing.expectError(error.InvalidTestClientFds, parseFds(bad));
    }

    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    const conf: config_mod.Config = .{ .base_uri = "http://upstream.test" };
    try testing.expectError(error.TestClientFdsMissing, forMount(testing.io, testing.allocator, &conf, .{ .key = "github", .environ = &environ }));
    try environ.put("KW_TEST_CLIENT_GITHUB", "3");
    try testing.expectError(error.InvalidTestClientFds, forMount(testing.io, testing.allocator, &conf, .{ .key = "github", .environ = &environ }));
}
