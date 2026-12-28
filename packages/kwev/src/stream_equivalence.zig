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

//! Equivalence suite: the streaming Writer/Reader must match the in-memory
//! ones. Every case runs through both writers (bytes must be identical) and
//! both readers (chunks must be identical), including through small buffers
//! that split fields at every boundary, every truncation of the file, and
//! bit flips.
//!
//! One known, deliberate difference (see stream_reader.zig): on a corrupted
//! framed chunk both readers must fail, but the error may differ (the
//! streaming reader checks the CRC before parsing).

const std = @import("std");
const kwev = @import("structure.zig");
const Writer = @import("writer.zig").Writer;
const Reader = @import("reader.zig").Reader;
const StreamingWriter = @import("stream_writer.zig").StreamingWriter;
const StreamingReader = @import("stream_reader.zig").StreamingReader;
const Crc32c = std.hash.crc.@"CRC-32/ISCSI";

const t = std.testing;
const ChunkData = kwev.ChunkData;

// === Comparison ===

fn expectChunkEql(e: ChunkData, a: ChunkData) !void {
    try t.expectEqual(std.meta.activeTag(e), std.meta.activeTag(a));
    switch (e) {
        .header_a => |x| {
            const y = a.header_a;
            try t.expectEqual(x.version, y.version);
            try t.expectEqual(x.min_version, y.min_version);
            try t.expectEqualSlices(u8, &x.conf_by, &y.conf_by);
            try t.expectEqualSlices(u8, x.client_name, y.client_name);
            try t.expectEqual(x.client_version, y.client_version);
            try t.expectEqual(x.min_client_version, y.min_client_version);
        },
        .drivers => |x| {
            try t.expectEqual(x.drivers.len, a.drivers.drivers.len);
            for (x.drivers, a.drivers.drivers) |p, q| {
                try t.expectEqualSlices(u8, p.name, q.name);
                try t.expectEqualSlices(u8, p.type, q.type);
            }
        },
        .event_type => |x| {
            const y = a.event_type;
            try t.expectEqual(x.driver_id, y.driver_id);
            try t.expectEqual(x.mappings.len, y.mappings.len);
            for (x.mappings, y.mappings) |p, q| {
                try t.expectEqual(p.value, q.value);
                try t.expectEqualSlices(u8, p.identifier, q.identifier);
            }
        },
        .route_op_hash => |x| {
            const y = a.route_op_hash;
            try t.expectEqual(x.driver_id, y.driver_id);
            try t.expectEqual(x.mappings.len, y.mappings.len);
            for (x.mappings, y.mappings) |p, q| {
                try t.expectEqual(p.hash, q.hash);
                try t.expectEqualSlices(u8, p.identifier, q.identifier);
            }
        },
        .crpt => |x| try t.expectEqual(x, a.crpt),
        .dict => |x| {
            const y = a.dict;
            try t.expectEqual(x.id, y.id);
            try t.expectEqual(x.version, y.version);
            try t.expectEqual(x.algorithm, y.algorithm);
            try t.expectEqualSlices(u8, x.dictionary, y.dictionary);
        },
        .link => |x| {
            try t.expectEqual(std.meta.activeTag(x), std.meta.activeTag(a.link));
            switch (x) {
                .rel => |s| try t.expectEqualSlices(u8, s, a.link.rel),
                .abs => |s| try t.expectEqualSlices(u8, s, a.link.abs),
                .http => |s| try t.expectEqualSlices(u8, s, a.link.http),
                .jump => |j| {
                    try t.expectEqual(j.offset, a.link.jump.offset);
                    try t.expectEqualSlices(u8, &j.name, &a.link.jump.name);
                },
            }
        },
        .event => |x| try expectRecordsEql(x.events, a.event.events),
        .event_meta => |x| {
            const y = a.event_meta;
            try t.expectEqual(x.events.len, y.events.len);
            for (x.events, y.events) |p, q| {
                try t.expectEqual(p.event_id, q.event_id);
                try t.expectEqualSlices(u8, p.properties, q.properties);
            }
        },
        .event_payloads => |x| {
            const y = a.event_payloads;
            try t.expectEqual(x.payloads.len, y.payloads.len);
            for (x.payloads, y.payloads) |p, q| try t.expectEqualSlices(u8, p.data, q.data);
        },
        .ecpt => |x| {
            const y = a.ecpt;
            try t.expectEqualSlices(u8, &x.key_id, &y.key_id);
            try t.expectEqualSlices(u8, &x.nonce, &y.nonce);
            try t.expectEqualSlices(u8, x.encrypted_data, y.encrypted_data);
            try t.expectEqualSlices(u8, &x.auth_tag, &y.auth_tag);
        },
        .evnc => |x| {
            const y = a.evnc;
            try t.expectEqual(x.compression, y.compression);
            try t.expectEqual(x.dictionary_id, y.dictionary_id);
            try t.expectEqual(x.dictionary_version, y.dictionary_version);
            try t.expectEqual(x.uncompressed_size, y.uncompressed_size);
            try t.expectEqualSlices(u8, x.compressed_data, y.compressed_data);
        },
        .streamed_event => |x| {
            const y = a.streamed_event;
            try t.expectEqualSlices(u8, &x.salt, &y.salt);
            try t.expectEqual(x.sealed, y.sealed);
            try expectRecordsEql(x.records, y.records);
        },
        .eof => {},
    }
}

fn expectRecordsEql(e: []const kwev.Event.EventData, a: []const kwev.Event.EventData) !void {
    try t.expectEqual(e.len, a.len);
    for (e, a) |p, q| {
        try t.expectEqual(p.event_id, q.event_id);
        try t.expectEqualSlices(u8, p.data, q.data);
        try t.expectEqualSlices(u8, p.properties, q.properties);
    }
}

