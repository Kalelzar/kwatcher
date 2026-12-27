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

//! The transport: the lowest layer of the stream driver, which moves bytes
//! over the fd pair. Production reads and writes the bytes as they are
//! (`FdInput`, `FdOutput`). The test client (`-Dtest-client`, KWSPEC design
//! §8.1, §9.5) speaks KWRC v4 records on the same fds instead
//! (`RecordInput`, `RecordOutput`): the harness holds the other ends, sends
//! `read` and `close` records and gets `write` and `close` records back.
//! Framing runs above the transport in both builds, so a record carries the
//! framed bytes.
//!
//! `Input` and `Output` are the only place the build option is read.

const std = @import("std");
const core = @import("kw-core");
const framing = @import("framing.zig");
const CorrelationID = core.correlation.CorrelationID;

/// Whether this build is the test client's (`-Dtest-client`).
pub const test_client = @import("build_config").test_client;

/// The transport the driver reads its input with.
pub const Input = if (test_client) RecordInput else FdInput;
/// The transport the driver writes its output with.
pub const Output = if (test_client) RecordOutput else FdOutput;

/// The KWRC v4 ops of the fd stream (design §9.3), in a recording whose
/// header names the driver `stream`. Harness to SUT: `read`, `close`;
/// SUT to harness: `write`, `close`.
pub const Ops = enum(u16) {
    unknown = 0,
    /// Bytes for the SUT to read. Fields: data `str`.
    read = 1,
    /// Bytes the SUT wrote, framed. Fields: data `str`.
    write = 2,
    /// The sender's side of the stream ended. No fields.
    close = 3,
};

/// The driver name in a stream recording's KWRC header.
pub const driver_name = "stream";

/// The bytes of a `CorrelationID` in its binary form, sized by core.
const IdBytes = @typeInfo(@TypeOf(CorrelationID.toBytes)).@"fn".return_type.?;

/// A record's correlation bytes as a `CorrelationID`: unset unless they are
/// one (the record format allows any width, this build's ids have one).
pub fn correlationOf(bytes: []const u8) CorrelationID {
    if (bytes.len != @sizeOf(IdBytes)) return .unset;
    return CorrelationID.fromBytes(bytes[0..@sizeOf(IdBytes)].*);
}

/// Bytes read from the input, and the correlation id of whatever caused
/// them (the harness's, in a test-client build; unset otherwise). Borrowed
/// until the next `next`.
pub const Chunk = struct {
    bytes: []const u8,
    correlation: CorrelationID = .unset,
};

/// The size of one read from the input fd.
pub const read_size = 64 * 1024;

pub const FdInput = struct {
    io: std.Io,
    file: std.Io.File,
    allocator: std.mem.Allocator,
    buffer: []u8,
    /// What ended the input: never anything here (an fd's end carries no id).
    closed_by: CorrelationID = .unset,

    pub fn init(io: std.Io, allocator: std.mem.Allocator, file: std.Io.File, max_message_len: usize) !FdInput {
        _ = max_message_len;
        return .{ .io = io, .file = file, .allocator = allocator, .buffer = try allocator.alloc(u8, read_size) };
    }

    pub fn deinit(self: *FdInput) void {
        self.allocator.free(self.buffer);
    }

    /// The next bytes, or null at the end of the input.
    pub fn next(self: *FdInput) !?Chunk {
        const n = self.file.readStreaming(self.io, &.{self.buffer}) catch |e| switch (e) {
            error.EndOfStream => return null,
            else => return e,
        };
        return .{ .bytes = self.buffer[0..n] };
    }
};

