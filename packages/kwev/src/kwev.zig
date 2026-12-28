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
const metac = @import("kw-core").meta;
/// CRC-32C; std picks the SSE4.2 instruction when the target has it.
const Crc32c = std.hash.crc.@"CRC-32/ISCSI";
pub const Writer = @import("writer.zig").Writer;
pub const Reader = @import("reader.zig").Reader;
pub const StreamingWriter = @import("stream_writer.zig").StreamingWriter;
pub const StreamingReader = @import("stream_reader.zig").StreamingReader;
pub const Tail = @import("tail.zig").Tail;
pub const MappedFile = @import("mapped_file.zig").MappedFile;
pub const structures = @import("structure.zig");
pub const recorder = @import("recorder.zig");
pub const compress = @import("compress.zig");
pub const crypt = @import("crypt.zig");
pub const tools = @import("tools.zig");
pub const transfer = @import("transfer.zig");
pub const open_file = @import("open_file.zig");
pub const properties = @import("properties.zig");
const drivers = @import("kw-core").driver;
const correlation = @import("kw-core").correlation;
const redact = @import("kw-core").redact;

pub const KWEV = struct {
    file: MappedFile,

    pub fn init(io: std.Io, rel: []const u8, max_len: isize) !KWEV {
        return .{
            .file = try .init(
                io,
                rel,
                max_len,
            ),
        };
    }

    pub fn finalize(self: *KWEV, io: std.Io, final_size: usize) !void {
        try self.file.truncate(io, final_size);
    }

    pub fn deinit(self: *KWEV, io: std.Io) void {
        self.file.deinit(io, true);
    }
};

/// Size of a SEV2 end marker: u32 of zeroes + 32-byte salt + 4-byte name +
/// 4-byte CRC.
pub const stream_marker_len = 44;

/// Starts a rolling recorder file: magic, a LINK to the definitions file,
/// and an open SEV2 chunk that is immediately sealed with an end marker so
/// the file is valid from the first byte. `append` re-opens it by
/// overwriting the marker.
pub fn next(w: *std.Io.Writer, header: []const u8, salt: [32]u8) !void {
    var writer = Writer{ .writer = w };
    try writer.writeMagic();
    try writer.writeChunk(.{ .link = .{ .rel = header } });
    try writer.writeStreamHeader(salt);
    try writer.writeStreamEndMarker(salt);
}

/// Appends one record to the open SEV2 chunk: the end marker is reclaimed,
/// the record (u32 size, body, CRC over salt || size || body) is written,
/// and a fresh end marker follows it so a quiescent file always ends in a
/// valid marker. On overflow the record is rolled back, the marker is
/// restored, and error.Full is returned so the caller can rotate. A record
/// whose data, properties or size does not fit its u32 field is rolled
/// back the same way and returned as error.FieldTooLarge: a fresh file
/// would not take it either.
pub fn append(w: *std.Io.Writer, salt: [32]u8, evt: anytype) !void {
    var writer = Writer{ .writer = w };
    w.undo(stream_marker_len);
    const start = w.end;
    const failure = blk: {
        appendRecord(w, salt, evt) catch |e| break :blk e;
        writer.writeStreamEndMarker(salt) catch |e| break :blk e;
        return;
    };
    w.undo(w.end - start);
    // The marker's bytes were reclaimed above, so this cannot overflow.
    writer.writeStreamEndMarker(salt) catch unreachable;
    if (failure == error.FieldTooLarge) return error.FieldTooLarge;
    return error.Full;
}