fn expectChunksEql(e: []const ChunkData, a: []const ChunkData) !void {
    try t.expectEqual(e.len, a.len);
    for (e, a) |p, q| try expectChunkEql(p, q);
}

/// `chunk` as `skip_events` returns it: event payloads emptied.
fn skipped(chunk: ChunkData) ChunkData {
    return switch (chunk) {
        .event => .{ .event = .{ .events = &.{} } },
        .event_meta => .{ .event_meta = .{ .events = &.{} } },
        .event_payloads => .{ .event_payloads = .{ .payloads = &.{} } },
        .ecpt => .{ .ecpt = StreamingReader.skipped_ecpt },
        .evnc => |e| blk: {
            var c = e;
            c.compressed_data = &.{};
            break :blk .{ .evnc = c };
        },
        .streamed_event => |s| blk: {
            var c = s;
            c.records = &.{};
            break :blk .{ .streamed_event = c };
        },
        else => chunk,
    };
}

const Outcome = union(enum) {
    ok: []const ChunkData,
    err: anyerror,
};

fn expectSameOutcome(e: Outcome, a: Outcome) !void {
    switch (e) {
        .err => |x| switch (a) {
            .err => |y| try t.expectEqual(x, y),
            .ok => return error.TestExpectedError,
        },
        .ok => |x| switch (a) {
            .err => |y| return y,
            .ok => |y| try expectChunksEql(x, y),
        },
    }
}

// === Running the implementations ===

fn writeOld(allocator: std.mem.Allocator, chunks: []const ChunkData) ![]u8 {
    var size: usize = 4;
    for (chunks) |c| size += @intCast(StreamingWriter.encodedLen(c));
    size += 16;
    const buf = try allocator.alloc(u8, size);
    var w = std.Io.Writer.fixed(buf);
    var writer = Writer{ .writer = &w };
    const n = try writer.writeAll(chunks);
    return buf[0..n];
}

/// Streaming write through a `buffer_len`-byte writer buffer (0 = straight
/// into an allocating sink).
fn writeNew(allocator: std.mem.Allocator, chunks: []const ChunkData, buffer_len: usize) ![]u8 {
    var sink = std.Io.Writer.Allocating.init(allocator);
    var n: u64 = undefined;
    if (buffer_len == 0) {
        var writer = StreamingWriter{ .writer = &sink.writer };
        n = try writer.writeAll(chunks);
    } else {
        const buf = try allocator.alloc(u8, buffer_len);
        var indirect = std.testing.WriterIndirect.init(&sink.writer, buf);
        var writer = StreamingWriter{ .writer = &indirect.interface };
        n = try writer.writeAll(chunks);
        try indirect.interface.flush();
    }
    const out = sink.written();
    try t.expectEqual(@as(u64, out.len), n);
    return out;
}

fn readOld(allocator: std.mem.Allocator, bytes: []const u8) Outcome {
    var r = std.Io.Reader.fixed(bytes);
    var reader = Reader{ .reader = &r };
    return if (reader.readAll(allocator)) |c| .{ .ok = c } else |e| .{ .err = e };
}

const Feed = struct {
    /// Reader buffer size.
    buffer: usize,
    /// Most bytes handed over per underlying read.
    per_call: usize,
};

const feeds = [_]Feed{
    .{ .buffer = 1, .per_call = 1 },
    .{ .buffer = 3, .per_call = 2 },
    .{ .buffer = 7, .per_call = 5 },
    .{ .buffer = 16, .per_call = 3 },
    .{ .buffer = 64, .per_call = 64 },
    .{ .buffer = 4096, .per_call = 4096 },
};

/// Streaming read through a small buffer fed a few bytes per call; null
/// feed means a fixed reader over the whole input.
fn readNew(allocator: std.mem.Allocator, bytes: []const u8, feed: ?Feed, skip: bool) Outcome {
    return readNewInner(allocator, bytes, feed, skip) catch |e| .{ .err = e };
}

fn readNewInner(allocator: std.mem.Allocator, bytes: []const u8, feed: ?Feed, skip: bool) !Outcome {
    // Copy so the result cannot alias the input (the streaming reader owns
    // what it returns); the copy is scribbled over after reading.
    const input = try allocator.dupe(u8, bytes);
    defer @memset(input, 0xA5);
    if (feed) |f| {
        const buf = try allocator.alloc(u8, f.buffer);
        var src = std.testing.Reader.init(buf, &.{.{ .buffer = input }});
        src.artificial_limit = .limited(f.per_call);
        var reader = StreamingReader{ .reader = &src.interface, .skip_events = skip };
        return .{ .ok = try reader.readAll(allocator) };
    }
    var r = std.Io.Reader.fixed(input);
    var reader = StreamingReader{ .reader = &r, .skip_events = skip };
    return .{ .ok = try reader.readAll(allocator) };
}

fn expectOk(o: Outcome) ![]const ChunkData {
    return switch (o) {
        .ok => |c| c,
        .err => |e| e,
    };
}

// === The checks every case goes through ===

/// Both writers, both readers, every feed, plus skip mode.
fn checkCase(chunks: []const ChunkData) !void {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const old = try writeOld(a, chunks);
    try t.expectEqualSlices(u8, old, try writeNew(a, chunks, 0));
    for ([_]usize{ 1, 2, 5, 13, 4096 }) |len| {
        try t.expectEqualSlices(u8, old, try writeNew(a, chunks, len));
    }

    const expected = readOld(a, old);
    const expected_chunks = try expectOk(expected);
    // The input chunks come back, plus the EOF! the writers append.
    try t.expectEqual(chunks.len + @intFromBool(!endsStreaming(chunks)), expected_chunks.len);
    try expectChunksEql(chunks, expected_chunks[0..chunks.len]);

    try expectSameOutcome(expected, readNew(a, old, null, false));
    for (feeds) |f| try expectSameOutcome(expected, readNew(a, old, f, false));

    const skip_expected = try a.alloc(ChunkData, expected_chunks.len);
    for (expected_chunks, skip_expected) |c, *s| s.* = skipped(c);
    try expectSameOutcome(.{ .ok = skip_expected }, readNew(a, old, null, true));
    for (feeds) |f| try expectSameOutcome(.{ .ok = skip_expected }, readNew(a, old, f, true));
}