pub const RecordInput = struct {
    const Reader = core.reader.Reader(Ops);

    io: std.Io,
    file: std.Io.File,
    allocator: std.mem.Allocator,
    /// Bytes read; the unparsed ones are `data.items[pos..]`.
    data: std.ArrayList(u8) = .empty,
    pos: usize = 0,
    header_read: bool = false,
    closed: bool = false,
    /// The correlation id of the harness's `close` record, once `next` has
    /// returned null for it; unset when the stream ended without one.
    closed_by: CorrelationID = .unset,
    /// The largest record waited for: a bigger one is refused.
    limit: usize,

    pub fn init(io: std.Io, allocator: std.mem.Allocator, file: std.Io.File, max_message_len: usize) !RecordInput {
        return .{
            .io = io,
            .file = file,
            .allocator = allocator,
            // A record is its data plus a few framing bytes and the id.
            .limit = max_message_len +| 1024,
        };
    }

    pub fn deinit(self: *RecordInput) void {
        self.data.deinit(self.allocator);
    }

    const Step = union(enum) { chunk: Chunk, closed };

    /// The data of the next `read` record, or null once the harness sent
    /// `close` or ended the stream between records. A stream ending inside a
    /// record is `error.TruncatedRecording`; a corrupt one
    /// `error.InvalidRecording`; a recording of another driver
    /// `error.UnexpectedDriver`. Records of ops the SUT doesn't read (an
    /// unknown op, `write`) are skipped.
    pub fn next(self: *RecordInput) !?Chunk {
        if (self.closed) return null;
        while (true) {
            if (try self.parse()) |step| switch (step) {
                .chunk => |c| return c,
                .closed => {
                    self.closed = true;
                    return null;
                },
            };
            if (self.data.items.len - self.pos > self.limit) return error.RecordTooLong;
            // Drop what is parsed: no chunk handed out is live any more.
            if (self.pos > 0) {
                const rest = self.data.items.len - self.pos;
                std.mem.copyForwards(u8, self.data.items[0..rest], self.data.items[self.pos..]);
                self.data.shrinkRetainingCapacity(rest);
                self.pos = 0;
            }
            try self.data.ensureUnusedCapacity(self.allocator, read_size);
            const free = self.data.unusedCapacitySlice();
            const n = self.file.readStreaming(self.io, &.{free}) catch |e| switch (e) {
                error.EndOfStream => {
                    if (self.data.items.len > self.pos) return error.TruncatedRecording;
                    self.closed = true;
                    return null;
                },
                else => return e,
            };
            self.data.items.len += n;
        }
    }

    /// The next step in the bytes read so far; null when more are needed.
    fn parse(self: *RecordInput) !?Step {
        var r: Reader = .{
            .buffer = self.data.items,
            .allocator = self.allocator,
            .point = self.pos,
            .version = if (self.header_read) 4 else 0,
        };
        if (!self.header_read) {
            const header = r.header() catch |e| switch (e) {
                error.TruncatedRecording => return null,
                else => return e,
            };
            if (header.version != 4) return error.InvalidRecording;
            if (!std.mem.eql(u8, header.driver, driver_name)) return error.UnexpectedDriver;
            self.header_read = true;
            self.pos = @intCast(r.point);
        }
        while (true) {
            const record = r.next() catch |e| switch (e) {
                // Up to the torn record: past any record it skipped (an op this
                // build doesn't know), so those aren't read again, nor taken for
                // a torn one when the stream ends right after them.
                error.TruncatedRecording => {
                    self.pos = @intCast(r.checkpoint());
                    return null;
                },
                else => return e,
            } orelse {
                self.pos = @intCast(r.checkpoint());
                return null;
            };
            switch (record.op) {
                .read => {
                    const bytes = try r.str();
                    self.pos = @intCast(r.checkpoint());
                    return .{ .chunk = .{ .bytes = bytes, .correlation = correlationOf(record.correlation) } };
                },
                .close => {
                    self.pos = @intCast(r.checkpoint());
                    self.closed_by = correlationOf(record.correlation);
                    return .closed;
                },
                .write, .unknown => self.pos = @intCast(r.checkpoint()),
            }
        }
    }
};

