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

//! Reading a recorder's file while the recorder still writes to it.
//!
//! `kwev.append` only ever adds records, each with a checksum, and puts an end
//! marker after the last one. So the records up to a valid marker are final,
//! and a copy of the file that was made in the middle of a write is recognized
//! by the marker that is missing. Records are never changed later: whoever has
//! those up to some place can ask for the ones after it.
const std = @import("std");
const kwev = @import("kwev.zig");
const structures = @import("structure.zig");

const Crc32c = std.hash.crc.@"CRC-32/ISCSI";

const magic = "KWEV";
const stream_name = "SEV2";

pub const Written = struct {
    /// Where the first record begins.
    head: usize,
    /// Where the last whole record ends.
    end: usize,
    records: usize,
    /// Whether an end marker follows. Without it the file was caught in the
    /// middle of a write, or its program died in one.
    whole: bool,
    salt: [32]u8,
};

/// What `bytes`, a copy of a recorder's file, holds. Null when it is no such
/// file. `from`: a place that must be between two records, as an earlier `end`
/// is; `error.NotBetweenRecords` when it isn't.
pub fn written(bytes: []const u8, from: ?usize) error{NotBetweenRecords}!?Written {
    var at: usize = magic.len;
    if (!std.mem.startsWith(u8, bytes, magic)) return null;
    // The chunks before the stream: the link to the definitions.
    while (true) {
        if (bytes.len - at < 12) return null;
        const name = bytes[at..][0..4];
        if (std.mem.eql(u8, name, stream_name)) break;
        if (!std.ascii.isAlphanumeric(name[0])) return null;
        const size = std.math.cast(usize, std.mem.readInt(u64, bytes[at + 4 ..][0..8], .big)) orelse return null;
        const rest = bytes.len - at - 12;
        if (rest < 4 or size > rest - 4) return null;
        at += 12 + size + 4;
    }
    if (bytes.len - at < 4 + 2 + 32) return null;
    if (std.mem.readInt(u16, bytes[at + 4 ..][0..2], .big) != structures.wide_format_version) return null;
    var out: Written = .{ .head = at + 38, .end = at + 38, .records = 0, .whole = false, .salt = bytes[at + 6 ..][0..32].* };
    var met = from == null;
    while (true) {
        if (from == out.end) met = true;
        const rest = bytes[out.end..];
        if (rest.len < 4) break;
        const size = std.mem.readInt(u32, rest[0..4], .big);
        if (size == 0) {
            out.whole = rest.len >= kwev.stream_marker_len and std.mem.eql(u8, rest[0..kwev.stream_marker_len], &marker(out.salt));
            break;
        }
        if (rest.len - 4 < 4 or size > rest.len - 8) break;
        var crc = Crc32c.init();
        crc.update(&out.salt);
        crc.update(rest[0 .. 4 + size]);
        if (std.mem.readInt(u32, rest[4 + size ..][0..4], .big) != crc.final()) break;
        out.end += 8 + size;
        out.records += 1;
    }
    return if (met) out else error.NotBetweenRecords;
}

/// A file with the records of `bytes` from `from` to `w.end`, with the same
/// link. `w` is what `written` said about the same bytes and place.
pub fn cut(allocator: std.mem.Allocator, bytes: []const u8, w: Written, from: usize) ![]u8 {
    std.debug.assert(from >= w.head and from <= w.end);
    return std.mem.concat(allocator, u8, &.{ bytes[0..w.head], bytes[from..w.end], &marker(w.salt) });
}

fn marker(salt: [32]u8) [kwev.stream_marker_len]u8 {
    var out: [kwev.stream_marker_len]u8 = undefined;
    const body = "\x00\x00\x00\x00".* ++ salt ++ stream_name.*;
    out[0..body.len].* = body;
    std.mem.writeInt(u32, out[body.len..], Crc32c.hash(&body), .big);
    return out;
}