fn endsStreaming(chunks: []const ChunkData) bool {
    return chunks.len != 0 and std.meta.activeTag(chunks[chunks.len - 1]) == .streamed_event;
}

/// The damaged inputs below make both readers log a warning per case;
/// thousands of expected warnings would bury real output.
fn quiet() std.log.Level {
    const prev = t.log_level;
    t.log_level = .err;
    return prev;
}

/// Every prefix of the file reads the same through both readers: the crash
/// recovery path.
fn checkTruncations(chunks: []const ChunkData) !void {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    try checkTruncationsOf(try writeOld(arena.allocator(), chunks));
}

fn checkTruncationsOf(bytes: []const u8) !void {
    const level = quiet();
    defer t.log_level = level;

    for (0..bytes.len) |len| {
        var scratch = std.heap.ArenaAllocator.init(t.allocator);
        defer scratch.deinit();
        const s = scratch.allocator();
        const prefix = bytes[0..len];
        const new = readNew(s, prefix, null, false);
        try expectSameOutcome(new, readNew(s, prefix, feeds[1], false));
        expectSameOutcome(readOld(s, prefix), new) catch |e| {
            std.debug.print("truncation at {d}/{d} diverged\n", .{ len, bytes.len });
            return e;
        };
    }
}

/// Every single-bit flip. In the SEVT part of a file both readers must reach
/// the same verdict (recovery keeps the valid prefix). In the framed part
/// both must fail; the error may differ (see the file docs).
fn checkBitFlips(chunks: []const ChunkData) !void {
    const level = quiet();
    defer t.log_level = level;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try writeOld(a, chunks);
    // Magic + framed chunks end where the first SEVT chunk begins.
    var framed_end: usize = 4;
    for (chunks) |c| {
        if (c == .streamed_event) break;
        framed_end += @intCast(StreamingWriter.encodedLen(c));
    }
    if (!endsStreaming(chunks)) framed_end = bytes.len;

    const work = try a.dupe(u8, bytes);
    for (0..bytes.len) |i| {
        for (0..8) |bit| {
            var scratch = std.heap.ArenaAllocator.init(t.allocator);
            defer scratch.deinit();
            const s = scratch.allocator();
            @memcpy(work, bytes);
            work[i] ^= @as(u8, 1) << @intCast(bit);

            const new = readNew(s, work, null, false);
            try expectSameOutcome(new, readNew(s, work, feeds[2], false));
            if (i < framed_end) {
                // The magic is the one framed spot with an exact verdict.
                if (i < 4) try t.expectEqual(Outcome{ .err = error.NotKWEV }, new);
                t.expect(new == .err) catch |e| {
                    std.debug.print("flip at byte {d} bit {d} of a framed chunk was accepted\n", .{ i, bit });
                    return e;
                };
                try t.expect(readOld(s, work) == .err);
            } else {
                expectSameOutcome(readOld(s, work), new) catch |e| {
                    std.debug.print("flip at byte {d} bit {d} diverged\n", .{ i, bit });
                    return e;
                };
            }
        }
    }
}

// === Corpus ===

fn testSalt(seed: u8) [32]u8 {
    var salt: [32]u8 = undefined;
    for (&salt, 0..) |*b, i| b.* = seed +% @as(u8, @intCast(i)) | 1;
    return salt;
}

const header: ChunkData = .{ .header_a = .{
    .version = 1,
    .min_version = 1,
    .conf_by = "HDRA".*,
    .client_name = "test-client",
    .client_version = 3,
    .min_client_version = 2,
} };

const records = [_]kwev.Event.EventData{
    .{ .event_id = 0, .data = "hello", .properties = ".{}" },
    .{ .event_id = 1, .data = "world!", .properties = ".{.a=1}" },
    .{ .event_id = 0xFFFF, .data = "", .properties = "" },
};