// Properties are a third of a busy archive's bytes, and almost all of that
// is the correlation id: emit it in its canonical hex-64 big-endian wire
// form (`CorrelationID.format`, the same form headers and AMQP properties
// carry) instead of letting zon expand the packed struct field by field.
// An unset id is omitted entirely, `attempts` only when non-zero — the
// readers' defaults reconstruct both. The rest is how the event went
// (`properties.zig`, which reads all of it back): only names of errors and
// numbers, since properties stay readable where payloads are sealed.
fn writeRecordProperties(w: *std.Io.Writer, props: anytype, redacted: bool) !void {
    const unset = props.correlation_id.isUnset();
    try w.writeAll(".{");
    var sep = false;
    if (props.attempts != 0) {
        try w.print(".attempts={d}", .{props.attempts});
        sep = true;
    }
    if (!unset) {
        if (sep) try w.writeAll(",");
        try w.print(".correlation_id=\"{f}\"", .{props.correlation_id});
        sep = true;
    }
    if (comptime @hasField(@TypeOf(props), "timing")) {
        const timing = props.timing;
        if (timing.picked_up_real) |at| {
            const us = properties.sinceTrace(at.toNanoseconds(), props.correlation_id);
            try w.print("{s}.at={d}", .{ if (sep) "," else "", us });
            sep = true;
        }
        if (timing.durationUs()) |us| {
            try w.print("{s}.dur={d}", .{ if (sep) "," else "", us });
            sep = true;
        }
        if (timing.waitUs()) |us| if (us >= properties.min_wait_us) {
            try w.print("{s}.wait={d}", .{ if (sep) "," else "", us });
            sep = true;
        };
        if (props.err) |name| {
            try w.print("{s}.err=\"{f}\"", .{ if (sep) "," else "", std.zig.fmtString(name) });
            sep = true;
        }
        if (props.http_status) |status| {
            try w.print("{s}.http_status={d}", .{ if (sep) "," else "", status });
            sep = true;
        }
    }
    if (redacted) {
        if (sep) try w.writeAll(",");
        try w.writeAll(".redacted=true");
    }
    try w.writeAll("}");
}

// The record body has the same structure as one EVN2 event: u16 event id,
// u32 data length, u32 properties length, data, properties. See
// structures.StreamedEvent.parseRecord for the inverse.
fn appendRecord(w: *std.Io.Writer, salt: [32]u8, evt: anytype) !void {
    const size_target = try w.writableArray(4);
    const body_start = w.end;
    try w.writeInt(u16, @backingInt(evt.event_type), .big);
    const data_len_target = try w.writableArray(4);
    const prop_len_target = try w.writableArray(4);
    const data_start = w.end;
    var redacted = false;
    switch (evt.event_data) {
        inline else => |driver| {
            switch (driver) {
                inline else => |payload| {
                    if (comptime @hasDecl(@TypeOf(payload), "write")) {
                        try payload.write(w);
                    } else {
                        try redact.serialize(
                            payload,
                            .{ .whitespace = false, .emit_default_optional_fields = false },
                            w,
                        );
                    }
                    redacted = comptime redact.containsRedacted(@TypeOf(payload));
                },
            }
        },
    }
    std.mem.writeInt(u32, data_len_target, try Writer.field(u32, w.end - data_start), .big);
    const prop_start = w.end;
    try writeRecordProperties(w, evt.properties, redacted);
    std.mem.writeInt(u32, prop_len_target, try Writer.field(u32, w.end - prop_start), .big);
    std.mem.writeInt(u32, size_target, try Writer.field(u32, w.end - body_start), .big);
    var crc = Crc32c.init();
    crc.update(&salt);
    crc.update(size_target);
    crc.update(w.buffer[body_start..w.end]);
    try w.writeInt(u32, crc.final(), .big);
}

