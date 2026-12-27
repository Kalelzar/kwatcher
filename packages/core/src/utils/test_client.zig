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

//! The plumbing KWSPEC test-client builds share (design §5.4, §8): the fds a
//! harness hands the SUT in its environment, and KWRC v4 recordings
//! streamed over them a record at a time. `KWRC.md` ("Test clients",
//! "Control channel") has the conventions.

const std = @import("std");
const builtin = @import("builtin");
const reader = @import("reader.zig");
const recorder = @import("recorder.zig");

const File = std.Io.File;

/// A mount's fds are named by this prefix and the mount's driver key,
/// upper-cased: `KW_TEST_CLIENT_<KEY>=<read>,<write>`.
pub const env_prefix = "KW_TEST_CLIENT_";

/// The runtime's control channel's fds: `KW_TEST_CONTROL=<read>,<write>`.
pub const control_env = "KW_TEST_CONTROL";

pub const FdsError = error{ TestClientFdsMissing, InvalidTestClientFds };

/// The environment variable naming the fds of the mount `key`, in `buf`.
pub fn envName(buf: []u8, key: []const u8) error{NameTooLong}![]const u8 {
    const len = env_prefix.len + key.len;
    if (len > buf.len) return error.NameTooLong;
    @memcpy(buf[0..env_prefix.len], env_prefix);
    for (key, buf[env_prefix.len..len]) |c, *o| o.* = std.ascii.toUpper(c);
    return buf[0..len];
}