const corpus = [_][]const ChunkData{
    &.{},
    &.{header},
    &.{.{ .header_a = .{
        .version = 0,
        .min_version = 0xFFFF,
        .conf_by = "\x00\x01\x02\x03".*,
        .client_name = "",
        .client_version = 0,
        .min_client_version = 0xFFFF,
    } }},
    &.{.{ .drivers = .{ .drivers = &.{} } }},
    &.{.{ .drivers = .{ .drivers = &.{
        .{ .name = "proc", .type = "ProcDriver" },
        .{ .name = "", .type = "" },
        .{ .name = "net", .type = "NetDriver" },
    } } }},
    &.{.{ .event_type = .{ .driver_id = 7, .mappings = &.{} } }},
    &.{.{ .event_type = .{ .driver_id = 1, .mappings = &.{
        .{ .value = 0, .identifier = "started" },
        .{ .value = 0xFFFF, .identifier = "" },
    } } }},
    &.{.{ .route_op_hash = .{ .driver_id = 1, .mappings = &.{
        .{ .hash = 0x07CA1195, .identifier = "heartbeat_tick" },
        .{ .hash = 0xFFFFFFFF, .identifier = "" },
    } } }},
    &.{.{ .dict = .{ .id = 3, .version = 2, .algorithm = .zstd, .dictionary = "raw dictionary bytes" } }},
    &.{.{ .dict = .{ .id = 0, .version = 0, .algorithm = .lz4, .dictionary = "" } }},
    &.{.{ .evnc = .{
        .compression = .zstd,
        .dictionary_id = 3,
        .dictionary_version = 2,
        .uncompressed_size = 1234,
        .compressed_data = "opaque compressed payload",
    } }},
    &.{.{ .evnc = .{
        .compression = .none,
        .dictionary_id = 0,
        .dictionary_version = 0,
        .uncompressed_size = 0,
        .compressed_data = "",
    } }},
    &.{.{ .event = .{ .events = &.{} } }},
    &.{.{ .event = .{ .events = &records } }},
    &.{
        .{ .event_meta = .{ .events = &.{
            .{ .event_id = 0, .properties = ".{}" },
            .{ .event_id = 0xFFFF, .properties = "" },
        } } },
        .{ .event_payloads = .{ .payloads = &.{ .{ .data = "hello" }, .{ .data = "" } } } },
    },
    &.{
        .{ .event_meta = .{ .events = &.{} } },
        .{ .event_payloads = .{ .payloads = &.{} } },
    },
    &.{
        .{ .event_meta = .{ .events = &.{.{ .event_id = 3, .properties = ".{}" }} } },
        .{ .ecpt = .{
            .key_id = "0123456789abcdef".*,
            .nonce = "nonce-12byte".*,
            .encrypted_data = "ciphertext",
            .auth_tag = "tag-tag-tag-tag!".*,
        } },
        .{ .ecpt = .{ .key_id = @splat(1), .nonce = @splat(2), .encrypted_data = "", .auth_tag = @splat(3) } },
    },
    &.{
        .{ .crpt = .{ .key_id = "0123456789abcdef".*, .algorithm = .chacha20_poly1305 } },
        .{ .crpt = .{ .key_id = @splat(0xFF), .algorithm = .aes256_gcm } },
    },
    &.{
        .{ .link = .{ .rel = "defs.kwev" } },
        .{ .link = .{ .abs = "/var/defs.kwev" } },
        .{ .link = .{ .http = "https://example.com/defs.kwev" } },
        .{ .link = .{ .jump = .{ .offset = 0x0102030405060708, .name = "DRVS".* } } },
        .{ .link = .{ .rel = "" } },
    },
    &.{.{ .streamed_event = .{ .salt = testSalt(1), .records = &records } }},
    &.{.{ .streamed_event = .{ .salt = testSalt(1), .records = &.{} } }},
    &.{
        .{ .streamed_event = .{ .salt = testSalt(1), .records = records[0..2] } },
        .{ .streamed_event = .{ .salt = testSalt(7), .records = records[2..] } },
        .{ .streamed_event = .{ .salt = testSalt(9), .records = &.{} } },
    },
    &.{
        header,
        .{ .link = .{ .rel = "defs.kwev" } },
        .{ .streamed_event = .{ .salt = testSalt(1), .records = records[0..1] } },
    },
    &.{
        header,
        .{ .drivers = .{ .drivers = &.{.{ .name = "proc", .type = "ProcDriver" }} } },
        .{ .event_type = .{ .driver_id = 0, .mappings = &.{.{ .value = 0, .identifier = "started" }} } },
        .{ .route_op_hash = .{ .driver_id = 0, .mappings = &.{.{ .hash = 1, .identifier = "r" }} } },
        .{ .dict = .{ .id = 1, .version = 1, .algorithm = .zstd, .dictionary = "d" } },
        .{ .link = .{ .rel = "defs.kwev" } },
        .{ .event = .{ .events = &records } },
        .{ .evnc = .{
            .compression = .zstd,
            .dictionary_id = 1,
            .dictionary_version = 1,
            .uncompressed_size = 5,
            .compressed_data = "zzzzz",
        } },
    },
};

// === Random cases ===

fn randomBytes(a: std.mem.Allocator, rand: std.Random, max: usize) ![]const u8 {
    const buf = try a.alloc(u8, rand.uintAtMost(usize, max));
    rand.bytes(buf);
    return buf;
}

fn randomRecords(a: std.mem.Allocator, rand: std.Random, max: usize) ![]const kwev.Event.EventData {
    const out = try a.alloc(kwev.Event.EventData, rand.uintAtMost(usize, max));
    for (out) |*r| r.* = .{
        .event_id = rand.int(u16),
        .data = try randomBytes(a, rand, 48),
        .properties = try randomBytes(a, rand, 24),
    };
    return out;
}

fn randomSalt(rand: std.Random) [32]u8 {
    var salt: [32]u8 = undefined;
    rand.bytes(&salt);
    salt[0] |= 1; // never all-zero
    return salt;
}

