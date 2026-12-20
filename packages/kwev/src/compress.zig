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

//! zstd bindings and the EVNC compress/expand helpers. The bindings are
//! extern declarations against the vendored libzstd (vendor/zstd) — no
//! @cImport, so no header dependency.
const std = @import("std");
const metac = @import("kw-core").meta;
const kwev = @import("structure.zig");
const Writer = @import("writer.zig").Writer;
const StreamingWriter = @import("stream_writer.zig").StreamingWriter;
const Reader = @import("reader.zig").Reader;

// === libzstd one-shot API surface ===

extern fn ZSTD_compressBound(src_size: usize) usize;
extern fn ZSTD_isError(code: usize) c_uint;
extern fn ZSTD_createCCtx() ?*anyopaque;
extern fn ZSTD_freeCCtx(cctx: ?*anyopaque) usize;
extern fn ZSTD_compress_usingDict(
    cctx: ?*anyopaque,
    dst: [*]u8,
    dst_capacity: usize,
    src: [*]const u8,
    src_size: usize,
    dict: ?[*]const u8,
    dict_size: usize,
    level: c_int,
) usize;
extern fn ZDICT_trainFromBuffer(
    dict_buffer: [*]u8,
    dict_buffer_capacity: usize,
    samples_buffer: [*]const u8,
    samples_sizes: [*]const usize,
    nb_samples: c_uint,
) usize;
extern fn ZDICT_isError(code: usize) c_uint;
extern fn ZDICT_getErrorName(code: usize) [*:0]const u8;

extern fn ZSTD_createDCtx() ?*anyopaque;
extern fn ZSTD_freeDCtx(dctx: ?*anyopaque) usize;
extern fn ZSTD_decompress_usingDict(
    dctx: ?*anyopaque,
    dst: [*]u8,
    dst_capacity: usize,
    src: [*]const u8,
    src_size: usize,
    dict: ?[*]const u8,
    dict_size: usize,
) usize;

pub const default_level: i32 = 3;

pub const Error = error{
    OutOfMemory,
    CompressionFailed,
    DecompressionFailed,
    DictionaryTrainingFailed,
    LengthMismatch,
    UnsupportedCompression,
    FileCorrupt,
};

/// Train a zstd dictionary (ZDICT) from the given samples. Training wants a
/// LOT of small samples — roughly 100x the dictionary size in corpus bytes;
/// with too few it fails, which surfaces here with the ZDICT error logged.
pub fn trainDict(
    allocator: std.mem.Allocator,
    samples: []const []const u8,
    max_size: usize,
) Error![]u8 {
    var total: usize = 0;
    for (samples) |s| total += s.len;

    const corpus = try allocator.alloc(u8, total);
    defer allocator.free(corpus);
    const sizes = try allocator.alloc(usize, samples.len);
    defer allocator.free(sizes);
    var off: usize = 0;
    for (samples, sizes) |s, *size| {
        @memcpy(corpus[off .. off + s.len], s);
        off += s.len;
        size.* = s.len;
    }

    const dict = try allocator.alloc(u8, max_size);
    errdefer allocator.free(dict);
    const written = ZDICT_trainFromBuffer(
        dict.ptr,
        dict.len,
        corpus.ptr,
        sizes.ptr,
        @intCast(samples.len),
    );
    if (ZDICT_isError(written) != 0) {
        std.log.warn(
            "dictionary training failed: {s} (training wants many samples — record more data)",
            .{ZDICT_getErrorName(written)},
        );
        return error.DictionaryTrainingFailed;
    }
    return try allocator.realloc(dict, written);
}

/// One-shot zstd compression, optionally against a raw content dictionary.
pub fn zstdCompress(
    allocator: std.mem.Allocator,
    src: []const u8,
    dict: ?[]const u8,
    level: i32,
) Error![]u8 {
    const cctx = ZSTD_createCCtx() orelse return error.OutOfMemory;
    defer _ = ZSTD_freeCCtx(cctx);

    const bound = ZSTD_compressBound(src.len);
    const dst = try allocator.alloc(u8, bound);
    errdefer allocator.free(dst);

    const d = dict orelse &.{};
    const written = ZSTD_compress_usingDict(
        cctx,
        dst.ptr,
        dst.len,
        src.ptr,
        src.len,
        if (d.len == 0) null else d.ptr,
        d.len,
        @intCast(level),
    );
    if (ZSTD_isError(written) != 0) return error.CompressionFailed;
    return try allocator.realloc(dst, written);
}