pub const FdOutput = struct {
    io: std.Io,
    file: std.Io.File,
    framing: framing.Framing,
    file_writer: std.Io.File.Writer,
    buffer: [4096]u8,

    /// Initialises in place: the writer points into `self`.
    pub fn init(self: *FdOutput, io: std.Io, allocator: std.mem.Allocator, file: std.Io.File, f: framing.Framing) !void {
        _ = allocator;
        self.io = io;
        self.file = file;
        self.framing = f;
        self.file_writer = file.writerStreaming(io, &self.buffer);
    }

    pub fn deinit(self: *FdOutput) void {
        _ = self;
    }

    /// Writes one message, framed. `correlation` names the event that caused
    /// it; raw bytes have nowhere to carry it.
    pub fn write(self: *FdOutput, body: []const u8, correlation: CorrelationID) !void {
        _ = correlation;
        const w = &self.file_writer.interface;
        // `encode` checks the message before it writes anything.
        try framing.encode(self.framing, body, w);
        try w.flush();
    }

    /// Ends the output: the peer reads the end of the stream.
    pub fn close(self: *FdOutput, correlation: CorrelationID) !void {
        _ = correlation;
        self.file.close(self.io);
    }
};

pub const RecordOutput = struct {
    io: std.Io,
    file: std.Io.File,
    framing: framing.Framing,
    file_writer: std.Io.File.Writer,
    buffer: [4096]u8,
    recorder: core.recorder.Recorder(Ops),
    /// One framed message, the `write` record's data.
    framed: std.Io.Writer.Allocating,

    /// Initialises in place (the writers point into `self`) and writes the
    /// recording's header.
    pub fn init(self: *RecordOutput, io: std.Io, allocator: std.mem.Allocator, file: std.Io.File, f: framing.Framing) !void {
        self.io = io;
        self.file = file;
        self.framing = f;
        self.file_writer = file.writerStreaming(io, &self.buffer);
        self.recorder = try core.recorder.Recorder(Ops).init(io, allocator, &self.file_writer.interface, driver_name);
        errdefer self.recorder.deinit();
        self.framed = .init(allocator);
        try self.file_writer.interface.flush();
    }

    pub fn deinit(self: *RecordOutput) void {
        self.recorder.deinit();
        self.framed.deinit();
    }

    /// Writes one message, framed, as a `write` record caused by `correlation`.
    pub fn write(self: *RecordOutput, body: []const u8, correlation: CorrelationID) !void {
        self.framed.clearRetainingCapacity();
        try framing.encode(self.framing, body, &self.framed.writer);
        const id = correlation.toBytes();
        try self.recorder.begin(.write, &id);
        try self.recorder.str(self.framed.written());
        try self.recorder.end();
        try self.file_writer.interface.flush();
    }

    /// Ends the output: a `close` record, then the end of the stream.
    pub fn close(self: *RecordOutput, correlation: CorrelationID) !void {
        defer self.file.close(self.io);
        const id = correlation.toBytes();
        try self.recorder.begin(.close, &id);
        try self.recorder.end();
        try self.file_writer.interface.flush();
    }
};

// ---------------------------------------------------------------------------
// Tests: both transports compile in every build, so both are tested in every
// build; the driver-level tests (`app_test.zig`) pick by the build option.

const testing = std.testing;