const TestEvent = struct {
    event_type: enum(u16) { ping = 100 } = .ping,
    event_data: union(enum) { fake: union(enum) { ping: struct { a: u32 } } },
    properties: struct { attempts: u8 = 0, correlation_id: @import("kw-core").correlation.CorrelationID = .unset } = .{},

    fn of(a: u32) TestEvent {
        return .{ .event_data = .{ .fake = .{ .ping = .{ .a = a } } } };
    }
};

fn expectRecords(bytes: []const u8, expected: []const u32) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fixed = std.Io.Reader.fixed(bytes);
    var reader = @import("reader.zig").Reader{ .reader = &fixed };
    const chunks = try reader.readAll(arena.allocator());
    try std.testing.expectEqual(2, chunks.len);
    try std.testing.expectEqualStrings("1-static.kwev", chunks[0].link.rel);
    const got = chunks[1].streamed_event;
    try std.testing.expect(got.sealed);
    try std.testing.expectEqual(expected.len, got.records.len);
    for (expected, got.records) |a, e| {
        var buf: [32]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&buf, ".{{.a={d}}}", .{a}), e.data);
    }
}

test "what is finished can be cut out, and later what came after it" {
    const allocator = std.testing.allocator;
    // As large as the recorder makes it from the start.
    var buf: [4096]u8 = @splat(0);
    var w = std.Io.Writer.fixed(&buf);
    const salt: [32]u8 = @splat(0xAB);
    try kwev.next(&w, "1-static.kwev", salt);
    const none = (try written(&buf, null)).?;
    try std.testing.expect(none.whole and none.records == 0 and none.head == none.end);

    for (0..3) |i| try kwev.append(&w, salt, TestEvent.of(@intCast(i)));
    const first = (try written(&buf, none.end)).?;
    try std.testing.expect(first.whole and first.records == 3);
    const a = try cut(allocator, &buf, first, first.head);
    defer allocator.free(a);
    try expectRecords(a, &.{ 0, 1, 2 });

    for (3..5) |i| try kwev.append(&w, salt, TestEvent.of(@intCast(i)));
    // Finished meanwhile, and cut to its size.
    const second = (try written(w.buffered(), first.end)).?;
    try std.testing.expect(second.whole and second.records == 5);
    const b = try cut(allocator, w.buffered(), second, first.end);
    defer allocator.free(b);
    try expectRecords(b, &.{ 3, 4 });
    try std.testing.expectEqual(second.end, (try written(&buf, second.end)).?.end);
    try std.testing.expectError(error.NotBetweenRecords, written(&buf, first.end + 1));
    try std.testing.expectError(error.NotBetweenRecords, written(&buf, second.end + 100));
}

test "every moment of a write is either before it or not whole" {
    var buf: [1024]u8 = @splat(0);
    var w = std.Io.Writer.fixed(&buf);
    const salt: [32]u8 = @splat(0xCD);
    try kwev.next(&w, "1-static.kwev", salt);
    try kwev.append(&w, salt, TestEvent.of(1));
    const before = (try written(&buf, null)).?;
    const old = buf;
    try kwev.append(&w, salt, TestEvent.of(2));
    const after = (try written(&buf, null)).?;
    // Byte by byte from the front, as far as the new marker's end.
    for (before.end..w.end + 1) |n| {
        var mixed = old;
        @memcpy(mixed[0..n], buf[0..n]);
        const got = (try written(&mixed, before.end)).?;
        if (!got.whole) continue;
        try std.testing.expect(got.end == before.end or std.mem.eql(u8, &mixed, &buf));
    }
    // A program that died in it: its whole records count.
    const torn = (try written(buf[0 .. w.end - 1], before.end)).?;
    try std.testing.expect(!torn.whole and torn.end == after.end and torn.records == 2);
}

test "other files" {
    for ([_][]const u8{ "", "KWE", "KWEV", "nothing like it", "KWEVLINK\xff\xff\xff\xff\xff\xff\xff\xff", "KWEVSEV2\x00\x01short", "KWEV\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" }) |bytes| {
        try std.testing.expectEqual(null, try written(bytes, null));
    }
}