pub fn inscribe(kwev: *KWEV, comptime driver: drivers.Drivers) !usize {
    var io_writer = kwev.file.writer();
    var writer = Writer{ .writer = &io_writer };
    const chunks = comptime blk: {
        const client_name = driver.client_name orelse @compileError(
            "The driver registry has no client identity: call .client(...) on it.",
        );
        var chunks: []const structures.ChunkData = &.{};
        chunks = chunks ++ .{structures.ChunkData{
            .header_a = .{
                // Version 1: record properties carry the correlation id in
                // its hex-64 big-endian wire form, not as a zon struct.
                // Version 2: they also say when the event was handled, how
                // long it took and how it ended (`properties.zig`). Readers
                // of version 1 ignore that, so it stays the minimum.
                .version = properties.format_version,
                .min_version = 1,
                .conf_by = .{ 'H', 'D', 'R', 'A' },
                .client_name = client_name,
                .client_version = 0,
                .min_client_version = 0,
            },
        }};

        var drvs: []const structures.Drivers.Driver = &.{};
        for (driver.drivers, 0..) |drv, i| {
            drvs = drvs ++ .{structures.Drivers.Driver{
                .name = @tagName(drv.key),
                .type = @tagName(drv.kind),
            }};

            const ET = drv.EventType;
            const ti = @typeInfo(ET);
            var ev: []const structures.EventType.Mapping = &.{};
            switch (ti) {
                .@"enum" => |e| {
                    if (!(e.mode == .exhaustive)) @compileError("EventType must be exhaustive!");
                    for (metac.enumFieldsOf(e)) |f| {
                        ev = ev ++ .{structures.EventType.Mapping{
                            .identifier = f.name,
                            .value = f.value,
                        }};
                    }
                },
                else => @compileError("Expected EventType to be an enum. Odd that."),
            }
            chunks = chunks ++ .{structures.ChunkData{ .event_type = .{
                .driver_id = i,
                .mappings = ev,
            } }};

            // Route op hashes: RouteKeys' enum field names ARE the route ids
            // stampRoute hashes into correlation ids, and both sides derive
            // the hash through CorrelationID.opHash over the same
            // client/key/route triple, so mapping and stamp agree. The
            // identifier stays the bare route id — the chunk is already
            // scoped to one driver. The internal driver's routes are the
            // app's lifecycle (START/END) routes, which may be none.
            if (@hasDecl(drv, "RouteKeys")) {
                var ops: []const structures.RouteOpHash.Mapping = &.{};
                for (metac.enumFields(drv.RouteKeys)) |f| {
                    ops = ops ++ .{structures.RouteOpHash.Mapping{
                        .hash = correlation.CorrelationID.opHash(client_name, @tagName(drv.key), f.name),
                        .identifier = f.name,
                    }};
                }
                if (ops.len != 0) {
                    chunks = chunks ++ .{structures.ChunkData{ .route_op_hash = .{
                        .driver_id = i,
                        .mappings = ops,
                    } }};
                }
            }
        }

        chunks = chunks ++ .{structures.ChunkData{
            .drivers = .{ .drivers = drvs },
        }};

        break :blk chunks;
    };
    const fsize = try writer.writeAll(chunks);
    try io_writer.flush();
    return fsize;
}

const TestEvent = struct {
    event_type: enum(u16) { ping = 100 },
    event_data: union(enum) {
        fake: union(enum) { ping: struct { a: u32 } },
    },
    properties: struct {
        attempts: u8 = 0,
        correlation_id: correlation.CorrelationID,
    },
};

const test_cid = correlation.CorrelationID{
    .timestamp = 0x0102030405060708,
    .version = 0x01,
    .root_op_id = 0xAABBCCDD,
    .user_id = 0x11223344,
    .flags = 0x02,
    .entropy = 0xDEADBEEF,
    .parent_span_id = 0x0A0B0C,
    .current_op_id = 0x55667788,
    .span_id = 0x0D0E0F,
};

const test_cid_hex = "0102030405060708" ++ "01" ++ "aabbccdd" ++ "11223344" ++
    "02" ++ "deadbeef" ++ "0a0b0c" ++ "55667788" ++ "0d0e0f";

const test_event = TestEvent{
    .event_type = .ping,
    .event_data = .{ .fake = .{ .ping = .{ .a = 1 } } },
    .properties = .{ .correlation_id = test_cid },
};

// What test_event serializes to: the record body shares the structure of one
// EVN2 event, so it reads back as an Event.EventData with zon contents.
fn expectTestEventRecord(record: structures.Event.EventData) !void {
    try std.testing.expectEqual(100, record.event_id);
    try std.testing.expectEqualStrings(".{.a=1}", record.data);
    try std.testing.expectEqualStrings(
        ".{.correlation_id=\"" ++ test_cid_hex ++ "\"}",
        record.properties,
    );
}

