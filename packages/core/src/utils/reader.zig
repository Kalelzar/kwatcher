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

const recorder = @import("recorder.zig");
const RecordingHeader = recorder.RecordingHeader;
const Crc32c = recorder.Crc32c;

pub const ReadError = error{ TruncatedRecording, InvalidRecording };

/// The parsing counterpart of `Recorder`: a cursor over one recording's
/// bytes, of any version. `header` reads the version; `next` and the field
/// reads follow it. Hardened against truncated or corrupt input: every read
/// is bounds-checked and returns `error.TruncatedRecording` (the bytes end
/// early: a torn tail) or `error.InvalidRecording` (bytes that cannot be a
/// recording) instead of slicing out of range.
///
/// v4 (`KWRC.md`): `next` checks each record's frame and CRC, skips records
/// whose op `Ops` doesn't have by their length, and bounds the field reads
/// by the record.
/// v1-v3: unframed, native-endian; an unknown op is `InvalidRecording`, and
/// records carry no correlation id.
pub fn Reader(comptime Ops: type) type {
    return struct {
        const Self = @This();
        const OpTag = @typeInfo(Ops).@"enum".tag_type;

        buffer: []const u8,
        allocator: std.mem.Allocator,
        point: u64 = 0,
        /// Set by `header`.
        version: u8 = 0,
        /// v4: where the fields of the record `next` returned end (its CRC
        /// starts there). Null outside a record.
        record_end: ?u64 = null,

        pub const Record = struct {
            op: Ops,
            /// The causing correlation id, as recorded (opaque bytes, of
            /// any width; borrowed from the buffer). Empty in v1-v3.
            correlation: []const u8,
        };

        pub fn init(io: std.Io, allocator: std.mem.Allocator, path: []const u8) !Self {
            const file = try std.Io.Dir.cwd().openFile(io, path, .{});
            defer file.close(io);
            var file_reader = file.reader(io, &.{});
            const buffer = try file_reader.interface.allocRemaining(allocator, .unlimited);
            errdefer allocator.free(buffer);
            return .{
                .buffer = buffer,
                .allocator = allocator,
            };
        }

        pub fn deinit(self: *Self) void {
            self.allocator.free(self.buffer);
        }

        /// No records are left.
        pub fn atEnd(self: *Self) bool {
            return self.checkpoint() >= self.buffer.len;
        }

        /// The position of the next record: after the header or the last
        /// record read (in v4, all of it, whatever fields were read). After
        /// `next` fails in v4, the start of the record it failed on.
        pub fn checkpoint(self: *Self) u64 {
            if (self.record_end) |e| return e + 4;
            return self.point;
        }

        /// Go back to a `checkpoint`.
        pub fn restore(self: *Self, mark: u64) void {
            self.point = mark;
            self.record_end = null;
        }

        fn readBytes(self: *Self, n: u64) ReadError![]const u8 {
            const limit = self.record_end orelse self.buffer.len;
            if (self.point > limit or n > limit - self.point) {
                // Past a v4 record's own length: the fields don't fit the frame.
                return if (self.record_end != null) error.InvalidRecording else error.TruncatedRecording;
            }
            const slice = self.buffer[self.point .. self.point + n];
            self.point += n;
            return slice;
        }

        fn readLittle(self: *Self, comptime T: type) ReadError!T {
            const bytes = try self.readBytes(@divExact(@bitSizeOf(T), 8));
            return std.mem.readInt(T, bytes[0..comptime @divExact(@bitSizeOf(T), 8)], .little);
        }

        /// An integer in its native size. One of fewer bits than its bytes
        /// hold (an op's tag, a presence flag) is read as the bytes and
        /// checked: loading it as `T` is undefined for any other value.
        fn readNative(self: *Self, comptime T: type) ReadError!T {
            const Bytes = @Int(@typeInfo(T).int.signedness, @sizeOf(T) * 8);
            const value = std.mem.bytesToValue(Bytes, try self.readBytes(@sizeOf(T)));
            return std.math.cast(T, value) orelse error.InvalidRecording;
        }

        fn framed(self: *const Self) bool {
            return self.version >= 4;
        }

        pub fn header(self: *Self) !RecordingHeader {
            const hsig = try self.readBytes(4);
            if (!std.mem.eql(u8, hsig, "KWRC")) return error.InvalidRecording;
            const version = try self.readLittle(u8);
            switch (version) {
                1...3 => {
                    const timestamp = try self.readNative(i64);
                    self.version = version;
                    return .{ .version = version, .timestamp = timestamp };
                },
                4 => {
                    const timestamp = try self.readLittle(i64);
                    const driver = try self.readBytes(try self.readLittle(u16));
                    self.version = version;
                    return .{ .version = version, .timestamp = timestamp, .driver = driver };
                },
                else => return error.InvalidRecording,
            }
        }

        /// The next record, or null at the end of the recording.
        pub fn next(self: *Self) ReadError!?Record {
            return switch (self.version) {
                1...3 => self.nextLegacy(),
                4 => self.nextFramed(),
                else => error.InvalidRecording, // `header` first
            };
        }

        fn nextLegacy(self: *Self) ReadError!?Record {
            if (self.point >= self.buffer.len) return null;
            const value = try self.readNative(OpTag);
            const op = std.enums.fromInt(Ops, value) orelse return error.InvalidRecording;
            return .{ .op = op, .correlation = "" };
        }

        fn nextFramed(self: *Self) ReadError!?Record {
            while (true) {
                self.restore(self.checkpoint());
                if (self.point >= self.buffer.len) return null;
                const start = self.point;
                // A torn or corrupt record leaves the checkpoint at its start.
                errdefer self.restore(start);
                const len = try self.readLittle(u32);
                // op (2) + correlation length (1) + at least one id byte.
                if (len < 4) return error.InvalidRecording;
                const end = start + 4 + len;
                if (end + 4 > self.buffer.len) return error.TruncatedRecording;
                const crc = std.mem.readInt(u32, self.buffer[end..][0..4], .little);
                if (crc != Crc32c.hash(self.buffer[start..end])) return error.InvalidRecording;
                self.record_end = end;

                const tag = try self.readLittle(u16);
                const correlation_len = try self.readLittle(u8);
                if (correlation_len == 0) return error.InvalidRecording;
                const correlation = try self.readBytes(correlation_len);
                // An op this reader doesn't know: skipped by its length.
                const op = std.enums.fromInt(Ops, tag) orelse continue;
                return .{ .op = op, .correlation = correlation };
            }
        }

        pub fn str(self: *Self) ReadError![]const u8 {
            const len: u64 = if (self.framed()) try self.readLittle(u32) else try self.readNative(usize);
            return try self.readBytes(len);
        }

        /// v4: a `u8` presence flag. v1-v3 wrote `null` as an empty string,
        /// so there an empty string reads as `null`.
        pub fn strOpt(self: *Self) ReadError!?[]const u8 {
            if (!self.framed()) {
                const len = try self.readNative(usize);
                if (len == 0) return null;
                return try self.readBytes(len);
            }
            if (!try self.present()) return null;
            return try self.str();
        }

        pub fn int(self: *Self, comptime T: type) ReadError!T {
            return if (self.framed()) self.readLittle(T) else self.readNative(T);
        }

        pub fn intOpt(self: *Self, comptime T: type) ReadError!?T {
            if (!self.framed()) {
                const exists = try self.readNative(u1);
                if (exists != 1) return null;
                return try self.readNative(T);
            }
            if (!try self.present()) return null;
            return try self.readLittle(T);
        }

        fn present(self: *Self) ReadError!bool {
            return switch (try self.readLittle(u8)) {
                0 => false,
                1 => true,
                else => error.InvalidRecording,
            };
        }
    };
}

