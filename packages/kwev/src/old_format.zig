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

//! The old (narrow) event chunks — EVNT, EMTA, EDAT and SEVT — as files
//! carried them before the wide chunks: u16 counts and lengths, no format
//! version. Writers no longer produce them; readers still read them. This
//! builds old-format fixtures for the readers' and tools' tests, and its own
//! tests pin the old bytes.

const std = @import("std");
const metac = @import("kw-core").meta;
/// CRC-32C; std picks the SSE4.2 instruction when the target has it.
const Crc32c = std.hash.crc.@"CRC-32/ISCSI";
const kwev = @import("structure.zig");
const Writer = @import("writer.zig").Writer;
const StreamingWriter = @import("stream_writer.zig").StreamingWriter;

const field = Writer.field;

/// Like `Writer.writeChunk`, with event chunks in their old form. Needs the
/// whole output in one buffer, as `Writer` does.
pub fn writeChunk(w: *std.Io.Writer, chunk: kwev.ChunkData) !void {
    const name: *const [4]u8 = switch (chunk) {
        .event => "EVNT",
        .event_meta => "EMTA",
        .event_payloads => "EDAT",
        .streamed_event => |s| return writeSevt(w, s),
        else => {
            var writer = Writer{ .writer = w };
            return writer.writeChunk(chunk);
        },
    };
    try w.writeAll(name);
    const size_target = try w.writableArray(8);
    const start = w.end;
    switch (chunk) {
        .event => |e| {
            try w.writeInt(u16, try field(u16, e.events.len), .big);
            for (e.events) |evt| {
                try w.writeInt(u16, evt.event_id, .big);
                try w.writeInt(u16, try field(u16, evt.data.len), .big);
                try w.writeInt(u16, try field(u16, evt.properties.len), .big);
                try w.writeAll(evt.data);
                try w.writeAll(evt.properties);
            }
        },
        .event_meta => |e| {
            try w.writeInt(u16, try field(u16, e.events.len), .big);
            for (e.events) |evt| {
                try w.writeInt(u16, evt.event_id, .big);
                try w.writeInt(u16, try field(u16, evt.properties.len), .big);
                try w.writeAll(evt.properties);
            }
        },
        .event_payloads => |e| {
            try w.writeInt(u16, try field(u16, e.payloads.len), .big);
            for (e.payloads) |p| {
                try w.writeInt(u16, try field(u16, p.data.len), .big);
                try w.writeAll(p.data);
            }
        },
        else => unreachable,
    }
    const end = w.end;
    std.mem.writeInt(u64, size_target, end - start, .big);
    try w.writeInt(u32, Crc32c.hash(w.buffer[start - 12 .. end]), .big);
}

/// A SEVT chunk: name, salt, records whose bodies are EVNT events, and an
/// end marker naming SEVT.
pub fn writeSevt(w: *std.Io.Writer, s: kwev.StreamedEvent) !void {
    try w.writeAll("SEVT");
    try w.writeAll(&s.salt);
    for (s.records) |r| try writeSevtRecord(w, s.salt, r);
    try writeSevtEndMarker(w, s.salt);
}

pub fn writeSevtRecord(w: *std.Io.Writer, salt: [32]u8, r: kwev.Event.EventData) !void {
    var header: [10]u8 = undefined;
    std.mem.writeInt(u32, header[0..4], try field(u32, 6 + r.data.len + r.properties.len), .big);
    std.mem.writeInt(u16, header[4..6], r.event_id, .big);
    std.mem.writeInt(u16, header[6..8], try field(u16, r.data.len), .big);
    std.mem.writeInt(u16, header[8..10], try field(u16, r.properties.len), .big);
    var crc = Crc32c.init();
    crc.update(&salt);
    crc.update(&header);
    crc.update(r.data);
    crc.update(r.properties);
    try w.writeAll(&header);
    try w.writeAll(r.data);
    try w.writeAll(r.properties);
    try w.writeInt(u32, crc.final(), .big);
}

pub fn writeSevtEndMarker(w: *std.Io.Writer, salt: [32]u8) !void {
    var marker: [44]u8 = undefined;
    @memset(marker[0..4], 0);
    marker[4..36].* = salt;
    marker[36..40].* = "SEVT".*;
    std.mem.writeInt(u32, marker[40..44], Crc32c.hash(marker[0..40]), .big);
    try w.writeAll(&marker);
}

/// A whole old-format file, as `Writer.writeAll` lays one out: magic, the
/// chunks, and EOF! unless it ends in SEVT chunks.
pub fn file(allocator: std.mem.Allocator, chunks: []const kwev.ChunkData) ![]u8 {
    // The old forms are never longer than the wide ones.
    var size: usize = 4 + 16;
    for (chunks) |c| size += @intCast(StreamingWriter.encodedLen(c));
    const buf = try allocator.alloc(u8, size);
    var w = std.Io.Writer.fixed(buf);
    try w.writeAll("KWEV");
    for (chunks) |c| try writeChunk(&w, c);
    if (chunks.len == 0 or chunks[chunks.len - 1] != .streamed_event) {
        var writer = Writer{ .writer = &w };
        try writer.writeChunk(.{ .eof = {} });
    }
    return w.buffered();
}

// Golden bytes: what these chunks looked like before the wide chunks (the
// former writer golden tests).