/// A valid random file: up to 8 framed chunks of any kind in random order,
/// then (sometimes) a run of SEVT chunks.
fn randomCase(a: std.mem.Allocator, rand: std.Random) ![]const ChunkData {
    var chunks = std.ArrayList(ChunkData).empty;
    for (0..rand.uintAtMost(usize, 8)) |_| {
        const c: ChunkData = switch (rand.uintLessThan(u8, 12)) {
            0 => .{ .header_a = .{
                .version = rand.int(u16),
                .min_version = rand.int(u16),
                .conf_by = @bitCast(rand.int(u32)),
                .client_name = try randomBytes(a, rand, 32),
                .client_version = rand.int(u16),
                .min_client_version = rand.int(u16),
            } },
            1 => blk: {
                const ds = try a.alloc(kwev.Drivers.Driver, rand.uintAtMost(usize, 4));
                for (ds) |*d| d.* = .{
                    .name = try randomBytes(a, rand, 16),
                    .type = try randomBytes(a, rand, 16),
                };
                break :blk .{ .drivers = .{ .drivers = ds } };
            },
            2 => blk: {
                const ms = try a.alloc(kwev.EventType.Mapping, rand.uintAtMost(usize, 5));
                for (ms) |*m| m.* = .{ .value = rand.int(u16), .identifier = try randomBytes(a, rand, 20) };
                break :blk .{ .event_type = .{ .driver_id = rand.int(u16), .mappings = ms } };
            },
            3 => blk: {
                const ms = try a.alloc(kwev.RouteOpHash.Mapping, rand.uintAtMost(usize, 5));
                for (ms) |*m| m.* = .{ .hash = rand.int(u32), .identifier = try randomBytes(a, rand, 20) };
                break :blk .{ .route_op_hash = .{ .driver_id = rand.int(u16), .mappings = ms } };
            },
            4 => .{ .dict = .{
                .id = rand.int(u16),
                .version = rand.int(u16),
                .algorithm = rand.enumValue(kwev.DictAlgorithm),
                .dictionary = try randomBytes(a, rand, 300),
            } },
            5 => .{ .link = switch (rand.enumValue(kwev.LinkType)) {
                .rel => .{ .rel = try randomBytes(a, rand, 40) },
                .abs => .{ .abs = try randomBytes(a, rand, 40) },
                .http => .{ .http = try randomBytes(a, rand, 40) },
                .jump => .{ .jump = .{ .offset = rand.int(u64), .name = @bitCast(rand.int(u32)) } },
            } },
            6 => .{ .event = .{ .events = try randomRecords(a, rand, 12) } },
            7 => .{ .evnc = .{
                .compression = rand.enumValue(kwev.CompressionType),
                .dictionary_id = rand.int(u16),
                .dictionary_version = rand.int(u16),
                .uncompressed_size = rand.int(u64),
                .compressed_data = try randomBytes(a, rand, 200),
            } },
            8 => blk: {
                const es = try a.alloc(kwev.EventMeta.MetadataEvent, rand.uintAtMost(usize, 6));
                for (es) |*e| e.* = .{ .event_id = rand.int(u16), .properties = try randomBytes(a, rand, 24) };
                break :blk .{ .event_meta = .{ .events = es } };
            },
            9 => blk: {
                const ps = try a.alloc(kwev.EventPayloads.Payload, rand.uintAtMost(usize, 6));
                for (ps) |*p| p.* = .{ .data = try randomBytes(a, rand, 48) };
                break :blk .{ .event_payloads = .{ .payloads = ps } };
            },
            10 => .{ .ecpt = .{
                .key_id = @bitCast(rand.int(u128)),
                .nonce = @bitCast(rand.int(u96)),
                .encrypted_data = try randomBytes(a, rand, 64),
                .auth_tag = @bitCast(rand.int(u128)),
            } },
            11 => .{ .crpt = .{
                .key_id = @bitCast(rand.int(u128)),
                .algorithm = rand.enumValue(kwev.CryptAlgorithm),
            } },
            else => unreachable,
        };
        try chunks.append(a, c);
    }
    if (rand.boolean()) {
        for (0..1 + rand.uintAtMost(usize, 2)) |_| {
            try chunks.append(a, .{ .streamed_event = .{
                .salt = randomSalt(rand),
                .records = try randomRecords(a, rand, 8),
            } });
        }
    }
    return chunks.items;
}

// === Tests ===

test "corpus: writers agree byte for byte, readers agree chunk for chunk" {
    for (corpus) |chunks| try checkCase(chunks);
}

test "corpus: every truncation reads the same" {
    for (corpus) |chunks| try checkTruncations(chunks);
}

test "corpus: every bit flip is handled the same" {
    for (corpus) |chunks| try checkBitFlips(chunks);
}

test "random files: writers and readers agree (500 seeds)" {
    for (0..500) |seed| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        var prng = std.Random.DefaultPrng.init(seed);
        const chunks = try randomCase(arena.allocator(), prng.random());
        checkCase(chunks) catch |e| {
            std.debug.print("random seed {d} diverged\n", .{seed});
            return e;
        };
    }
}

test "random files: truncations and bit flips agree (20 seeds)" {
    for (0..20) |seed| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        var prng = std.Random.DefaultPrng.init(0x5EED_0000 + seed);
        const chunks = try randomCase(arena.allocator(), prng.random());
        checkTruncations(chunks) catch |e| {
            std.debug.print("random seed {d} diverged\n", .{seed});
            return e;
        };
        checkBitFlips(chunks) catch |e| {
            std.debug.print("random seed {d} diverged\n", .{seed});
            return e;
        };
    }
}

test "golden bytes: the streaming writer pins the same format" {
    // Mirrors writer.zig's whole-file golden test.
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const out = try writeNew(arena.allocator(), &.{
        header,
        .{ .drivers = .{ .drivers = &.{.{ .name = "proc", .type = "ProcDriver" }} } },
        .{ .event = .{ .events = records[0..1] } },
    }, 3);
    try t.expectEqualSlices(u8, @import("writer.zig").whole_file_golden, out);
}

test "single chunks: writeChunk and encodedLen agree with Writer" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (corpus) |chunks| for (chunks) |c| {
        var buf: [1024]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        var old = Writer{ .writer = &w };
        try old.writeChunk(c);

        var sink = std.Io.Writer.Allocating.init(a);
        var new = StreamingWriter{ .writer = &sink.writer };
        try new.writeChunk(c);
        try t.expectEqualSlices(u8, w.buffered(), sink.written());
        try t.expectEqual(@as(u64, w.buffered().len), StreamingWriter.encodedLen(c));
        try t.expectEqual(@as(u64, w.buffered().len), new.pos);
    };
}

test "EOF! offset honours what was already written (pos)" {
    // Writer records the writer's absolute end; the streaming writer its
    // `pos`, which a caller appending to existing content sets.
    var buf: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try w.writeAll("0123456789");
    var old = Writer{ .writer = &w };
    try old.writeChunk(.{ .eof = {} });

    var out: [16]u8 = undefined;
    var w2 = std.Io.Writer.fixed(&out);
    var new = StreamingWriter{ .writer = &w2, .pos = 10 };
    try new.writeChunk(.{ .eof = {} });
    try t.expectEqualSlices(u8, w.buffered()[10..], w2.buffered());
    try t.expectEqual(@as(u64, 26), new.pos);
}