/// One-shot zstd decompression into exactly `expected_len` bytes (the
/// EVNC chunk's uncompressed_size); any other outcome is an error.
pub fn zstdDecompress(
    allocator: std.mem.Allocator,
    src: []const u8,
    expected_len: usize,
    dict: ?[]const u8,
) Error![]u8 {
    const dctx = ZSTD_createDCtx() orelse return error.OutOfMemory;
    defer _ = ZSTD_freeDCtx(dctx);

    const dst = try allocator.alloc(u8, expected_len);
    errdefer allocator.free(dst);

    const d = dict orelse &.{};
    const written = ZSTD_decompress_usingDict(
        dctx,
        dst.ptr,
        dst.len,
        src.ptr,
        src.len,
        if (d.len == 0) null else d.ptr,
        d.len,
    );
    if (ZSTD_isError(written) != 0) return error.DecompressionFailed;
    if (written != expected_len) return error.LengthMismatch;
    return dst;
}

/// Whether a chunk of this type may sit inside an EVNC: the event chunks
/// (both forms when read) and ECPT.
pub fn evncCarries(tag: kwev.ChunkType) bool {
    return switch (tag) {
        .event, .event_meta, .event_payloads, .ecpt => true,
        else => false,
    };
}

/// Serialize the given event chunks (framed, no magic/EOF) and compress them
/// into an EVNC payload: EVN2, EMT2, EDA2 and ECPT chunks, in the order
/// given (an EMT2's EDA2 or ECPT must follow it in the same EVNC).
pub fn compressChunks(
    allocator: std.mem.Allocator,
    chunks: []const kwev.ChunkData,
    compression: kwev.CompressionType,
    dictionary_id: u16,
    dictionary_version: u16,
    dict: ?[]const u8,
) (Error || std.Io.Writer.Error || Writer.FieldError)!kwev.Evnc {
    var size: usize = 0;
    for (chunks) |c| {
        std.debug.assert(evncCarries(std.meta.activeTag(c)));
        size += std.math.cast(usize, StreamingWriter.encodedLen(c)) orelse return error.OutOfMemory;
    }

    const buf = try allocator.alloc(u8, size);
    defer allocator.free(buf);
    var w = std.Io.Writer.fixed(buf);
    var writer = Writer{ .writer = &w };
    for (chunks) |c| try writer.writeChunk(c);
    return compressRaw(allocator, w.buffered(), compression, dictionary_id, dictionary_version, dict);
}

/// `compressChunks` over already-serialized event chunks. Only the returned
/// `compressed_data` stays allocated (free it with `allocator`).
pub fn compressRaw(
    allocator: std.mem.Allocator,
    raw: []const u8,
    compression: kwev.CompressionType,
    dictionary_id: u16,
    dictionary_version: u16,
    dict: ?[]const u8,
) Error!kwev.Evnc {
    const data = switch (compression) {
        .none => try allocator.dupe(u8, raw),
        .zstd => try zstdCompress(allocator, raw, dict, default_level),
        .xz, .lz4 => return error.UnsupportedCompression,
    };

    return .{
        .compression = compression,
        .dictionary_id = dictionary_id,
        .dictionary_version = dictionary_version,
        .uncompressed_size = raw.len,
        .compressed_data = data,
    };
}

/// Decompress an EVNC chunk and parse its contents back into the chunks it
/// carries: EVN2, EMT2, EDA2 and ECPT (and the old EVNT, EMTA, EDAT), in
/// order; pair them into records with `kwev.Pairing`. Chunks of unknown
/// type are skipped (KWEV §11.2); a wide chunk of an unknown format version
/// is refused; any other known chunk is corruption.
pub fn expandEvnc(
    allocator: std.mem.Allocator,
    evnc: kwev.Evnc,
    dict: ?[]const u8,
) anyerror![]const kwev.ChunkData {
    const raw: []const u8 = switch (evnc.compression) {
        .none => blk: {
            if (evnc.compressed_data.len != evnc.uncompressed_size) return error.LengthMismatch;
            break :blk evnc.compressed_data;
        },
        .zstd => try zstdDecompress(
            allocator,
            evnc.compressed_data,
            evnc.uncompressed_size,
            dict,
        ),
        .xz, .lz4 => return error.UnsupportedCompression,
    };

    var chunks = std.ArrayList(kwev.ChunkData).empty;
    errdefer chunks.deinit(allocator);
    var r = std.Io.Reader.fixed(raw);
    var reader = Reader{ .reader = &r };
    while (r.bufferedLen() != 0) {
        const next = try chunks.addOne(allocator);
        if (!try reader.readChunk(next, allocator)) {
            _ = chunks.pop();
            continue;
        }
        if (!evncCarries(std.meta.activeTag(next.*))) return error.FileCorrupt;
    }
    return chunks.toOwnedSlice(allocator);
}