/// The files `environ` names under `name`: `[0]` is read, `[1]` written.
/// The caller owns both.
pub fn fromEnviron(environ: *const std.process.Environ.Map, name: []const u8) FdsError![2]File {
    const value = environ.get(name) orelse return error.TestClientFdsMissing;
    return parseFds(value);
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

/// The number the environment names `file` by.
pub fn handleValue(file: File) usize {
    return if (builtin.os.tag == .windows) @intFromPtr(file.handle) else @intCast(file.handle);
}

/// `<read>,<write>` for `read` and `write`, in `buf`.
pub fn fdsValue(buf: []u8, read: File, write: File) error{NoSpaceLeft}![]const u8 {
    return std.fmt.bufPrint(buf, "{d},{d}", .{ handleValue(read), handleValue(write) });
}

/// A KWRC v4 recording read off a file as it arrives, one whole record at a
/// time. Parse a record with `frameReader`.
pub const FrameStream = struct {
    file_reader: File.Reader,
    buffer: [4096]u8,

    /// Initialises in place: the reader points into `self`.
    pub fn init(self: *FrameStream, io: std.Io, file: File) void {
        self.file_reader = file.readerStreaming(io, &self.buffer);
    }

    /// Reads the recording's header, which must be v4 and name `driver`
    /// (`error.UnexpectedDriver` otherwise). A stream that ends in it is
    /// `error.EndOfStream`.
    pub fn header(self: *FrameStream, driver: []const u8) !void {
        // "KWRC", the version, the timestamp, the driver name's length.
        var head: [15]u8 = undefined;
        try self.read(&head);
        if (!std.mem.eql(u8, head[0..4], "KWRC") or head[4] != recorder.current_version) return error.InvalidRecording;
        const len = std.mem.readInt(u16, head[13..15], .little);
        var name: [64]u8 = undefined;
        if (len != driver.len or len > name.len) return error.UnexpectedDriver;
        try self.read(name[0..len]);
        if (!std.mem.eql(u8, name[0..len], driver)) return error.UnexpectedDriver;
    }

    /// The next record, whole (its length, op, correlation id, fields and
    /// CRC), allocated in `allocator`; null when the stream ends between
    /// records. A stream that ends inside one is `error.TruncatedRecording`.
    pub fn next(self: *FrameStream, allocator: std.mem.Allocator) !?[]u8 {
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

    fn read(self: *FrameStream, buf: []u8) !void {
        self.file_reader.interface.readSliceAll(buf) catch |e| switch (e) {
            error.EndOfStream => return error.EndOfStream,
            error.ReadFailed => return self.failure(),
        };
    }

    fn failure(self: *FrameStream) anyerror {
        return self.file_reader.err orelse error.ReadFailed;
    }
};

/// A reader over one record from `FrameStream.next`: `next()` gives its op
/// and correlation id (null when its op is not in `Ops`), then its fields.
/// It borrows `frame`.
pub fn frameReader(comptime Ops: type, frame: []const u8, allocator: std.mem.Allocator) reader.Reader(Ops) {
    return .{ .buffer = frame, .allocator = allocator, .version = recorder.current_version };
}

/// A pipe as two files, for tests: `[0]` reads what `[1]` writes. Blocking
/// on both ends, as a harness's fds are; on Windows a blocked read can be
/// canceled.
pub fn testPipe() ![2]File {
    if (builtin.os.tag == .windows) {
        const handles = try std.testing.io_instance.windowsCreatePipe(.{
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

const testing = std.testing;

test "fds come from the environment as <read>,<write>" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("KW_TEST_CLIENT_GITHUB_API", try envName(&buf, "github_api"));
    try testing.expectError(error.NameTooLong, envName(buf[0..16], "github"));

    const files = try parseFds("3,4");
    try testing.expectEqual(@as(usize, 3), handleValue(files[0]));
    try testing.expectEqual(@as(usize, 4), handleValue(files[1]));
    try testing.expectEqualStrings("3,4", try fdsValue(&buf, files[0], files[1]));
    for ([_][]const u8{ "", "3", "3;4", "x,4", "3,", "-1,4" }) |bad| {
        try testing.expectError(error.InvalidTestClientFds, parseFds(bad));
    }

    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try testing.expectError(error.TestClientFdsMissing, fromEnviron(&environ, control_env));
    try environ.put(control_env, "5");
    try testing.expectError(error.InvalidTestClientFds, fromEnviron(&environ, control_env));
    try environ.put(control_env, "5,6");
    try testing.expectEqual(@as(usize, 6), handleValue((try fromEnviron(&environ, control_env))[1]));
}

const TestOps = enum(u16) { unknown, ping };

test "a frame stream reads a recording a whole record at a time" {
    const io = testing.io;
    const pipe = try testPipe();
    defer pipe[0].close(io);
    {
        defer pipe[1].close(io);
        var buffer: [256]u8 = undefined;
        var fw = pipe[1].writerStreaming(io, &buffer);
        // A writer that knows one op more than the reader.
        var rec = try recorder.Recorder(enum(u16) { unknown, ping, pong }).init(io, testing.allocator, &fw.interface, "test");
        defer rec.deinit();
        try rec.begin(.ping, "id");
        try rec.str("one");
        try rec.end();
        // An op the reader doesn't know: its frame still comes whole.
        try rec.begin(.pong, "id");
        try rec.end();
        try fw.interface.flush();
    }

    var stream: FrameStream = undefined;
    stream.init(io, pipe[0]);
    try stream.header("test");
    const first = (try stream.next(testing.allocator)).?;
    defer testing.allocator.free(first);
    var r = frameReader(TestOps, first, testing.allocator);
    const record = (try r.next()).?;
    try testing.expectEqual(TestOps.ping, record.op);
    try testing.expectEqualStrings("id", record.correlation);
    try testing.expectEqualStrings("one", try r.str());

    const unknown = (try stream.next(testing.allocator)).?;
    defer testing.allocator.free(unknown);
    var u = frameReader(TestOps, unknown, testing.allocator);
    try testing.expectEqual(null, try u.next());
    // The writer closed between records: the end.
    try testing.expectEqual(null, try stream.next(testing.allocator));
}

test "a frame stream refuses another driver's recording, and a stream torn mid-record" {
    const io = testing.io;
    const pipe = try testPipe();
    defer pipe[0].close(io);
    {
        defer pipe[1].close(io);
        var buffer: [256]u8 = undefined;
        var fw = pipe[1].writerStreaming(io, &buffer);
        var rec = try recorder.Recorder(TestOps).init(io, testing.allocator, &fw.interface, "other");
        defer rec.deinit();
        try fw.interface.flush();
    }
    var stream: FrameStream = undefined;
    stream.init(io, pipe[0]);
    try testing.expectError(error.UnexpectedDriver, stream.header("test"));

    const torn = try testPipe();
    defer torn[0].close(io);
    {
        defer torn[1].close(io);
        var buffer: [256]u8 = undefined;
        var fw = torn[1].writerStreaming(io, &buffer);
        var rec = try recorder.Recorder(TestOps).init(io, testing.allocator, &fw.interface, "test");
        defer rec.deinit();
        // A length promising more than follows.
        try fw.interface.writeInt(u32, 64, .little);
        try fw.interface.writeAll("short");
        try fw.interface.flush();
    }
    var torn_stream: FrameStream = undefined;
    torn_stream.init(io, torn[0]);
    try torn_stream.header("test");
    try testing.expectError(error.TruncatedRecording, torn_stream.next(testing.allocator));
}