test "writeRecordProperties: compact forms" {
    var buf: [128]u8 = undefined;

    var w = std.Io.Writer.fixed(&buf);
    try writeRecordProperties(&w, test_event.properties, false);
    try std.testing.expectEqualStrings(
        ".{.correlation_id=\"" ++ test_cid_hex ++ "\"}",
        w.buffered(),
    );

    // An unset id vanishes; zero attempts vanish.
    w = std.Io.Writer.fixed(&buf);
    try writeRecordProperties(&w, .{ .attempts = @as(u8, 0), .correlation_id = correlation.CorrelationID.unset }, false);
    try std.testing.expectEqualStrings(".{}", w.buffered());

    w = std.Io.Writer.fixed(&buf);
    try writeRecordProperties(&w, .{ .attempts = @as(u8, 2), .correlation_id = correlation.CorrelationID.unset }, false);
    try std.testing.expectEqualStrings(".{.attempts=2}", w.buffered());

    w = std.Io.Writer.fixed(&buf);
    try writeRecordProperties(&w, .{ .attempts = @as(u8, 2), .correlation_id = test_cid }, false);
    try std.testing.expectEqualStrings(
        ".{.attempts=2,.correlation_id=\"" ++ test_cid_hex ++ "\"}",
        w.buffered(),
    );
}

test "writeRecordProperties: how an event went, and back" {
    const Props = @import("kw-core").event.Properties;
    const at = std.Io.Timestamp.fromNanoseconds;
    var buf: [256]u8 = undefined;

    var w = std.Io.Writer.fixed(&buf);
    var props = Props{
        .correlation_id = test_cid,
        .timing = .{
            .enqueued = at(0),
            .picked_up = at(4_100_000),
            .picked_up_real = at(0x0102030405060708 + 1_520_000),
            .done = at(4_410_000),
        },
        .err = "NotFound",
        .http_status = 404,
    };
    try writeRecordProperties(&w, props, true);
    try std.testing.expectEqualStrings(
        ".{.correlation_id=\"" ++ test_cid_hex ++
            "\",.at=1520,.dur=310,.wait=4100,.err=\"NotFound\",.http_status=404,.redacted=true}",
        w.buffered(),
    );
    try std.testing.expectEqualDeep(properties.Properties{
        .correlation_id = test_cid,
        .at = 1520,
        .dur = 310,
        .wait = 4100,
        .err = "NotFound",
        .http_status = 404,
        .redacted = true,
    }, properties.parse(w.buffered()).?);

    // A wait under a millisecond isn't worth its bytes; success says nothing.
    props = .{ .timing = .{ .enqueued = at(0), .picked_up = at(999_000), .picked_up_real = at(7_000), .done = at(999_000) } };
    w = std.Io.Writer.fixed(&buf);
    try writeRecordProperties(&w, props, false);
    try std.testing.expectEqualStrings(".{.at=7,.dur=0}", w.buffered());

    // Names may be anything Zig lets one quote.
    w = std.Io.Writer.fixed(&buf);
    try writeRecordProperties(&w, Props{ .timing = .{ .picked_up_real = at(0) }, .err = "a\"},.dur=9" }, false);
    try std.testing.expectEqual(null, properties.parse(w.buffered()).?.dur);
}

fn readStream(bytes: []const u8, allocator: std.mem.Allocator) !structures.StreamedEvent {
    var r = std.Io.Reader.fixed(bytes);
    var reader = Reader{ .reader = &r };
    const chunks = try reader.readAll(allocator);
    try std.testing.expectEqual(2, chunks.len);
    try std.testing.expectEqualStrings("static.kwev", chunks[0].link.rel);
    return chunks[1].streamed_event;
}

test "next/append: the file parses sealed after every append" {
    var buf: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    const salt = @as([32]u8, @splat(0xAB));

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try next(&w, "static.kwev", salt);
    // The recorder writes the wide stream chunk only.
    try std.testing.expect(std.mem.find(u8, w.buffered(), "SEV2\x00\x01") != null);
    try std.testing.expect(std.mem.find(u8, w.buffered(), "SEVT") == null);
    for (0..3) |i| {
        const sevt = try readStream(w.buffered(), arena.allocator());
        try std.testing.expect(sevt.sealed);
        try std.testing.expectEqualSlices(u8, &salt, &sevt.salt);
        try std.testing.expectEqual(i, sevt.records.len);
        for (sevt.records) |record| {
            try expectTestEventRecord(record);
        }
        try append(&w, salt, test_event);
    }
}