const Recorder = recorder.Recorder;
const TestOps = enum { unknown, ping, note };
/// `TestOps` with an op added in the middle of the numbering.
const NextOps = enum(u16) { unknown = 0, ping = 1, note = 2, future = 300 };

fn testReader(bytes: []const u8) Reader(TestOps) {
    return .{ .buffer = bytes, .allocator = std.testing.allocator };
}

test "reader round-trips recorder output" {
    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    var rec = try Recorder(TestOps).init(std.testing.io, std.testing.allocator, &w, "test");
    defer rec.deinit();
    try rec.begin(.ping, "cid-1");
    try rec.str("hello");
    try rec.strOpt(null);
    try rec.strOpt("");
    try rec.intOpt(u64, 42);
    try rec.intOpt(u64, null);
    try rec.int(i16, -7);
    try rec.end();
    try rec.begin(.note, "cid-2");
    try rec.end();

    var r = testReader(w.buffered());
    const h = try r.header();
    try std.testing.expectEqual(@as(u8, 4), h.version);
    try std.testing.expectEqualStrings("test", h.driver);
    const ping = (try r.next()).?;
    try std.testing.expectEqual(TestOps.ping, ping.op);
    try std.testing.expectEqualStrings("cid-1", ping.correlation);
    try std.testing.expectEqualStrings("hello", try r.str());
    try std.testing.expectEqual(@as(?[]const u8, null), try r.strOpt());
    try std.testing.expectEqualStrings("", (try r.strOpt()).?);
    try std.testing.expectEqual(@as(?u64, 42), try r.intOpt(u64));
    try std.testing.expectEqual(@as(?u64, null), try r.intOpt(u64));
    try std.testing.expectEqual(@as(i16, -7), try r.int(i16));
    const note = (try r.next()).?;
    try std.testing.expectEqual(TestOps.note, note.op);
    try std.testing.expectEqualStrings("cid-2", note.correlation);
    try std.testing.expect(r.atEnd());
    try std.testing.expect((try r.next()) == null);
}