test "SEVT pieces: records and end markers written one at a time match" {
    // The recorder's path: writeStreamRecord / writeStreamEndMarker.
    var buf: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    var old = Writer{ .writer = &w };
    var out: [512]u8 = undefined;
    var w2 = std.Io.Writer.fixed(&out);
    var new = StreamingWriter{ .writer = &w2 };
    const salt = testSalt(3);
    for (records) |r| {
        try old.writeStreamRecord(salt, r);
        try new.writeStreamRecord(salt, r);
    }
    try old.writeStreamEndMarker(salt);
    try new.writeStreamEndMarker(salt);
    try t.expectEqualSlices(u8, w.buffered(), w2.buffered());
    try t.expectEqual(@as(u64, w2.buffered().len), new.pos);
}

// Hand-made damage, mirroring reader.zig's recovery tests: both readers
// must reach the same verdict.

fn sevtFile(a: std.mem.Allocator, recs: []const kwev.Event.EventData) ![]u8 {
    return writeOld(a, &.{.{ .streamed_event = .{ .salt = testSalt(1), .records = recs } }});
}

/// The same chunk in the old SEVT form.
fn oldSevtFile(a: std.mem.Allocator, recs: []const kwev.Event.EventData) ![]u8 {
    return old_format.file(a, &.{.{ .streamed_event = .{ .salt = testSalt(1), .records = recs } }});
}

const old_format = @import("old_format.zig");

fn expectReadersAgree(bytes: []const u8) !void {
    const level = quiet();
    defer t.log_level = level;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old = readOld(a, bytes);
    try expectSameOutcome(old, readNew(a, bytes, null, false));
    for (feeds) |f| try expectSameOutcome(old, readNew(a, bytes, f, false));
}

test "damage: torn end marker, mid-record cut, corrupt record, corrupt marker" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // SEV2: magic (4) + name (4) + version (2) + salt (32), records of 26
    // and 31 bytes; SEVT: no version, records of 22 and 27 bytes.
    const Form = struct { file: []u8, header: usize, record0: usize };
    const forms = [_]Form{
        .{ .file = try sevtFile(a, records[0..2]), .header = 4 + 4 + 2 + 32, .record0 = 26 },
        .{ .file = try oldSevtFile(a, records[0..2]), .header = 4 + 4 + 32, .record0 = 22 },
    };
    for (forms) |f| {
        const file = f.file;
        try expectReadersAgree(file[0 .. file.len - 10]);
        try expectReadersAgree(file[0 .. f.header + f.record0 + 5]);

        const bad_record = try a.dupe(u8, file);
        bad_record[f.header + f.record0 + 4] ^= 0xFF;
        try expectReadersAgree(bad_record);

        const bad_marker = try a.dupe(u8, file);
        bad_marker[file.len - 40] ^= 0xFF;
        try expectReadersAgree(bad_marker);
    }
}

test "damage: a record whose CRC is valid but whose body is not an event" {
    const salt = testSalt(1);
    var sev2_marker: [44]u8 = undefined;
    {
        var mw = std.Io.Writer.fixed(&sev2_marker);
        var mwriter = Writer{ .writer = &mw };
        try mwriter.writeStreamEndMarker(salt);
    }
    var sevt_marker: [44]u8 = undefined;
    {
        var mw = std.Io.Writer.fixed(&sevt_marker);
        try old_format.writeSevtEndMarker(&mw, salt);
    }
    const Case = struct { head: []const u8, size: []const u8, body: []const u8, marker: []const u8 };
    const cases = [_]Case{
        .{
            .head = "SEV2\x00\x01",
            .size = "\x00\x00\x00\x0F",
            .body = "\x00\x00" ++ "\x00\x00\x00\xFF" ++ "\x00\x00\x00\x03" ++ "hi" ++ ".{}",
            .marker = &sev2_marker,
        },
        .{
            .head = "SEVT",
            .size = "\x00\x00\x00\x0B",
            .body = "\x00\x00" ++ "\x00\xFF" ++ "\x00\x03" ++ "hi" ++ ".{}",
            .marker = &sevt_marker,
        },
    };
    for (cases) |c| {
        var crc = Crc32c.init();
        crc.update(&salt);
        crc.update(c.size);
        crc.update(c.body);
        var buf: [512]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        try w.writeAll("KWEV");
        try w.writeAll(c.head);
        try w.writeAll(&salt);
        try w.writeAll(c.size);
        try w.writeAll(c.body);
        try w.writeInt(u32, crc.final(), .big);
        try w.writeAll(c.marker);
        try expectReadersAgree(w.buffered());
    }
}

test "damage: all-zero salt, bad magic, empty input, magic only" {
    const zeros: [32]u8 = @splat(0);
    try expectReadersAgree("KWEV" ++ "SEV2\x00\x01" ++ zeros);
    try expectReadersAgree("KWEV" ++ "SEVT" ++ zeros);
    try expectReadersAgree("NOPE");
    try expectReadersAgree("");
    try expectReadersAgree("KWEV");
}

test "damage: tails after a sealed SEV2/SEVT chunk" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]u8{ try sevtFile(a, records[0..2]), try oldSevtFile(a, records[0..2]) }) |file| {
        // Zero-filled mapping a crashed writer never truncated.
        const zeros = try a.alloc(u8, file.len + 300);
        @memset(zeros, 0);
        @memcpy(zeros[0..file.len], file);
        try expectReadersAgree(zeros);

        // Non-chunk garbage, a 1-3 byte stub, a known non-SEV2 chunk
        // (corrupt), and an EOF! chunk (corrupt: SEV2 and EOF! are
        // exclusive).
        for ([_][]const u8{ "garbage!", "S", "SEV", "HDRA\x00", "EOF!" ++ @as([12]u8, @splat(0)) }) |tail| {
            try expectReadersAgree(try std.mem.concat(a, u8, &.{ file, tail }));
        }
    }
}

