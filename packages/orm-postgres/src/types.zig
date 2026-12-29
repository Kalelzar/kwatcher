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

//! Column types that Zig has no type of its own for.

const std = @import("std");

/// A `uuid` column.
pub const Uuid = struct {
    bytes: [16]u8,

    /// A new one that sorts by its time (version 7).
    pub fn v7(io: std.Io) Uuid {
        var bytes: [16]u8 = undefined;
        io.random(&bytes);
        const ms: u48 = @intCast(std.Io.Clock.real.now(io).toMilliseconds());
        std.mem.writeInt(u48, bytes[0..6], ms, .big);
        bytes[6] = (bytes[6] & 0x0f) | 0x70;
        bytes[8] = (bytes[8] & 0x3f) | 0x80;
        return .{ .bytes = bytes };
    }

    pub fn parse(text: []const u8) error{InvalidUuid}!Uuid {
        if (text.len != 36) return error.InvalidUuid;
        var digits: [32]u8 = undefined;
        var n: usize = 0;
        for (text, 0..) |c, i| {
            switch (i) {
                8, 13, 18, 23 => if (c != '-') return error.InvalidUuid,
                else => {
                    digits[n] = c;
                    n += 1;
                },
            }
        }
        var res: Uuid = undefined;
        _ = std.fmt.hexToBytes(&res.bytes, &digits) catch return error.InvalidUuid;
        return res;
    }

    pub fn toString(self: Uuid) [36]u8 {
        const hex = std.fmt.bytesToHex(self.bytes, .lower);
        var res: [36]u8 = undefined;
        var at: usize = 0;
        for (&res, 0..) |*c, i| {
            switch (i) {
                8, 13, 18, 23 => c.* = '-',
                else => {
                    c.* = hex[at];
                    at += 1;
                },
            }
        }
        return res;
    }

    pub fn eql(a: Uuid, b: Uuid) bool {
        return std.mem.eql(u8, &a.bytes, &b.bytes);
    }

    pub fn format(self: Uuid, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll(&self.toString());
    }

    pub fn jsonStringify(self: Uuid, jw: anytype) !void {
        try jw.write(&self.toString());
    }

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Uuid {
        const text = try std.json.innerParse([]const u8, allocator, source, options);
        return parse(text) catch error.UnexpectedToken;
    }
};

/// A `timestamptz` column: microseconds since 1970, which is all that Postgres
/// keeps of one.
pub const Timestamp = struct {
    us: i64,

    pub fn now(io: std.Io) Timestamp {
        return .{ .us = @intCast(std.Io.Clock.real.now(io).toMicroseconds()) };
    }
};

/// A `jsonb` column, as text. What comes back means the same as what went in,
/// but Postgres orders the keys and sets the spaces its own way.
pub const Json = struct {
    text: []const u8,
};

test "Uuid: text and back" {
    const text = "0190163d-8694-739b-aea5-966c26f8ad91";
    const id = try Uuid.parse(text);
    try std.testing.expectEqualStrings(text, &id.toString());
    try std.testing.expectError(error.InvalidUuid, Uuid.parse("0190163d-8694-739b-aea5-966c26f8ad9"));
    try std.testing.expectError(error.InvalidUuid, Uuid.parse("0190163dx8694-739b-aea5-966c26f8ad91"));
    try std.testing.expectError(error.InvalidUuid, Uuid.parse("0190163d-8694-739b-aea5-966c26f8ad9g"));
}

test "Uuid: v7 has its version, its variant and the time" {
    const io = std.testing.io;
    const a = Uuid.v7(io);
    try std.testing.expectEqual(7, a.bytes[6] >> 4);
    try std.testing.expectEqual(2, a.bytes[8] >> 6);
    const ms = std.mem.readInt(u48, a.bytes[0..6], .big);
    const now: i64 = @intCast(std.Io.Clock.real.now(io).toMilliseconds());
    try std.testing.expect(@abs(now - @as(i64, ms)) < 10_000);
    try std.testing.expect(!a.eql(Uuid.v7(io)));
}