const test_chunks: []const kwev.ChunkData = &.{
    .{ .event = .{ .events = &.{
        .{ .event_id = 0, .data = "hello", .properties = ".{}" },
        .{ .event_id = 1, .data = "world!", .properties = ".{.a=1}" },
    } } },
    .{ .event = .{ .events = &.{
        .{ .event_id = 2, .data = "again", .properties = ".{}" },
    } } },
};

fn expectExpanded(expanded: []const kwev.ChunkData) !void {
    try std.testing.expectEqual(2, expanded.len);
    try std.testing.expectEqual(2, expanded[0].event.events.len);
    try std.testing.expectEqualStrings("hello", expanded[0].event.events[0].data);
    try std.testing.expectEqualStrings(".{.a=1}", expanded[0].event.events[1].properties);
    try std.testing.expectEqual(1, expanded[1].event.events.len);
    try std.testing.expectEqualStrings("again", expanded[1].event.events[0].data);
}

test "compress/expand roundtrip: none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const evnc = try compressChunks(a, test_chunks, .none, 0, 0, null);
    try std.testing.expectEqual(evnc.uncompressed_size, evnc.compressed_data.len);
    try expectExpanded(try expandEvnc(a, evnc, null));
}

test "compress/expand roundtrip: zstd" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const evnc = try compressChunks(a, test_chunks, .zstd, 0, 0, null);
    try expectExpanded(try expandEvnc(a, evnc, null));
}

test "compress/expand roundtrip: zstd with a raw content dictionary" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Any byte blob works as a raw content dictionary; resembling the
    // payload is what a trained dictionary would do better.
    const dict = "hello world! again .{.a=1} EVNT";
    const evnc = try compressChunks(a, test_chunks, .zstd, 7, 1, dict);
    try std.testing.expectEqual(7, evnc.dictionary_id);
    try expectExpanded(try expandEvnc(a, evnc, dict));
    // The wrong dictionary must fail somewhere: raw content dictionaries
    // carry no id, so zstd may "succeed" and produce garbage — which the
    // inner chunk CRCs then reject. Either layer erroring is correct.
    if (expandEvnc(a, evnc, "a completely different dictionary")) |_| {
        return error.TestExpectedFailure;
    } else |_| {}
}

test "expand rejects a wrong uncompressed_size" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var evnc = try compressChunks(a, test_chunks, .zstd, 0, 0, null);
    evnc.uncompressed_size += 1;
    try std.testing.expectError(error.LengthMismatch, expandEvnc(a, evnc, null));
}

test "expand rejects garbage data" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const evnc = kwev.Evnc{
        .compression = .zstd,
        .dictionary_id = 0,
        .dictionary_version = 0,
        .uncompressed_size = 64,
        .compressed_data = "certainly not a zstd frame",
    };
    try std.testing.expectError(error.DecompressionFailed, expandEvnc(a, evnc, null));
}

test "expand reads old EVNT chunks (old archives) and skips unknown chunks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try old_format.writeChunk(&w, test_chunks[0]);
    // An unknown sized chunk between the event chunks.
    const start = w.end;
    try w.writeAll("XTRA" ++ "\x00\x00\x00\x00\x00\x00\x00\x02" ++ "hi");
    try w.writeInt(u32, std.hash.crc.@"CRC-32/ISCSI".hash(buf[start..w.end]), .big);
    var writer = Writer{ .writer = &w };
    try writer.writeChunk(test_chunks[1]);

    const raw = w.buffered();
    try std.testing.expect(std.mem.find(u8, raw, "EVNT") != null);
    const evnc = try compressRaw(a, raw, .zstd, 0, 0, null);
    try expectExpanded(try expandEvnc(a, evnc, null));
}