test "damage: corrupted framed chunks fail in both readers" {
    const level = quiet();
    defer t.log_level = level;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const file = try writeOld(a, &.{header});

    // Payload byte (CRC mismatch for both), unknown chunk name, EOF!
    // sentinel and EOF! offset.
    for ([_]usize{ 30, 4, file.len - 1, file.len - 5 }) |at| {
        const bad = try a.dupe(u8, file);
        bad[at] ^= 0x40;
        try t.expect(readOld(a, bad) == .err);
        try t.expect(readNew(a, bad, null, false) == .err);
        try expectSameOutcome(readNew(a, bad, null, false), readNew(a, bad, feeds[0], false));
    }
}

test "damage: a cut DRVS driver id and an unknown LINK type" {
    const level = quiet();
    defer t.log_level = level;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Both used to crash `Reader` (`toss` past the end, `@intCast` of the
    // link type); now both readers reject them the same way.
    const drvs = try writeOld(a, &.{.{ .drivers = .{ .drivers = &.{.{ .name = "p", .type = "T" }} } }});
    const cut = drvs[0 .. 4 + 12 + 2 + 4 + 2 + 1];
    try t.expectEqual(Outcome{ .err = error.EndOfStream }, readOld(a, cut));
    try expectReadersAgree(cut);

    var buf: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try w.writeAll("KWEV" ++ "LINK" ++ "\x00\x00\x00\x00\x00\x00\x00\x04" ++ "\x00\x09\x00\x00");
    try w.writeInt(u32, Crc32c.hash(buf[4..20]), .big);
    try t.expectEqual(Outcome{ .err = error.FileCorrupt }, readOld(a, w.buffered()));
    try expectReadersAgree(w.buffered());
}

test "streaming reader: a CRC-valid payload with unaccounted bytes is corrupt" {
    const level = quiet();
    defer t.log_level = level;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var buf: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try w.writeAll("KWEV" ++ "LINK" ++ "\x00\x00\x00\x00\x00\x00\x00\x06" ++ "\x00\x00\x00\x01" ++ "ab");
    try w.writeInt(u32, Crc32c.hash(buf[4..22]), .big);
    try t.expectEqual(Outcome{ .err = error.FileCorrupt }, readNew(arena.allocator(), w.buffered(), null, false));
}

test "streaming reader: a huge claimed size on a short stream stays small" {
    const level = quiet();
    defer t.log_level = level;
    // A chunk claiming 1 TiB must fail with EndOfStream after reading what
    // is there, without allocating the claimed size.
    var failing = std.testing.FailingAllocator.init(t.allocator, .{});
    var arena = std.heap.ArenaAllocator.init(failing.allocator());
    defer arena.deinit();
    const bytes = "KWEV" ++ "DICT" ++ "\x00\x00\x01\x00\x00\x00\x00\x00" ++ @as([5000]u8, @splat('x'));
    var r = std.Io.Reader.fixed(bytes);
    var reader = StreamingReader{ .reader = &r };
    try t.expectError(error.EndOfStream, reader.readAll(arena.allocator()));
    try t.expect(failing.allocated_bytes < 4 * 1024 * 1024);

    var arena2 = std.heap.ArenaAllocator.init(t.allocator);
    defer arena2.deinit();
    try t.expect(readOld(arena2.allocator(), bytes) == .err);
}

test "large payloads cross the reader's growth steps" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const big = try a.alloc(u8, 3 * 1024 * 1024 + 17);
    var prng = std.Random.DefaultPrng.init(42);
    prng.random().bytes(big);
    const chunks: []const ChunkData = &.{
        .{ .dict = .{ .id = 1, .version = 1, .algorithm = .zstd, .dictionary = big } },
        .{ .evnc = .{
            .compression = .zstd,
            .dictionary_id = 1,
            .dictionary_version = 1,
            .uncompressed_size = 1,
            .compressed_data = big[0 .. 1024 * 1024 + 1],
        } },
    };
    const old = try writeOld(a, chunks);
    try t.expectEqualSlices(u8, old, try writeNew(a, chunks, 4096));
    const expected = readOld(a, old);
    try expectSameOutcome(expected, readNew(a, old, null, false));
    try expectSameOutcome(expected, readNew(a, old, .{ .buffer = 4096, .per_call = 1000 }, false));
}

test "next(): chunks can be consumed and freed one at a time" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const chunks = corpus[corpus.len - 1];
    const bytes = try writeOld(a, chunks);

    var r = std.Io.Reader.fixed(bytes);
    var reader = StreamingReader{ .reader = &r };
    var per_chunk = std.heap.ArenaAllocator.init(t.allocator);
    defer per_chunk.deinit();
    var i: usize = 0;
    while (try reader.next(per_chunk.allocator())) |c| : (i += 1) {
        if (i < chunks.len) try expectChunkEql(chunks[i], c) else try t.expect(c == .eof);
        _ = per_chunk.reset(.retain_capacity);
    }
    try t.expectEqual(chunks.len + 1, i);
    try t.expectEqual(@as(u64, bytes.len), reader.pos);
    try t.expectEqual(@as(?ChunkData, null), try reader.next(a));
}

// === Old formats, unknown chunks, format versions ===