/// A pipe as two files: `[0]` reads what `[1]` writes. Blocking on both
/// ends, like stdin and stdout.
pub fn testPipe() ![2]std.Io.File {
    const builtin = @import("builtin");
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

/// Everything `file` gives until its end.
pub fn testReadAll(file: std.Io.File) ![]u8 {
    var reader = file.readerStreaming(testing.io, &.{});
    return reader.interface.allocRemaining(testing.allocator, .unlimited);
}

const Recorder = core.recorder.Recorder(Ops);
/// The harness's view: `Ops` plus an op the SUT doesn't know.
const HarnessOps = enum(u16) { unknown = 0, read = 1, write = 2, close = 3, future = 9 };

test "correlationOf takes ids of this build's width and nothing else" {
    const io = testing.io;
    const id = CorrelationID.newSyntheticRoot(io, 7, CorrelationID.hash("harness"));
    const bytes = id.toBytes();
    try testing.expectEqual(id, correlationOf(&bytes));
    try testing.expect(correlationOf(bytes[1..]).isUnset());
    try testing.expect(correlationOf(&(bytes ++ @as([16]u8, @splat(0)))).isUnset());
}

test "FdInput reads chunks and reports the end of the input" {
    const io = testing.io;
    const pipe = try testPipe();
    var input = try FdInput.init(io, testing.allocator, pipe[0], 1024);
    defer input.deinit();
    defer pipe[0].close(io);
    try pipe[1].writeStreamingAll(io, "hello");
    const chunk = (try input.next()).?;
    try testing.expectEqualStrings("hello", chunk.bytes);
    try testing.expect(chunk.correlation.isUnset());
    pipe[1].close(io);
    try testing.expect(try input.next() == null);
}

test "RecordInput reads read records, split anywhere, until close" {
    const io = testing.io;
    const id = CorrelationID.newSyntheticRoot(io, 0, CorrelationID.hash("harness"));
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var rec = try core.recorder.Recorder(HarnessOps).init(io, testing.allocator, &aw.writer, driver_name);
    defer rec.deinit();
    const id_bytes = id.toBytes();
    try rec.begin(.read, &id_bytes);
    try rec.str("Content-Length: 2\r\n\r\n");
    try rec.end();
    // A record the SUT doesn't read, and one of an op it doesn't know.
    try rec.begin(.write, "x");
    try rec.str("ignored");
    try rec.end();
    try rec.begin(.future, "y");
    try rec.end();
    try rec.begin(.read, "not-an-id");
    try rec.str("{}");
    try rec.end();
    const close_id = CorrelationID.newSyntheticRoot(io, 0, CorrelationID.hash("harness:close")).toBytes();
    try rec.begin(.close, &close_id);
    try rec.end();
    // Anything after `close` is not read.
    try rec.begin(.read, &id_bytes);
    try rec.str("late");
    try rec.end();
    const bytes = aw.written();

    for ([_]usize{ bytes.len, 1, 5, 13 }) |step| {
        const pipe = try testPipe();
        defer pipe[0].close(io);
        var input = try RecordInput.init(io, testing.allocator, pipe[0], 1024);
        defer input.deinit();
        var writer = try io.concurrent(writeSlowly, .{ io, pipe[1], bytes, step });
        defer writer.cancel(io) catch {};
        const first = (try input.next()).?;
        try testing.expectEqualStrings("Content-Length: 2\r\n\r\n", first.bytes);
        try testing.expectEqual(id, first.correlation);
        const second = (try input.next()).?;
        try testing.expectEqualStrings("{}", second.bytes);
        try testing.expect(second.correlation.isUnset());
        try testing.expect(input.closed_by.isUnset());
        try testing.expect(try input.next() == null);
        // The close record's own id, not the last read's.
        try testing.expectEqual(CorrelationID.fromBytes(close_id), input.closed_by);
        try testing.expect(try input.next() == null);
        try writer.await(io);
    }
}

test "RecordInput: a whole record of an op it doesn't read, then the end, ends the input cleanly" {
    const io = testing.io;
    const Tail = enum { future, write, future_then_torn };
    for ([_]Tail{ .future, .write, .future_then_torn }) |tail| {
        var aw: std.Io.Writer.Allocating = .init(testing.allocator);
        defer aw.deinit();
        var rec = try core.recorder.Recorder(HarnessOps).init(io, testing.allocator, &aw.writer, driver_name);
        defer rec.deinit();
        try rec.begin(.read, "id");
        try rec.str("one");
        try rec.end();
        switch (tail) {
            .future, .future_then_torn => {
                try rec.begin(.future, "id");
                try rec.str("from a later version");
                try rec.end();
            },
            .write => {
                try rec.begin(.write, "id");
                try rec.str("echo");
                try rec.end();
            },
        }
        const whole = aw.written().len;
        if (tail == .future_then_torn) {
            try rec.begin(.read, "id");
            try rec.str("two");
            try rec.end();
        }
        // The stream ends between records, or (torn) 3 bytes into the last.
        const bytes = aw.written()[0..if (tail == .future_then_torn) whole + 3 else whole];
        for ([_]usize{ bytes.len, 1, 7 }) |step| {
            const pipe = try testPipe();
            defer pipe[0].close(io);
            var input = try RecordInput.init(io, testing.allocator, pipe[0], 1024);
            defer input.deinit();
            var writer = try io.concurrent(writeSlowly, .{ io, pipe[1], bytes, step });
            defer writer.cancel(io) catch {};
            try testing.expectEqualStrings("one", (try input.next()).?.bytes);
            if (tail == .future_then_torn) {
                try testing.expectError(error.TruncatedRecording, input.next());
            } else {
                try testing.expect(try input.next() == null);
                try testing.expect(input.closed_by.isUnset());
            }
            try writer.await(io);
        }
    }
}

/// Writes `bytes` to `file` `step` bytes at a time, then closes it.
fn writeSlowly(io: std.Io, file: std.Io.File, bytes: []const u8, step: usize) !void {
    defer file.close(io);
    var i: usize = 0;
    while (i < bytes.len) {
        const n = @min(step, bytes.len - i);
        try file.writeStreamingAll(io, bytes[i .. i + n]);
        i += n;
    }
}

test "RecordInput refuses a torn stream, a corrupt record and another driver's recording" {
    const io = testing.io;
    const Case = struct { driver: []const u8, cut: usize = 0, flip: ?usize = null, err: anyerror };
    const cases = [_]Case{
        .{ .driver = driver_name, .cut = 3, .err = error.TruncatedRecording },
        .{ .driver = driver_name, .flip = 30, .err = error.InvalidRecording },
        .{ .driver = "amqp", .err = error.UnexpectedDriver },
    };
    for (cases) |case| {
        var aw: std.Io.Writer.Allocating = .init(testing.allocator);
        defer aw.deinit();
        var rec = try Recorder.init(io, testing.allocator, &aw.writer, case.driver);
        defer rec.deinit();
        try rec.begin(.read, "id");
        try rec.str("data");
        try rec.end();
        const bytes = aw.written();
        if (case.flip) |at| bytes[at] ^= 0xFF;
        const pipe = try testPipe();
        defer pipe[0].close(io);
        try pipe[1].writeStreamingAll(io, bytes[0 .. bytes.len - case.cut]);
        pipe[1].close(io);
        var input = try RecordInput.init(io, testing.allocator, pipe[0], 1024);
        defer input.deinit();
        try testing.expectError(case.err, input.next());
    }
}

test "RecordOutput writes a stream recording: framed write records, then close" {
    const io = testing.io;
    const pipe = try testPipe();
    defer pipe[0].close(io);
    var out: RecordOutput = undefined;
    try out.init(io, testing.allocator, pipe[1], .content_length);
    defer out.deinit();
    const id = CorrelationID.newRoot(io, 0, CorrelationID.hash("sut"));
    try out.write("{}", id);
    try out.close(id);

    const bytes = try testReadAll(pipe[0]);
    defer testing.allocator.free(bytes);
    var r: core.reader.Reader(Ops) = .{ .buffer = bytes, .allocator = testing.allocator };
    const header = try r.header();
    try testing.expectEqual(@as(u8, 4), header.version);
    try testing.expectEqualStrings(driver_name, header.driver);
    const write_record = (try r.next()).?;
    try testing.expectEqual(Ops.write, write_record.op);
    try testing.expectEqual(id, correlationOf(write_record.correlation));
    try testing.expectEqualStrings("Content-Length: 2\r\n\r\n{}", try r.str());
    const close_record = (try r.next()).?;
    try testing.expectEqual(Ops.close, close_record.op);
    try testing.expectEqual(id, correlationOf(close_record.correlation));
    try testing.expect(try r.next() == null);
}

test "FdOutput writes framed bytes; a message the framing can't carry writes nothing" {
    const io = testing.io;
    const pipe = try testPipe();
    defer pipe[0].close(io);
    var out: FdOutput = undefined;
    try out.init(io, testing.allocator, pipe[1], .newline);
    defer out.deinit();
    try out.write("one", .unset);
    try testing.expectError(error.InvalidMessage, out.write("t\nwo", .unset));
    try out.write("three", .unset);
    try out.close(.unset);
    const bytes = try testReadAll(pipe[0]);
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings("one\nthree\n", bytes);
}