const old_format = @import("old_format.zig");

const split_records = [_]kwev.Event.EventData{
    .{ .event_id = 0, .data = "hello", .properties = ".{}" },
    .{ .event_id = 1, .data = "world!", .properties = ".{.a=1}" },
};

/// The records of `split_records` as EMT2 + EDA2, then a metadata-only EMT2,
/// then an EMT2 whose payloads are in an ECPT.
const split_chunks: []const kwev.ChunkData = &.{
    .{ .event_meta = .{ .events = &.{
        .{ .event_id = 0, .properties = ".{}" },
        .{ .event_id = 1, .properties = ".{.a=1}" },
    } } },
    .{ .event_payloads = .{ .payloads = &.{ .{ .data = "hello" }, .{ .data = "world!" } } } },
    .{ .event_meta = .{ .events = &.{.{ .event_id = 2, .properties = ".{.lone=1}" }} } },
    .{ .event_meta = .{ .events = &.{.{ .event_id = 3, .properties = ".{.sealed=1}" }} } },
    .{ .ecpt = .{ .key_id = @splat(1), .nonce = @splat(2), .encrypted_data = "secret", .auth_tag = @splat(3) } },
};

/// Pairs one sequence of chunks into batches, as the tools do.
fn pairAll(a: std.mem.Allocator, chunks: []const kwev.ChunkData) ![]const kwev.PairedBatch {
    var out = std.ArrayList(kwev.PairedBatch).empty;
    var pairing = kwev.Pairing{};
    for (chunks) |c| {
        if (try pairing.feed(a, c)) |b| try out.append(a, b);
        if (c == .event) try out.append(a, .{ .records = c.event.events, .payloads = .present });
    }
    if (try pairing.feed(a, null)) |b| try out.append(a, b);
    return out.items;
}

fn expectSplitBatches(batches: []const kwev.PairedBatch) !void {
    const t = std.testing;
    try t.expectEqual(3, batches.len);
    try t.expectEqual(kwev.Payloads.present, batches[0].payloads);
    try t.expectEqual(split_records.len, batches[0].records.len);
    for (split_records, batches[0].records) |e, r| {
        try t.expectEqual(e.event_id, r.event_id);
        try t.expectEqualStrings(e.data, r.data);
        try t.expectEqualStrings(e.properties, r.properties);
    }
    try t.expectEqual(kwev.Payloads.absent, batches[1].payloads);
    try t.expectEqual(2, batches[1].records[0].event_id);
    try t.expectEqualStrings("", batches[1].records[0].data);
    try t.expectEqualStrings(".{.lone=1}", batches[1].records[0].properties);
    try t.expectEqual(kwev.Payloads.encrypted, batches[2].payloads);
    try t.expectEqual(3, batches[2].records[0].event_id);
    try t.expectEqualStrings("", batches[2].records[0].data);
}

test "compress/expand roundtrip: EMT2 + EDA2, a lone EMT2 and EMT2 + ECPT pair into records" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    for ([_]kwev.CompressionType{ .none, .zstd }) |compression| {
        const evnc = try compressChunks(a, split_chunks, compression, 0, 0, null);
        const expanded = try expandEvnc(a, evnc, null);
        try std.testing.expectEqual(split_chunks.len, expanded.len);
        for (split_chunks, expanded) |e, x| try std.testing.expectEqual(std.meta.activeTag(e), std.meta.activeTag(x));
        try std.testing.expectEqualStrings("secret", expanded[4].ecpt.encrypted_data);
        try expectSplitBatches(try pairAll(a, expanded));
    }
}

test "expand reads old EMTA + EDAT chunks and pairs them as the wide ones" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var buf: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    for (split_chunks) |c| try old_format.writeChunk(&w, c);
    const raw = w.buffered();
    try std.testing.expect(std.mem.find(u8, raw, "EMTA") != null);
    try std.testing.expect(std.mem.find(u8, raw, "EDAT") != null);
    try std.testing.expect(std.mem.find(u8, raw, "EMT2") == null);
    const evnc = try compressRaw(a, raw, .zstd, 0, 0, null);
    try expectSplitBatches(try pairAll(a, try expandEvnc(a, evnc, null)));
}