const test_events = [_]kwev.Event.EventData{
    .{ .event_id = 0, .data = "hello", .properties = ".{}" },
    .{ .event_id = 1, .data = "world!", .properties = ".{.a=1}" },
};

test "old EVNT golden bytes" {
    var buf: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeChunk(&w, .{ .event = .{ .events = &test_events } });
    const expected = "EVNT" ++ // chunk name
        "\x00\x00\x00\x00\x00\x00\x00\x23" ++ // payload size = 35
        "\x00\x02" ++ // event count = 2
        "\x00\x00" ++ // event 0: event id = 0
        "\x00\x05" ++ // event 0: data length = 5
        "\x00\x03" ++ // event 0: properties length = 3
        "hello" ++ // event 0: data
        ".{}" ++ // event 0: properties
        "\x00\x01" ++ // event 1: event id = 1
        "\x00\x06" ++ // event 1: data length = 6
        "\x00\x07" ++ // event 1: properties length = 7
        "world!" ++ // event 1: data
        ".{.a=1}" ++ // event 1: properties
        "\x67\x4D\x65\x21"; // CRC32-iSCSI(name ++ size ++ payload)
    try std.testing.expectEqualSlices(u8, expected, w.buffered());
}

test "old SEVT golden bytes" {
    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    var salt: [32]u8 = undefined;
    for (&salt, 1..) |*b, i| b.* = @intCast(i);
    try writeChunk(&w, .{ .streamed_event = .{ .salt = salt, .records = &test_events } });

    const salt_bytes = "\x01\x02\x03\x04\x05\x06\x07\x08" ++
        "\x09\x0A\x0B\x0C\x0D\x0E\x0F\x10" ++
        "\x11\x12\x13\x14\x15\x16\x17\x18" ++
        "\x19\x1A\x1B\x1C\x1D\x1E\x1F\x20";
    const expected = "SEVT" ++ // chunk name (no size field, no chunk CRC)
        salt_bytes ++ // 32-byte per-chunk salt
        "\x00\x00\x00\x0E" ++ // record 0: size = 14
        "\x00\x00" ++ // record 0: event id = 0
        "\x00\x05" ++ // record 0: data length = 5
        "\x00\x03" ++ // record 0: properties length = 3
        "hello" ++ // record 0: data
        ".{}" ++ // record 0: properties
        "\x52\x39\xDC\x58" ++ // record 0: CRC32-iSCSI(salt ++ size ++ body)
        "\x00\x00\x00\x13" ++ // record 1: size = 19
        "\x00\x01" ++ // record 1: event id = 1
        "\x00\x06" ++ // record 1: data length = 6
        "\x00\x07" ++ // record 1: properties length = 7
        "world!" ++ // record 1: data
        ".{.a=1}" ++ // record 1: properties
        "\xE1\x6E\x3E\xBB" ++ // record 1: CRC32-iSCSI(salt ++ size ++ body)
        "\x00\x00\x00\x00" ++ // end marker: u32 of zeroes
        salt_bytes ++ // end marker: salt (must match header)
        "SEVT" ++ // end marker: chunk name
        "\xF1\x13\x4C\xEE"; // end marker: CRC32-iSCSI(zeroes ++ salt ++ name)
    try std.testing.expectEqualSlices(u8, expected, w.buffered());
}

/// An old-format whole file (the former writer golden test): HDRA, DRVS,
/// one EVNT event, EOF!.
pub const whole_file_golden = "KWEV" ++ // magic
    // HDRA
    "HDRA" ++ "\x00\x00\x00\x00\x00\x00\x00\x19" ++
    "\x00\x01" ++ "\x00\x01" ++ "HDRA" ++
    "\x00\x0B" ++ "test-client" ++ "\x00\x03" ++ "\x00\x02" ++
    "\x3E\x77\xEB\xDE" ++
    // DRVS
    "DRVS" ++ "\x00\x00\x00\x00\x00\x00\x00\x16" ++
    "\x00\x01" ++ "\x00\x04" ++ "\x00\x0A" ++ "proc" ++ "ProcDriver" ++ "\x00\x00" ++
    "\xAB\xBA\xAD\x6B" ++
    // EVNT
    "EVNT" ++ "\x00\x00\x00\x00\x00\x00\x00\x10" ++
    "\x00\x01" ++ "\x00\x00" ++ "\x00\x05" ++ "\x00\x03" ++ "hello" ++ ".{}" ++
    "\x95\x85\x77\x24" ++
    // EOF (size field = absolute end-of-file offset = 131)
    "EOF!" ++ "\x00\x00\x00\x00\x00\x00\x00\x83" ++ "\xAA\xAA\xAA\xAA";

test "old whole file golden bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const bytes = try file(arena.allocator(), &.{
        .{ .header_a = .{
            .version = 1,
            .min_version = 1,
            .conf_by = "HDRA".*,
            .client_name = "test-client",
            .client_version = 3,
            .min_client_version = 2,
        } },
        .{ .drivers = .{ .drivers = &.{.{ .name = "proc", .type = "ProcDriver" }} } },
        .{ .event = .{ .events = test_events[0..1] } },
    });
    try std.testing.expectEqualSlices(u8, whole_file_golden, bytes);
}

comptime {
    metac.refAllDeclsRecursive(@This());
}