/// Both readers, every feed and skip mode return `expected` (the chunks,
/// EOF! included when the file has one) from `bytes`.
fn expectBothRead(bytes: []const u8, expected: []const ChunkData) !void {
    const level = quiet();
    defer t.log_level = level;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectChunksEql(expected, try expectOk(readOld(a, bytes)));
    try expectSameOutcome(.{ .ok = expected }, readNew(a, bytes, null, false));
    for (feeds) |f| try expectSameOutcome(.{ .ok = expected }, readNew(a, bytes, f, false));
    const skip_expected = try a.alloc(ChunkData, expected.len);
    for (expected, skip_expected) |c, *s| s.* = skipped(c);
    try expectSameOutcome(.{ .ok = skip_expected }, readNew(a, bytes, null, true));
    for (feeds) |f| try expectSameOutcome(.{ .ok = skip_expected }, readNew(a, bytes, f, true));
}

test "old-format files: both readers read them, whole and truncated" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const framed = [_]ChunkData{
        header,
        .{ .event = .{ .events = &records } },
        .{ .event_meta = .{ .events = &.{.{ .event_id = 3, .properties = ".{}" }} } },
        .{ .event_payloads = .{ .payloads = &.{.{ .data = "payload" }} } },
    };
    const streamed = [_]ChunkData{
        .{ .streamed_event = .{ .salt = testSalt(1), .records = records[0..2] } },
        .{ .streamed_event = .{ .salt = testSalt(7), .records = records[2..] } },
    };

    // EVNT/EMTA/EDAT then EOF!.
    const with_eof = try a.alloc(ChunkData, framed.len + 1);
    @memcpy(with_eof[0..framed.len], &framed);
    with_eof[framed.len] = .{ .eof = {} };
    const eof_file = try old_format.file(a, &framed);
    try expectBothRead(eof_file, with_eof);
    try checkTruncationsOf(eof_file);

    // Framed chunks then SEVT chunks.
    const all = framed ++ streamed;
    const sevt_file = try old_format.file(a, &all);
    try expectBothRead(sevt_file, &all);
    try checkTruncationsOf(sevt_file);
    // The fixture really is the old format.
    for ([_][]const u8{ "EVNT", "EMTA", "EDAT", "SEVT" }) |name| {
        try t.expect(std.mem.find(u8, sevt_file, name) != null);
    }
    try t.expect(std.mem.find(u8, sevt_file, "EVN2") == null);
}

/// A framed chunk with any name: u64 size, payload, CRC.
fn writeFramed(w: *std.Io.Writer, name: *const [4]u8, payload: []const u8) !void {
    const start = w.end;
    try w.writeAll(name);
    try w.writeInt(u64, payload.len, .big);
    try w.writeAll(payload);
    try w.writeInt(u32, Crc32c.hash(w.buffer[start..w.end]), .big);
}

test "unknown sized chunks: both readers skip them, in skip mode too" {
    var buf: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    var writer = Writer{ .writer = &w };
    try writer.writeMagic();
    try writeFramed(&w, "XTRA", "before everything");
    try writer.writeChunk(header);
    try writeFramed(&w, "ZERO", "");
    try writer.writeChunk(.{ .event = .{ .events = &records } });
    try writeFramed(&w, "BIG!", &@as([300]u8, @splat(0x5A)));
    try writer.writeChunk(.{ .streamed_event = .{ .salt = testSalt(1), .records = &records } });

    try expectBothRead(w.buffered(), &.{
        header,
        .{ .event = .{ .events = &records } },
        .{ .streamed_event = .{ .salt = testSalt(1), .records = &records } },
    });
    try checkTruncationsOf(w.buffered());

    // A corrupted unknown chunk fails in both readers.
    const bad = try t.allocator.dupe(u8, w.buffered());
    defer t.allocator.free(bad);
    bad[4 + 12] ^= 0x01;
    try expectReadersAgree(bad);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    try t.expectEqual(Outcome{ .err = error.CRCMismatch }, readOld(arena.allocator(), bad));
}

test "a wide chunk with an unknown format version: both readers refuse it, in skip mode too" {
    const level = quiet();
    defer t.log_level = level;
    const wide = [_]ChunkData{
        .{ .event = .{ .events = &records } },
        .{ .event_meta = .{ .events = &.{.{ .event_id = 0, .properties = ".{}" }} } },
        .{ .event_payloads = .{ .payloads = &.{.{ .data = "x" }} } },
        .{ .streamed_event = .{ .salt = testSalt(1), .records = &records } },
    };
    for (wide) |c| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const bytes = try writeOld(a, &.{c});
        if (c == .streamed_event) {
            std.mem.writeInt(u16, bytes[8..10], 2, .big);
        } else {
            std.mem.writeInt(u16, bytes[16..18], 2, .big);
            const end = 4 + StreamingWriter.encodedLen(c);
            std.mem.writeInt(u32, bytes[end - 4 ..][0..4], Crc32c.hash(bytes[4 .. end - 4]), .big);
        }
        const refused = Outcome{ .err = error.UnsupportedFormatVersion };
        try expectSameOutcome(refused, readOld(a, bytes));
        try expectSameOutcome(refused, readNew(a, bytes, null, false));
        try expectSameOutcome(refused, readNew(a, bytes, feeds[1], false));
        try expectSameOutcome(refused, readNew(a, bytes, null, true));
        try expectSameOutcome(refused, readNew(a, bytes, feeds[1], true));
    }
}

test "an SEV2 record over the old u16 limits reads through both readers" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const big = try a.alloc(u8, 70_000);
    @memset(big, 'q');
    const chunks = [_]ChunkData{
        .{ .streamed_event = .{ .salt = testSalt(1), .records = &.{.{ .event_id = 9, .data = big, .properties = big[0..66_000] }} } },
    };
    const bytes = try writeOld(a, &chunks);
    try t.expectEqualSlices(u8, bytes, try writeNew(a, &chunks, 4096));
    try expectBothRead(bytes, &chunks);
}