test "reader takes a correlation id of any width: 48 bytes" {
    var id: [48]u8 = undefined;
    for (&id, 0..) |*b, i| b.* = @intCast(i + 1);
    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    var rec = try Recorder(TestOps).init(std.testing.io, std.testing.allocator, &w, "test");
    defer rec.deinit();
    try rec.begin(.ping, &id);
    try rec.str("after the id");
    try rec.end();

    var r = testReader(w.buffered());
    _ = try r.header();
    const record = (try r.next()).?;
    try std.testing.expectEqualSlices(u8, &id, record.correlation);
    try std.testing.expectEqualStrings("after the id", try r.str());
    try std.testing.expect(r.atEnd());
}

test "reader skips an unknown op by its length, unread fields included" {
    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    var rec = try Recorder(NextOps).init(std.testing.io, std.testing.allocator, &w, "test");
    defer rec.deinit();
    try rec.begin(.ping, "a");
    try rec.str("left unread");
    try rec.end();
    try rec.begin(.future, "b");
    try rec.str("a field this reader cannot know");
    try rec.intOpt(u64, 9);
    try rec.end();
    try rec.begin(.note, "c");
    try rec.str("kept");
    try rec.end();

    var r = testReader(w.buffered());
    _ = try r.header();
    try std.testing.expectEqual(TestOps.ping, (try r.next()).?.op);
    const note = (try r.next()).?;
    try std.testing.expectEqual(TestOps.note, note.op);
    try std.testing.expectEqualStrings("c", note.correlation);
    try std.testing.expectEqualStrings("kept", try r.str());
    try std.testing.expect((try r.next()) == null);
}

test "reader reports a torn last record and keeps the records before it" {
    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    var rec = try Recorder(NextOps).init(std.testing.io, std.testing.allocator, &w, "test");
    defer rec.deinit();
    try rec.begin(.ping, "a");
    try rec.str("whole");
    try rec.end();
    // A whole record of an op this reader skips, right before the torn one.
    try rec.begin(.future, "f");
    try rec.str("skipped");
    try rec.end();
    const torn_at = w.end;
    try rec.begin(.note, "b");
    try rec.str("cut short");
    try rec.end();

    // Cut anywhere in the last record: its length, its body, or its CRC.
    for ([_]usize{ 2, 9, w.end - torn_at - 1 }) |keep| {
        var r = testReader(buf[0 .. torn_at + keep]);
        _ = try r.header();
        try std.testing.expectEqual(TestOps.ping, (try r.next()).?.op);
        try std.testing.expectEqualStrings("whole", try r.str());
        try std.testing.expectError(error.TruncatedRecording, r.next());
        // The last whole record ends where the torn one starts.
        try std.testing.expectEqual(@as(u64, torn_at), r.checkpoint());
        try std.testing.expectError(error.TruncatedRecording, r.next());
        try std.testing.expectEqual(@as(u64, torn_at), r.checkpoint());
    }
}

