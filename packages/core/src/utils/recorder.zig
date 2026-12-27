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

/// The KWRC version writers produce. The format is in `KWRC.md`.
pub const current_version: u8 = 4;

/// CRC-32C (Castagnoli): the checksum closing every v4 record.
pub const Crc32c = std.hash.crc.@"CRC-32/ISCSI";

pub const RecordingHeader = struct {
    /// v1-v3: unframed op streams with native-endian lengths; read only.
    /// v4: framed little-endian records with a correlation id each.
    version: u8 = current_version,
    timestamp: i64,
    /// The driver whose ops the records hold. v4 only; empty for v1-v3.
    /// Borrowed from the recording's bytes when read.
    driver: []const u8 = "",
};

/// A KWRC v4 serializer. Writes the header on init; then each record is
/// `begin`, its fields (`str`, `strOpt`, `int`, `intOpt`), and `end`,
/// which frames the record (length, CRC-32C) and writes it to the writer
/// in one `writeAll`. Until `end` nothing of the record reaches the writer,
/// so a failed field leaves no partial record behind.
///
/// Errors besides the writer's and the allocator's: `error.FieldTooLong`
/// (a string over `u32` bytes, a driver name over `u16` bytes),
/// `error.RecordTooLong` (a record over `u32` bytes) and
/// `error.InvalidCorrelation` (an empty correlation id or one over 255 bytes).
///
/// The recorder does not own the writer or any backing file: lifecycle
/// (creation, flushing, finalization) belongs to the caller.
pub fn Recorder(comptime Ops: type) type {
    comptime {
        const tag = @typeInfo(@typeInfo(Ops).@"enum".tag_type).int;
        if (tag.bits > 16 or (tag.signedness == .signed and tag.bits == 16))
            @compileError("KWRC v4 ops are u16: " ++ @typeName(Ops) ++ " does not fit");
    }
    return struct {
        const Self = @This();

        io: std.Io,
        writer: *std.Io.Writer,
        allocator: std.mem.Allocator,
        anchor_key: u64 = 0,
        /// The open record's bytes, length slot first. Reused across records.
        record: std.ArrayList(u8) = .empty,
        open: bool = false,

        /// Writes the header for `driver` (the driver's name, at most
        /// 65535 bytes) through `writer`.
        pub fn init(io: std.Io, allocator: std.mem.Allocator, writer: *std.Io.Writer, driver: []const u8) !Self {
            if (driver.len > std.math.maxInt(u16)) return error.FieldTooLong;
            var self: Self = .{
                .io = io,
                .writer = writer,
                .allocator = allocator,
            };
            try self.header(driver);
            return self;
        }

        pub fn deinit(self: *Self) void {
            self.record.deinit(self.allocator);
        }

        /// Returns a unique placeholder name, owned by the caller.
        pub fn anchor(self: *Self) ![]const u8 {
            const buf = try self.allocator.print("anchor #{}", .{self.anchor_key});
            self.anchor_key += 1;
            return buf;
        }

        fn header(self: *Self, driver: []const u8) !void {
            var fixed: [4 + 1 + 8 + 2]u8 = undefined;
            @memcpy(fixed[0..4], "KWRC");
            fixed[4] = current_version;
            std.mem.writeInt(i64, fixed[5..13], std.Io.Clock.real.now(self.io).toSeconds(), .little);
            std.mem.writeInt(u16, fixed[13..15], @intCast(driver.len), .little);
            try self.writer.writeAll(&fixed);
            try self.writer.writeAll(driver);
        }

        fn append(self: *Self, comptime T: type, value: T) !void {
            var bytes: [@divExact(@bitSizeOf(T), 8)]u8 = undefined;
            std.mem.writeInt(T, &bytes, value, .little);
            try self.record.appendSlice(self.allocator, &bytes);
        }

        /// Starts a record of `operation`, caused by the event whose
        /// correlation id is `correlation` (opaque bytes, 1 to 255 of them).
        /// Starting a record discards one left open by a failed field.
        pub fn begin(self: *Self, operation: Ops, correlation: []const u8) !void {
            if (correlation.len == 0 or correlation.len > std.math.maxInt(u8)) return error.InvalidCorrelation;
            self.record.clearRetainingCapacity();
            self.open = false;
            try self.append(u32, 0); // length, set by `end`
            try self.append(u16, @intCast(@backingInt(operation)));
            try self.append(u8, @intCast(correlation.len));
            try self.record.appendSlice(self.allocator, correlation);
            self.open = true;
        }

        /// `u32` length, then the bytes.
        pub fn str(self: *Self, s: []const u8) !void {
            std.debug.assert(self.open);
            if (s.len > std.math.maxInt(u32)) return error.FieldTooLong;
            try self.append(u32, @intCast(s.len));
            try self.record.appendSlice(self.allocator, s);
        }

        /// `u8` present (0/1), then `str` when present: `null` and `""` differ.
        pub fn strOpt(self: *Self, s: ?[]const u8) !void {
            std.debug.assert(self.open);
            try self.append(u8, @intFromBool(s != null));
            if (s) |string| try self.str(string);
        }

        /// A fixed-width little-endian integer.
        pub fn int(self: *Self, comptime T: type, value: T) !void {
            std.debug.assert(self.open);
            try self.append(T, value);
        }

        /// `u8` present (0/1), then the integer when present.
        pub fn intOpt(self: *Self, comptime T: type, value: ?T) !void {
            std.debug.assert(self.open);
            try self.append(u8, @intFromBool(value != null));
            if (value) |v| try self.append(T, v);
        }

        /// Frames the open record and writes it: the length covers op,
        /// correlation and fields; the CRC-32C covers everything before it.
        pub fn end(self: *Self) !void {
            std.debug.assert(self.open);
            self.open = false;
            const len = self.record.items.len - 4;
            if (len > std.math.maxInt(u32)) return error.RecordTooLong;
            std.mem.writeInt(u32, self.record.items[0..4], @intCast(len), .little);
            try self.append(u32, Crc32c.hash(self.record.items));
            try self.writer.writeAll(self.record.items);
        }
    };
}