test "expand refuses a wide chunk of an unknown format version inside" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    for (split_chunks[0..2]) |c| {
        var buf: [256]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        var writer = Writer{ .writer = &w };
        try writer.writeChunk(c);
        const bytes = w.buffered();
        // The format version follows the 12-byte name + size; re-seal the CRC.
        std.mem.writeInt(u16, bytes[12..14], 2, .big);
        std.mem.writeInt(u32, bytes[bytes.len - 4 ..][0..4], std.hash.crc.@"CRC-32/ISCSI".hash(bytes[0 .. bytes.len - 4]), .big);
        const evnc = try compressRaw(a, bytes, .none, 0, 0, null);
        try std.testing.expectError(error.UnsupportedFormatVersion, expandEvnc(a, evnc, null));
    }
}

test "pairing: an EDA2 or ECPT with no EMT2 right before it, or a count mismatch, is an error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const eda2: kwev.ChunkData = .{ .event_payloads = .{ .payloads = &.{.{ .data = "x" }} } };
    const ecpt: kwev.ChunkData = split_chunks[4];
    const emt2: kwev.ChunkData = .{ .event_meta = .{ .events = &.{.{ .event_id = 0, .properties = "" }} } };
    const evn2: kwev.ChunkData = .{ .event = .{ .events = &split_records } };

    try std.testing.expectError(error.UnpairedPayloads, pairAll(a, &.{eda2}));
    try std.testing.expectError(error.UnpairedPayloads, pairAll(a, &.{ecpt}));
    // Something in between breaks the pair.
    try std.testing.expectError(error.UnpairedPayloads, pairAll(a, &.{ emt2, evn2, eda2 }));
    // One EDA2 pairs with one EMT2 only.
    try std.testing.expectError(error.UnpairedPayloads, pairAll(a, &.{ emt2, eda2, eda2 }));
    try std.testing.expectError(error.PayloadCountMismatch, pairAll(a, &.{
        emt2,
        .{ .event_payloads = .{ .payloads = &.{ .{ .data = "x" }, .{ .data = "y" } } } },
    }));
    // A lone EMT2 before an EVN2 comes out first, in file order.
    const batches = try pairAll(a, &.{ emt2, evn2 });
    try std.testing.expectEqual(2, batches.len);
    try std.testing.expectEqual(kwev.Payloads.absent, batches[0].payloads);
    try std.testing.expectEqual(kwev.Payloads.present, batches[1].payloads);
    try std.testing.expectEqual(split_records.len, batches[1].records.len);
}

test "expand rejects non-event chunks inside" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var buf: [128]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    var writer = Writer{ .writer = &w };
    try writer.writeChunk(.{ .link = .{ .rel = "defs.kwev" } });
    const evnc = kwev.Evnc{
        .compression = .none,
        .dictionary_id = 0,
        .dictionary_version = 0,
        .uncompressed_size = w.buffered().len,
        .compressed_data = w.buffered(),
    };
    try std.testing.expectError(error.FileCorrupt, expandEvnc(a, evnc, null));
}

test "trainDict: trains on a repetitive corpus and roundtrips" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Synthetic zon-ish records, the shape the recorder produces.
    var samples = std.ArrayList([]const u8).empty;
    for (0..1000) |i| {
        try samples.append(a, try a.print(
            ".{{.route=.heartbeat_tick,.n={d}}}.{{.correlation_id=.{{.timestamp={d},.version=1,.root_op_id=130683285}}}}",
            .{ i % 7, 1783244680203810191 + i },
        ));
    }

    const dict = try trainDict(a, samples.items, 4 * 1024);
    try std.testing.expect(dict.len > 0);
    try std.testing.expect(dict.len <= 4 * 1024);

    // The trained dictionary must actually work for EVNC roundtrips.
    const evnc = try compressChunks(a, test_chunks, .zstd, 1, 1, dict);
    try expectExpanded(try expandEvnc(a, evnc, dict));
}

test "trainDict: too few samples fails cleanly" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const samples: []const []const u8 = &.{ "one", "two" };
    try std.testing.expectError(
        error.DictionaryTrainingFailed,
        trainDict(a, samples, 4 * 1024),
    );
}

comptime {
    metac.refAllDeclsRecursive(@This());
}