test "reader rejects corrupt v4 records" {
    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    var rec = try Recorder(TestOps).init(std.testing.io, std.testing.allocator, &w, "test");
    defer rec.deinit();
    const start = w.end;
    try rec.begin(.ping, "a");
    try rec.str("x");
    try rec.end();
    const good = buf[0..w.end];

    // A flipped bit anywhere in the record fails its CRC.
    var flipped: [256]u8 = undefined;
    @memcpy(flipped[0..good.len], good);
    flipped[good.len - 6] ^= 1;
    var r = testReader(flipped[0..good.len]);
    _ = try r.header();
    try std.testing.expectError(error.InvalidRecording, r.next());
    try std.testing.expectEqual(@as(u64, start), r.checkpoint());

    // A zero length, a zero correlation length: invalid even with a good CRC.
    for ([_][]const u8{
        &.{ 0, 0, 0, 0 },
        &.{ 4, 0, 0, 0, 1, 0, 0, 'a' },
    }) |body| {
        var bytes: [64]u8 = undefined;
        @memcpy(bytes[0..start], good[0..start]);
        @memcpy(bytes[start..][0..body.len], body);
        std.mem.writeInt(u32, bytes[start + body.len ..][0..4], Crc32c.hash(body), .little);
        var bad = testReader(bytes[0 .. start + body.len + 4]);
        _ = try bad.header();
        try std.testing.expectError(error.InvalidRecording, bad.next());
    }

    // A field read past its record's length.
    var over = testReader(good);
    _ = try over.header();
    _ = (try over.next()).?;
    _ = try over.str();
    try std.testing.expectError(error.InvalidRecording, over.str());
}

/// v1-v3 bytes as the old recorder wrote them: native `usize` lengths,
/// an unframed op tag, `u1` presence.
fn legacyRecording(buf: []u8, version: u8) ![]const u8 {
    var w = std.Io.Writer.fixed(buf);
    try w.writeAll("KWRC");
    try w.writeAll(&std.mem.toBytes(version));
    try w.writeAll(&std.mem.toBytes(@as(i64, 1000)));
    try w.writeAll(&std.mem.toBytes(@backingInt(TestOps.ping)));
    try w.writeAll(&std.mem.toBytes(@as(usize, 5)));
    try w.writeAll("hello");
    try w.writeAll(&std.mem.toBytes(@as(usize, 0))); // strOpt(null)
    try w.writeAll(&std.mem.toBytes(@as(u1, 1)));
    try w.writeAll(&std.mem.toBytes(@as(u64, 42)));
    try w.writeAll(&std.mem.toBytes(@backingInt(TestOps.note)));
    return w.buffered();
}

test "reader keeps reading v1-v3 recordings" {
    for ([_]u8{ 1, 2, 3 }) |version| {
        var buf: [128]u8 = undefined;
        var r = testReader(try legacyRecording(&buf, version));
        const h = try r.header();
        try std.testing.expectEqual(version, h.version);
        try std.testing.expectEqual(@as(i64, 1000), h.timestamp);
        try std.testing.expectEqualStrings("", h.driver);
        const ping = (try r.next()).?;
        try std.testing.expectEqual(TestOps.ping, ping.op);
        try std.testing.expectEqualStrings("", ping.correlation);
        try std.testing.expectEqualStrings("hello", try r.str());
        try std.testing.expectEqual(@as(?[]const u8, null), try r.strOpt());
        try std.testing.expectEqual(@as(?u64, 42), try r.intOpt(u64));
        try std.testing.expectEqual(TestOps.note, (try r.next()).?.op);
        try std.testing.expect(r.atEnd());
    }
}

test "reader errors on truncated v1-v3 input instead of panicking" {
    var buf: [128]u8 = undefined;
    const bytes = try legacyRecording(&buf, 3);
    // Cut the stream mid string body.
    var r = testReader(bytes[0 .. 13 + 1 + @sizeOf(usize) + 2]);
    _ = try r.header();
    _ = try r.next();
    try std.testing.expectError(error.TruncatedRecording, r.str());
}

test "reader rejects bad magic, unknown versions and bad v1-v3 op tags" {
    var r = testReader("NOPE" ++ [_]u8{ 2, 0, 0, 0, 0, 0, 0, 0, 0 });
    try std.testing.expectError(error.InvalidRecording, r.header());

    inline for (.{ 0, 5 }) |version| {
        var v = testReader("KWRC" ++ [_]u8{version} ++ @as([10]u8, @splat(0)));
        try std.testing.expectError(error.InvalidRecording, v.header());
    }

    var r2 = testReader("KWRC" ++ [_]u8{ 3, 0, 0, 0, 0, 0, 0, 0, 0, 0xff });
    _ = try r2.header();
    try std.testing.expectError(error.InvalidRecording, r2.next());

    // A presence flag that is neither 0 nor 1.
    var r3 = testReader("KWRC" ++ [_]u8{ 3, 0, 0, 0, 0, 0, 0, 0, 0, 0xfe });
    _ = try r3.header();
    try std.testing.expectError(error.InvalidRecording, r3.intOpt(u8));
}

comptime {
    std.testing.refAllDecls(@This());
}