test "append: rolls back the record and reseals the file when full" {
    // next() needs 117 bytes and each append 110 more (7 data + 85
    // properties + 18 framing), so the second append overflows and must
    // leave the first file state intact.
    var buf: [260]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    const salt = @as([32]u8, @splat(0xAB));

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try next(&w, "static.kwev", salt);
    try append(&w, salt, test_event);
    try std.testing.expectError(error.Full, append(&w, salt, test_event));

    const sevt = try readStream(w.buffered(), arena.allocator());
    try std.testing.expect(sevt.sealed);
    try std.testing.expectEqual(1, sevt.records.len);
    try expectTestEventRecord(sevt.records[0]);
}

const RedactedTestEvent = struct {
    event_type: enum(u16) { ping = 100, login = 101 },
    event_data: union(enum) {
        fake: union(enum) {
            ping: struct { a: u32 },
            login: union(enum) {
                login: struct {
                    user: []const u8,
                    password: redact.Redacted([]const u8),
                    attempt: u8,
                },
            },
        },
    },
    properties: struct {
        attempts: u8 = 0,
        correlation_id: correlation.CorrelationID,
    },
};

const redacted_marker = "MARKER-DO-NOT-RECORD-7f3a";

test "append: a Redacted argument is recorded as {len,blake3}, never as content, and the record is flagged" {
    var buf: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    const salt = @as([32]u8, @splat(0xAB));

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try next(&w, "static.kwev", salt);
    try append(&w, salt, RedactedTestEvent{
        .event_type = .ping,
        .event_data = .{ .fake = .{ .ping = .{ .a = 1 } } },
        .properties = .{ .correlation_id = test_cid },
    });
    try append(&w, salt, RedactedTestEvent{
        .event_type = .login,
        .event_data = .{ .fake = .{ .login = .{ .login = .{
            .user = "alice",
            .password = .init(redacted_marker),
            .attempt = 2,
        } } } },
        .properties = .{ .attempts = 1, .correlation_id = test_cid },
    });

    try std.testing.expect(std.mem.find(u8, w.buffered(), redacted_marker) == null);

    const sevt = try readStream(w.buffered(), arena.allocator());
    try std.testing.expect(sevt.sealed);
    try std.testing.expectEqual(2, sevt.records.len);
    try expectTestEventRecord(sevt.records[0]);

    const rec = sevt.records[1];
    try std.testing.expectEqual(101, rec.event_id);
    var digest: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(redacted_marker, &digest, .{});
    var expected_buf: [256]u8 = undefined;
    const expected = try std.fmt.bufPrint(
        &expected_buf,
        ".{{.login=.{{.user=\"alice\",.password=.{{.len={d},.blake3=\"{s}\"}},.attempt=2}}}}",
        .{ redacted_marker.len, &std.fmt.bytesToHex(digest, .lower) },
    );
    try std.testing.expectEqualStrings(expected, rec.data);
    try std.testing.expect(std.mem.find(u8, rec.data, ".user=\"alice\"") != null);
    try std.testing.expect(std.mem.find(u8, rec.data, ".attempt=2") != null);
    try std.testing.expect(std.mem.find(u8, rec.data, redacted_marker) == null);
    try std.testing.expectEqualStrings(
        ".{.attempts=1,.correlation_id=\"" ++ test_cid_hex ++ "\",.redacted=true}",
        rec.properties,
    );
    const cid = (try tools.inspection.recordCid(arena.allocator(), rec.properties)).?;
    try std.testing.expectEqual(test_cid, cid);
    const Args = @FieldType(@FieldType(@FieldType(RedactedTestEvent, "event_data"), "fake"), "login");
    const source = try arena.allocator().dupeSentinel(u8, rec.data, 0);
    var zon_diag: std.zon.parse.Diagnostics = undefined;
    try std.testing.expectError(
        error.ParseZon,
        std.zon.parse.fromSlice(Args, .{
            .gpa = arena.allocator(),
            .arena = arena.allocator(),
            .source = source,
            .diagnostics = &zon_diag,
        }),
    );
}

// Ref all decls — kwev is generic-free, so this reaches the whole package
// (KWEV, Writer, Reader, MappedFile, structures, recorder, and the free fns).
comptime {
    metac.refAllDeclsRecursive(@This());
}

test {
    _ = @import("stream_equivalence.zig");
    _ = @import("old_format.zig");
    _ = @import("tail.zig");
}