const TestOps = enum { unknown, ping };

test "recorder writes a v4 header and framed little-endian records (golden)" {
    var buf: [128]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    const before = std.Io.Clock.real.now(std.testing.io).toSeconds();
    var r = try Recorder(TestOps).init(std.testing.io, std.testing.allocator, &w, "test");
    defer r.deinit();
    const after = std.Io.Clock.real.now(std.testing.io).toSeconds();
    try r.begin(.ping, &.{ 0xAA, 0xBB });
    try r.str("hi");
    try r.strOpt(null);
    try r.strOpt("");
    try r.intOpt(u64, 0x0102);
    try r.intOpt(u64, null);
    try r.int(i32, -2);
    try r.end();

    // The timestamp is the one byte range not known up front.
    const timestamp = std.mem.readInt(i64, buf[5..13], .little);
    try std.testing.expect(before <= timestamp and timestamp <= after);
    var golden = ("KWRC" ++ [_]u8{4} ++ @as([8]u8, @splat(0)) ++ [_]u8{
        4, 0, 't', 'e', 's', 't', // driver name
        31, 0, 0, 0, // record length: op through the last field
        1, 0, // op: ping
        2, 0xAA, 0xBB, // correlation
        2, 0, 0, 0, 'h', 'i', // str "hi"
        0, // str? null
        1, 0, 0, 0, 0, // str? ""
        1, 0x02, 0x01, 0, 0, 0, 0, 0, 0, // int? 0x0102
        0, // int? null
        0xFE, 0xFF, 0xFF, 0xFF, // i32 -2
        0x29, 0xE1, 0xB2, 0xA8, // CRC-32C of the record so far
    }).*;
    @memcpy(golden[5..13], buf[5..13]);
    try std.testing.expectEqualSlices(u8, &golden, w.buffered());
    // The CRC covers length, op, correlation and fields.
    const record = golden[19..];
    try std.testing.expectEqual(Crc32c.hash(record[0 .. record.len - 4]), std.mem.readInt(u32, record[record.len - 4 ..][0..4], .little));
}

test "CRC-32C is the Castagnoli checksum" {
    // The standard check value of CRC-32C.
    try std.testing.expectEqual(@as(u32, 0xE3069283), Crc32c.hash("123456789"));
}

test "recorder refuses an empty or over-long correlation id" {
    var buf: [600]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    var r = try Recorder(TestOps).init(std.testing.io, std.testing.allocator, &w, "test");
    defer r.deinit();
    const header_len = w.end;
    try std.testing.expectError(error.InvalidCorrelation, r.begin(.ping, ""));
    try std.testing.expectError(error.InvalidCorrelation, r.begin(.ping, &@as([256]u8, @splat(1))));
    try std.testing.expectEqual(header_len, w.end);
    // 255 bytes is the most a u8 length holds.
    try r.begin(.ping, &@as([255]u8, @splat(1)));
    try r.end();
    try std.testing.expectEqual(header_len + 4 + 2 + 1 + 255 + 4, w.end);
}

// Ref all decls — Recorder is a generic; it is instantiated concretely by
// the tests here and by kw-amqp's DurableCacheClient.
comptime {
    std.testing.refAllDecls(@This());
}
