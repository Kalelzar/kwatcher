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
/// CRC-32C; std picks the SSE4.2 instruction when the target has it.
const Crc32c = std.hash.crc.@"CRC-32/ISCSI";
const kwev = @import("structure.zig");

pub const Reader = struct {
    reader: *std.Io.Reader,

    const Error = std.Io.Reader.Error || error{ NotKWEV, CRCMismatch, FileCorrupt, UnsupportedFormatVersion };

    pub fn readMagic(self: *Reader) Error!void {
        var buf: [4]u8 = undefined;
        try self.reader.readSliceAll(&buf);
        if (!std.mem.eql(u8, &buf, "KWEV")) {
            std.log.warn("Expected: KWEV, found: {s}", .{buf});
            return error.NotKWEV;
        }
    }

    pub fn readAll(self: *Reader, allocator: std.mem.Allocator) (Error || error{OutOfMemory})![]const kwev.ChunkData {
        try self.readMagic();
        var list = std.ArrayList(kwev.ChunkData).empty;
        errdefer list.deinit(allocator);
        var streaming = false;
        while (true) {
            const next = try list.addOne(allocator);
            if (!try self.readChunk(next, allocator)) {
                // An unknown chunk, skipped by its size field.
                _ = list.pop();
                continue;
            }
            switch (std.meta.activeTag(next.*)) {
                // SEV2/SEVT is terminal and mutually exclusive with EOF!:
                // after the first one, only further SEV2/SEVT chunks are
                // valid.
                .eof => {
                    if (streaming) return error.FileCorrupt;
                    break;
                },
                .streamed_event => {
                    streaming = true;
                    // A torn chunk taints everything beyond it.
                    if (!next.streamed_event.sealed) break;
                    if (self.reader.bufferedLen() < 4) break;
                    // Only another SEV2/SEVT chunk may follow. A different
                    // known chunk is corruption; anything else is a non-chunk
                    // tail (e.g. the zero-filled remainder of a mapping that
                    // was never truncated because the writer crashed) and
                    // ends the walk.
                    const peeked = try self.reader.peek(4);
                    if (kwev.ChunkTypes.get(peeked[0..4])) |t| {
                        if (t.type != .streamed_event) return error.FileCorrupt;
                    } else break;
                },
                else => if (streaming) return error.FileCorrupt,
            }
        }
        return list.toOwnedSlice(allocator);
    }

    /// Reads one chunk into `chunk`. Returns false, leaving `chunk` alone,
    /// when the chunk's name is unknown: per KWEV §11.2 it is skipped by its
    /// size field (its CRC is still checked).
    pub fn readChunk(self: *Reader, chunk: *kwev.ChunkData, allocator: std.mem.Allocator) (Error || error{OutOfMemory})!bool {
        const name = try self.reader.takeArray(4);
        const named = kwev.ChunkTypes.get(name);
        // SEV2/SEVT do not use the common size/payload/CRC framing.
        if (named) |n| {
            if (n.type == .streamed_event) {
                try self.readStreamedEvent(chunk, allocator, n.wide);
                return true;
            }
        }
        const size = try self.reader.takeInt(u64, .big);
        if (named) |n| switch (n.type) {
            .eof => {
                const crc = try self.reader.takeInt(u32, .big);

                if (crc != 0xAAAAAAAA) {
                    std.log.warn("EOF! chunk has bad CRC: {d}", .{crc});
                    return error.CRCMismatch;
                }
                if (size != self.reader.seek) return error.FileCorrupt;

                chunk.* = .{ .eof = {} };
                return true;
            },
            .header_a => try self.readHeaderA(chunk),
            .drivers => try self.readDrivers(chunk, allocator),
            .event => try self.readEvents(chunk, allocator, n.wide),
            .event_meta => try self.readEventMeta(chunk, allocator, n.wide),
            .event_payloads => try self.readEventPayloads(chunk, allocator, n.wide),
            .event_type => try self.readEventTypes(chunk, allocator),
            .route_op_hash => try self.readRouteOpHashes(chunk, allocator),
            .dict => try self.readDict(chunk),
            .crpt => try self.readCrpt(chunk),
            .link => try self.readLink(chunk),
            .evnc => try self.readEvnc(chunk, size),
            .ecpt => try self.readEcpt(chunk, size),
            .streamed_event => unreachable,
        } else {
            std.log.warn("Skipping unknown chunk {s} ({d} bytes)", .{ name, size });
            try self.reader.discardAll(std.math.cast(usize, size) orelse return error.EndOfStream);
        }

        const end = self.reader.seek;
        if (end < size + 12) {
            std.log.warn("Expected to read at least {d}, actually {d}", .{ size + 12, end });
            return error.FileCorrupt;
        }
        const start = end - size - 12;
        var crc = Crc32c.init();
        // CRC includes chuck name (4 bytes) and the chunk length (8 bytes) in addition to
        // the actual data cotents (end - start) bytes so we need to offset by 12.
        crc.update(self.reader.buffer[start..end]);
        const actual = crc.final();
        const expected = try self.reader.takeInt(u32, .big);
        if (expected != actual) {
            std.log.warn("BAD CRC: {d:04}, expected {d:04}", .{ actual, expected });
            return error.CRCMismatch;
        }
        return named != null;
    }

    /// Wide event chunks (EVN2, EMT2, EDA2, SEV2) open with a u16 format
    /// version; a reader refuses one it does not know.
    pub fn checkFormatVersion(name: []const u8, version: u16) error{UnsupportedFormatVersion}!void {
        if (version == kwev.wide_format_version) return;
        std.log.warn("{s} chunk has format version {d}; this reader knows {d}", .{
            name,
            version,
            kwev.wide_format_version,
        });
        return error.UnsupportedFormatVersion;
    }

    fn readFormatVersion(self: *Reader, ctype: kwev.ChunkType) Error!void {
        try checkFormatVersion(kwev.ChunkNames.get(ctype), try self.reader.takeInt(u16, .big));
    }

    /// A count or length: u32 in the wide chunks, u16 in the old ones.
    fn readLen(self: *Reader, wide: bool) Error!u32 {
        return if (wide) try self.reader.takeInt(u32, .big) else try self.reader.takeInt(u16, .big);
    }

    /// Room for `count` entries of at least `min_entry` bytes each. A count
    /// the remaining bytes cannot hold fails as running out of them would,
    /// without first allocating for it (a u32 count is up to 4 Gi entries).
    fn reserve(self: *Reader, comptime T: type, list: *std.ArrayList(T), allocator: std.mem.Allocator, count: u32, min_entry: usize) (Error || error{OutOfMemory})!void {
        if (count > self.reader.bufferedLen() / min_entry) return error.EndOfStream;
        try list.ensureUnusedCapacity(allocator, count);
    }

    pub fn readHeaderA(self: *Reader, chunk: *kwev.ChunkData) Error!void {
        var h = std.mem.zeroInit(kwev.HeaderA, .{});
        h.version = try self.reader.takeInt(u16, .big);
        h.min_version = try self.reader.takeInt(u16, .big);
        try self.reader.readSliceAll(&h.conf_by);
        const name_len = try self.reader.takeInt(u16, .big);
        h.client_name = try self.reader.take(name_len);
        h.client_version = try self.reader.takeInt(u16, .big);
        h.min_client_version = try self.reader.takeInt(u16, .big);

        chunk.* = .{ .header_a = h };
    }

    pub fn readDrivers(self: *Reader, chunk: *kwev.ChunkData, allocator: std.mem.Allocator) (Error || error{OutOfMemory})!void {
        var h = std.mem.zeroInit(kwev.Drivers, .{});
        var d = std.ArrayList(kwev.Drivers.Driver).empty;
        errdefer d.deinit(allocator);
        const size = try self.reader.takeInt(u16, .big);
        try d.ensureUnusedCapacity(allocator, size);
        for (0..size) |_| {
            var next = d.addOneAssumeCapacity();
            const name_len = try self.reader.takeInt(u16, .big);
            const type_len = try self.reader.takeInt(u16, .big);
            next.name = try self.reader.take(name_len);
            next.type = try self.reader.take(type_len);
            try self.reader.discardAll(2); //FIXME: Maybe we want to actually read this id, eh?
        }

        h.drivers = try d.toOwnedSlice(allocator);

        chunk.* = .{ .drivers = h };
    }

    /// EVN2 (`wide`) or EVNT. Wide: u16 format version, u32 count, then u16
    /// event id, u32 data length, u32 properties length, data, properties.
    /// EVNT: the same without the version, every count and length u16.
    pub fn readEvents(
        self: *Reader,
        chunk: *kwev.ChunkData,
        allocator: std.mem.Allocator,
        wide: bool,
    ) (Error || error{OutOfMemory})!void {
        if (wide) try self.readFormatVersion(.event);
        var d = std.ArrayList(kwev.Event.EventData).empty;
        errdefer d.deinit(allocator);
        const count = try self.readLen(wide);
        try self.reserve(kwev.Event.EventData, &d, allocator, count, if (wide) 10 else 6);
        for (0..count) |_| {
            var next = d.addOneAssumeCapacity();
            next.event_id = try self.reader.takeInt(u16, .big);
            const data_len = try self.readLen(wide);
            const prop_len = try self.readLen(wide);
            next.data = try self.reader.take(data_len);
            next.properties = try self.reader.take(prop_len);
        }

        chunk.* = .{ .event = .{ .events = try d.toOwnedSlice(allocator) } };
    }

    /// EMT2 (`wide`) or EMTA: [u16 format version,] count, then u16 event
    /// id, properties length, properties.
    pub fn readEventMeta(
        self: *Reader,
        chunk: *kwev.ChunkData,
        allocator: std.mem.Allocator,
        wide: bool,
    ) (Error || error{OutOfMemory})!void {
        if (wide) try self.readFormatVersion(.event_meta);
        var d = std.ArrayList(kwev.EventMeta.MetadataEvent).empty;
        errdefer d.deinit(allocator);
        const count = try self.readLen(wide);
        try self.reserve(kwev.EventMeta.MetadataEvent, &d, allocator, count, if (wide) 6 else 4);
        for (0..count) |_| {
            var next = d.addOneAssumeCapacity();
            next.event_id = try self.reader.takeInt(u16, .big);
            const prop_len = try self.readLen(wide);
            next.properties = try self.reader.take(prop_len);
        }

        chunk.* = .{ .event_meta = .{ .events = try d.toOwnedSlice(allocator) } };
    }

    /// EDA2 (`wide`) or EDAT: [u16 format version,] count, then data
    /// length, data.
    pub fn readEventPayloads(
        self: *Reader,
        chunk: *kwev.ChunkData,
        allocator: std.mem.Allocator,
        wide: bool,
    ) (Error || error{OutOfMemory})!void {
        if (wide) try self.readFormatVersion(.event_payloads);
        var d = std.ArrayList(kwev.EventPayloads.Payload).empty;
        errdefer d.deinit(allocator);
        const count = try self.readLen(wide);
        try self.reserve(kwev.EventPayloads.Payload, &d, allocator, count, if (wide) 4 else 2);
        for (0..count) |_| {
            const data_len = try self.readLen(wide);
            d.addOneAssumeCapacity().* = .{ .data = try self.reader.take(data_len) };
        }

        chunk.* = .{ .event_payloads = .{ .payloads = try d.toOwnedSlice(allocator) } };
    }

    pub fn readEventTypes(
        self: *Reader,
        chunk: *kwev.ChunkData,
        allocator: std.mem.Allocator,
    ) (Error || error{OutOfMemory})!void {
        var h = std.mem.zeroInit(kwev.EventType, .{});
        var d = std.ArrayList(kwev.EventType.Mapping).empty;
        errdefer d.deinit(allocator);
        h.driver_id = try self.reader.takeInt(u16, .big);
        const size = try self.reader.takeInt(u16, .big);
        try d.ensureUnusedCapacity(allocator, size);
        for (0..size) |_| {
            var next = d.addOneAssumeCapacity();
            next.value = try self.reader.takeInt(u16, .big);
            const identifier_len = try self.reader.takeInt(u16, .big);
            next.identifier = try self.reader.take(identifier_len);
        }

        h.mappings = try d.toOwnedSlice(allocator);

        chunk.* = .{ .event_type = h };
    }

    pub fn readRouteOpHashes(
        self: *Reader,
        chunk: *kwev.ChunkData,
        allocator: std.mem.Allocator,
    ) (Error || error{OutOfMemory})!void {
        var h = std.mem.zeroInit(kwev.RouteOpHash, .{});
        var d = std.ArrayList(kwev.RouteOpHash.Mapping).empty;
        errdefer d.deinit(allocator);
        h.driver_id = try self.reader.takeInt(u16, .big);
        const size = try self.reader.takeInt(u16, .big);
        try d.ensureUnusedCapacity(allocator, size);
        for (0..size) |_| {
            var next = d.addOneAssumeCapacity();
            next.hash = try self.reader.takeInt(u32, .big);
            const identifier_len = try self.reader.takeInt(u16, .big);
            next.identifier = try self.reader.take(identifier_len);
        }

        h.mappings = try d.toOwnedSlice(allocator);

        chunk.* = .{ .route_op_hash = h };
    }

    pub fn readDict(self: *Reader, chunk: *kwev.ChunkData) Error!void {
        const id = try self.reader.takeInt(u16, .big);
        const version = try self.reader.takeInt(u16, .big);
        const algorithm = try self.reader.takeInt(u8, .big);
        const size = try self.reader.takeInt(u32, .big);
        chunk.* = .{ .dict = .{
            .id = id,
            .version = version,
            .algorithm = std.enums.fromInt(kwev.DictAlgorithm, algorithm) orelse
                return error.FileCorrupt,
            .dictionary = try self.reader.take(size),
        } };
    }

    pub fn readCrpt(self: *Reader, chunk: *kwev.ChunkData) Error!void {
        const key_id = (try self.reader.takeArray(16)).*;
        const algorithm = try self.reader.takeInt(u8, .big);
        chunk.* = .{ .crpt = .{
            .key_id = key_id,
            .algorithm = std.enums.fromInt(kwev.CryptAlgorithm, algorithm) orelse
                return error.FileCorrupt,
        } };
    }

    /// The compressed data runs to the end of the chunk, so this is the one
    /// payload reader that needs the chunk size.
    pub fn readEvnc(self: *Reader, chunk: *kwev.ChunkData, size: u64) Error!void {
        const envelope = 1 + 2 + 2 + 8;
        if (size < envelope) return error.FileCorrupt;
        const compression = try self.reader.takeInt(u8, .big);
        const dictionary_id = try self.reader.takeInt(u16, .big);
        const dictionary_version = try self.reader.takeInt(u16, .big);
        const uncompressed_size = try self.reader.takeInt(u64, .big);
        chunk.* = .{ .evnc = .{
            .compression = std.enums.fromInt(kwev.CompressionType, compression) orelse
                return error.FileCorrupt,
            .dictionary_id = dictionary_id,
            .dictionary_version = dictionary_version,
            .uncompressed_size = uncompressed_size,
            .compressed_data = try self.reader.take(@intCast(size - envelope)),
        } };
    }

    /// ECPT: key id, nonce, u64 encrypted data length, the data, auth tag.
    /// Carried as it is; the length must account for the whole payload.
    pub fn readEcpt(self: *Reader, chunk: *kwev.ChunkData, size: u64) Error!void {
        if (size < kwev.Ecpt.envelope_len) return error.FileCorrupt;
        const key_id = (try self.reader.takeArray(16)).*;
        const nonce = (try self.reader.takeArray(12)).*;
        const len = try self.reader.takeInt(u64, .big);
        if (len != size - kwev.Ecpt.envelope_len) return error.FileCorrupt;
        const data = try self.reader.take(std.math.cast(usize, len) orelse return error.EndOfStream);
        chunk.* = .{ .ecpt = .{
            .key_id = key_id,
            .nonce = nonce,
            .encrypted_data = data,
            .auth_tag = (try self.reader.takeArray(16)).*,
        } };
    }

    /// Walks a SEV2 (`wide`) or SEVT chunk record by record per the recovery
    /// procedure: a record with a valid CRC (over salt || size || body) is
    /// accepted, a zero size must be followed by a valid end marker for the
    /// chunk to count as sealed, and anything else tears the chunk — the
    /// records gathered so far are kept and `sealed` is left false. SEV2
    /// carries a format version between its name and its salt; a version
    /// this reader does not know is an error, not a torn chunk.
    pub fn readStreamedEvent(
        self: *Reader,
        chunk: *kwev.ChunkData,
        allocator: std.mem.Allocator,
        wide: bool,
    ) (Error || error{OutOfMemory})!void {
        const name: []const u8 = if (wide) "SEV2" else "SEVT";
        if (wide) try self.readFormatVersion(.streamed_event);
        const salt = (try self.reader.takeArray(32)).*;
        if (std.mem.allEqual(u8, &salt, 0)) {
            std.log.warn("{s} chunk has an all-zero salt", .{name});
            return error.FileCorrupt;
        }

        var records = std.ArrayList(kwev.Event.EventData).empty;
        errdefer records.deinit(allocator);
        var sealed = false;

        walk: while (true) {
            if (self.reader.bufferedLen() < 4) break :walk; // torn
            const size = try self.reader.takeInt(u32, .big);
            if (size == 0) {
                // Validate the rest of the end marker: salt, name, CRC.
                if (self.reader.bufferedLen() < 40) break :walk; // torn
                const msalt = try self.reader.takeArray(32);
                const mname = try self.reader.takeArray(4);
                const mcrc = try self.reader.takeInt(u32, .big);
                var crc = Crc32c.init();
                crc.update(&[_]u8{ 0, 0, 0, 0 });
                crc.update(msalt);
                crc.update(mname);
                sealed = std.mem.eql(u8, msalt, &salt) and
                    std.mem.eql(u8, mname, name) and
                    crc.final() == mcrc;
                break :walk;
            }
            // Record: size bytes of body followed by its CRC.
            if (self.reader.bufferedLen() < @as(u64, size) + 4) break :walk; // torn
            const body = try self.reader.take(size);
            const rcrc = try self.reader.takeInt(u32, .big);
            var crc = Crc32c.init();
            crc.update(&salt);
            var size_be: [4]u8 = undefined;
            std.mem.writeInt(u32, &size_be, size, .big);
            crc.update(&size_be);
            crc.update(body);
            if (crc.final() != rcrc) break :walk; // torn
            const record = kwev.StreamedEvent.parseRecord(body, wide) catch break :walk; // torn
            try records.append(allocator, record);
        }

        if (!sealed) {
            std.log.warn(
                "{s} chunk is torn; keeping {d} valid records",
                .{ name, records.items.len },
            );
        }

        chunk.* = .{ .streamed_event = .{
            .salt = salt,
            .records = try records.toOwnedSlice(allocator),
            .sealed = sealed,
        } };
    }

    pub fn readLink(self: *Reader, chunk: *kwev.ChunkData) (Error || error{OutOfMemory})!void {
        const ltype = try self.reader.takeInt(u16, .big);
        const l = std.enums.fromInt(kwev.LinkType, ltype) orelse return error.FileCorrupt;
        switch (l) {
            inline .http, .rel, .abs => |e| {
                const len = try self.reader.takeInt(u16, .big);
                chunk.* = .{ .link = @unionInit(
                    kwev.Link,
                    @tagName(e),
                    try self.reader.take(len),
                ) };
            },
            .jump => {
                const offs = try self.reader.takeInt(u64, .big);
                const buf = try self.reader.takeArray(4);
                chunk.* = .{
                    .link = .{
                        .jump = .{
                            .name = @splat(0),
                            .offset = offs,
                        },
                    },
                };
                @memcpy(&chunk.*.link.jump.name, buf);
            },
        }
    }
};

// Roundtrip tests: whatever the Writer produces, the Reader must parse back
// into the exact same chunks.

const Writer = @import("writer.zig").Writer;

fn expectChunkEql(expected: kwev.ChunkData, actual: kwev.ChunkData) !void {
    const t = std.testing;
    try t.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(actual));
    switch (expected) {
        .header_a => |e| {
            const a = actual.header_a;
            try t.expectEqual(e.version, a.version);
            try t.expectEqual(e.min_version, a.min_version);
            try t.expectEqualSlices(u8, &e.conf_by, &a.conf_by);
            try t.expectEqualStrings(e.client_name, a.client_name);
            try t.expectEqual(e.client_version, a.client_version);
            try t.expectEqual(e.min_client_version, a.min_client_version);
        },
        .drivers => |e| {
            const a = actual.drivers;
            try t.expectEqual(e.drivers.len, a.drivers.len);
            for (e.drivers, a.drivers) |ed, ad| {
                try t.expectEqualStrings(ed.name, ad.name);
                try t.expectEqualStrings(ed.type, ad.type);
            }
        },
        .event_type => |e| {
            const a = actual.event_type;
            try t.expectEqual(e.driver_id, a.driver_id);
            try t.expectEqual(e.mappings.len, a.mappings.len);
            for (e.mappings, a.mappings) |em, am| {
                try t.expectEqual(em.value, am.value);
                try t.expectEqualStrings(em.identifier, am.identifier);
            }
        },
        .route_op_hash => |e| {
            const a = actual.route_op_hash;
            try t.expectEqual(e.driver_id, a.driver_id);
            try t.expectEqual(e.mappings.len, a.mappings.len);
            for (e.mappings, a.mappings) |em, am| {
                try t.expectEqual(em.hash, am.hash);
                try t.expectEqualStrings(em.identifier, am.identifier);
            }
        },
        .event => |e| {
            const a = actual.event;
            try t.expectEqual(e.events.len, a.events.len);
            for (e.events, a.events) |ee, ae| {
                try t.expectEqual(ee.event_id, ae.event_id);
                try t.expectEqualStrings(ee.data, ae.data);
                try t.expectEqualStrings(ee.properties, ae.properties);
            }
        },
        .event_meta => |e| {
            const a = actual.event_meta;
            try t.expectEqual(e.events.len, a.events.len);
            for (e.events, a.events) |ee, ae| {
                try t.expectEqual(ee.event_id, ae.event_id);
                try t.expectEqualStrings(ee.properties, ae.properties);
            }
        },
        .event_payloads => |e| {
            const a = actual.event_payloads;
            try t.expectEqual(e.payloads.len, a.payloads.len);
            for (e.payloads, a.payloads) |ep, ap| try t.expectEqualStrings(ep.data, ap.data);
        },
        .ecpt => |e| {
            const a = actual.ecpt;
            try t.expectEqualSlices(u8, &e.key_id, &a.key_id);
            try t.expectEqualSlices(u8, &e.nonce, &a.nonce);
            try t.expectEqualSlices(u8, e.encrypted_data, a.encrypted_data);
            try t.expectEqualSlices(u8, &e.auth_tag, &a.auth_tag);
        },
        .crpt => |e| try t.expectEqual(e, actual.crpt),
        .link => |e| {
            const a = actual.link;
            try t.expectEqual(std.meta.activeTag(e), std.meta.activeTag(a));
            switch (e) {
                .rel => |path| try t.expectEqualStrings(path, a.rel),
                .abs => |path| try t.expectEqualStrings(path, a.abs),
                .http => |path| try t.expectEqualStrings(path, a.http),
                .jump => |j| {
                    try t.expectEqual(j.offset, a.jump.offset);
                    try t.expectEqualSlices(u8, &j.name, &a.jump.name);
                },
            }
        },
        .dict => |e| {
            const a = actual.dict;
            try t.expectEqual(e.id, a.id);
            try t.expectEqual(e.version, a.version);
            try t.expectEqual(e.algorithm, a.algorithm);
            try t.expectEqualSlices(u8, e.dictionary, a.dictionary);
        },
        .evnc => |e| {
            const a = actual.evnc;
            try t.expectEqual(e.compression, a.compression);
            try t.expectEqual(e.dictionary_id, a.dictionary_id);
            try t.expectEqual(e.dictionary_version, a.dictionary_version);
            try t.expectEqual(e.uncompressed_size, a.uncompressed_size);
            try t.expectEqualSlices(u8, e.compressed_data, a.compressed_data);
        },
        .streamed_event => |e| {
            const a = actual.streamed_event;
            try t.expectEqualSlices(u8, &e.salt, &a.salt);
            try t.expectEqual(e.sealed, a.sealed);
            try t.expectEqual(e.records.len, a.records.len);
            for (e.records, a.records) |er, ar| {
                try t.expectEqual(er.event_id, ar.event_id);
                try t.expectEqualStrings(er.data, ar.data);
                try t.expectEqualStrings(er.properties, ar.properties);
            }
        },
        .eof => {},
    }
}

fn expectRoundtrip(chunks: []const kwev.ChunkData) !void {
    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    var writer = Writer{ .writer = &w };
    const size = try writer.writeAll(chunks);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var r = std.Io.Reader.fixed(buf[0..size]);
    var reader = Reader{ .reader = &r };
    const read = try reader.readAll(arena.allocator());

    // A file ending in SEVT chunks has no EOF! chunk; anything else gets a
    // trailing EOF appended by the writer and returned by readAll.
    const streaming = chunks.len != 0 and
        std.meta.activeTag(chunks[chunks.len - 1]) == .streamed_event;
    try std.testing.expectEqual(chunks.len + @intFromBool(!streaming), read.len);
    for (chunks, read[0..chunks.len]) |expected, actual| {
        try expectChunkEql(expected, actual);
    }
    if (!streaming) {
        try std.testing.expectEqual(kwev.ChunkType.eof, std.meta.activeTag(read[read.len - 1]));
    }
}

test "roundtrip: empty file (magic + EOF only)" {
    try expectRoundtrip(&.{});
}

test "roundtrip: HDRA" {
    try expectRoundtrip(&.{
        .{ .header_a = .{
            .version = 1,
            .min_version = 1,
            .conf_by = "HDRA".*,
            .client_name = "test-client",
            .client_version = 3,
            .min_client_version = 2,
        } },
    });
}

test "roundtrip: DRVS" {
    try expectRoundtrip(&.{
        .{ .drivers = .{ .drivers = &.{
            .{ .name = "proc", .type = "ProcDriver" },
            .{ .name = "net", .type = "NetDriver" },
        } } },
    });
}

test "roundtrip: ETYP" {
    try expectRoundtrip(&.{
        .{ .event_type = .{
            .driver_id = 1,
            .mappings = &.{
                .{ .value = 0, .identifier = "started" },
                .{ .value = 1, .identifier = "stopped" },
            },
        } },
    });
}

test "roundtrip: ROPH" {
    try expectRoundtrip(&.{
        .{ .route_op_hash = .{
            .driver_id = 1,
            .mappings = &.{
                .{ .hash = 0x07CA1195, .identifier = "heartbeat_tick" },
                .{ .hash = 0xA79E4417, .identifier = "publish heartbeat" },
            },
        } },
    });
}

test "roundtrip: DICT" {
    try expectRoundtrip(&.{
        .{ .dict = .{
            .id = 3,
            .version = 2,
            .algorithm = .zstd,
            .dictionary = "raw dictionary bytes",
        } },
    });
}

test "roundtrip: EVNC (raw bytes carried opaquely)" {
    try expectRoundtrip(&.{
        .{ .evnc = .{
            .compression = .zstd,
            .dictionary_id = 3,
            .dictionary_version = 2,
            .uncompressed_size = 1234,
            .compressed_data = "opaque compressed payload",
        } },
    });
}

test "roundtrip: EVN2" {
    try expectRoundtrip(&.{
        .{ .event = .{ .events = &.{
            .{ .event_id = 0, .data = "hello", .properties = ".{}" },
            .{ .event_id = 1, .data = "world!", .properties = ".{.a=1}" },
        } } },
    });
}

test "roundtrip: EMT2 and EDA2" {
    try expectRoundtrip(&.{
        .{ .event_meta = .{ .events = &.{
            .{ .event_id = 0, .properties = ".{}" },
            .{ .event_id = 1, .properties = ".{.a=1}" },
        } } },
        .{ .event_payloads = .{ .payloads = &.{
            .{ .data = "hello" },
            .{ .data = "" },
        } } },
        .{ .event_meta = .{ .events = &.{} } },
        .{ .event_payloads = .{ .payloads = &.{} } },
    });
}

test "roundtrip: ECPT (envelope carried opaquely) after EMT2" {
    try expectRoundtrip(&.{
        .{ .event_meta = .{ .events = &.{.{ .event_id = 0, .properties = ".{}" }} } },
        .{ .ecpt = .{
            .key_id = "0123456789abcdef".*,
            .nonce = "nonce-12byte".*,
            .encrypted_data = "ciphertext of an EDA2 chunk",
            .auth_tag = "tag-tag-tag-tag!".*,
        } },
        .{ .ecpt = .{ .key_id = @splat(0), .nonce = @splat(0xFF), .encrypted_data = "", .auth_tag = @splat(7) } },
    });
}

test "reader: an ECPT whose data length disagrees with its size is FileCorrupt" {
    var buf: [128]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try w.writeAll("KWEV");
    const start = w.end;
    // 16 + 12 + 8 + 4 + 16 = 56 payload bytes, but the length says 5.
    try w.writeAll("ECPT");
    try w.writeInt(u64, 56, .big);
    try w.splatByteAll('k', 16);
    try w.splatByteAll('n', 12);
    try w.writeInt(u64, 5, .big);
    try w.writeAll("data");
    try w.splatByteAll('t', 16);
    try w.writeInt(u32, Crc32c.hash(buf[start..w.end]), .big);
    var r = std.Io.Reader.fixed(w.buffered());
    var reader = Reader{ .reader = &r };
    try std.testing.expectError(error.FileCorrupt, reader.readAll(std.testing.allocator));
}

test "roundtrip: EVN2 with an event over the old u16 limits" {
    // The reason for the wide chunks: bodies over 65535 bytes.
    const big = try std.testing.allocator.alloc(u8, 70_000);
    defer std.testing.allocator.free(big);
    @memset(big, 'b');
    const buf = try std.testing.allocator.alloc(u8, 2 * big.len + 256);
    defer std.testing.allocator.free(buf);
    var w = std.Io.Writer.fixed(buf);
    var writer = Writer{ .writer = &w };
    const chunks = [_]kwev.ChunkData{
        .{ .event = .{ .events = &.{.{ .event_id = 7, .data = big, .properties = big }} } },
    };
    const size = try writer.writeAll(&chunks);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var r = std.Io.Reader.fixed(buf[0..size]);
    var reader = Reader{ .reader = &r };
    const read = try reader.readAll(arena.allocator());
    try std.testing.expectEqual(2, read.len);
    try expectChunkEql(chunks[0], read[0]);
}

test "roundtrip: LINK (all variants)" {
    try expectRoundtrip(&.{
        .{ .link = .{ .rel = "defs.kwev" } },
        .{ .link = .{ .abs = "/var/defs.kwev" } },
        .{ .link = .{ .http = "https://example.com/defs.kwev" } },
        .{ .link = .{ .jump = .{ .offset = 0x0102030405060708, .name = "DRVS".* } } },
    });
}

test "roundtrip: full file with every chunk type" {
    try expectRoundtrip(&.{
        .{ .header_a = .{
            .version = 1,
            .min_version = 1,
            .conf_by = "HDRA".*,
            .client_name = "test-client",
            .client_version = 3,
            .min_client_version = 2,
        } },
        .{ .drivers = .{ .drivers = &.{
            .{ .name = "proc", .type = "ProcDriver" },
        } } },
        .{ .event_type = .{
            .driver_id = 0,
            .mappings = &.{
                .{ .value = 0, .identifier = "started" },
            },
        } },
        .{ .link = .{ .rel = "defs.kwev" } },
        .{ .event = .{ .events = &.{
            .{ .event_id = 0, .data = "hello", .properties = ".{}" },
        } } },
        .{ .event_meta = .{ .events = &.{
            .{ .event_id = 0, .properties = ".{}" },
        } } },
        .{ .event_payloads = .{ .payloads = &.{
            .{ .data = "hello" },
        } } },
    });
}

fn testSalt(seed: u8) [32]u8 {
    std.debug.assert(seed != 0);
    var salt: [32]u8 = undefined;
    for (&salt, 0..) |*b, i| b.* = seed +% @as(u8, @intCast(i));
    return salt;
}

// Two records totalling 26 and 31 bytes on the wire in SEV2 (u32 size +
// 10-byte event header + data + properties + u32 CRC), 22 and 27 in SEVT
// (6-byte header); the recovery tests below rely on these sizes.
const test_records = [_]kwev.Event.EventData{
    .{ .event_id = 0, .data = "hello", .properties = ".{}" },
    .{ .event_id = 1, .data = "world!", .properties = ".{.a=1}" },
};

test "roundtrip: SEV2" {
    try expectRoundtrip(&.{
        .{ .streamed_event = .{
            .salt = testSalt(1),
            .records = &test_records,
        } },
    });
}

test "roundtrip: regular chunks then SEV2" {
    try expectRoundtrip(&.{
        .{ .header_a = .{
            .version = 1,
            .min_version = 1,
            .conf_by = "HDRA".*,
            .client_name = "test-client",
            .client_version = 3,
            .min_client_version = 2,
        } },
        .{ .link = .{ .rel = "defs.kwev" } },
        .{ .streamed_event = .{
            .salt = testSalt(1),
            .records = &.{test_records[0]},
        } },
    });
}

test "roundtrip: consecutive SEV2 chunks" {
    try expectRoundtrip(&.{
        .{ .streamed_event = .{
            .salt = testSalt(1),
            .records = &test_records,
        } },
        .{ .streamed_event = .{
            .salt = testSalt(7),
            .records = &.{.{ .event_id = 2, .data = "three", .properties = ".{}" }},
        } },
    });
}

fn readBack(bytes: []const u8, allocator: std.mem.Allocator) ![]const kwev.ChunkData {
    var r = std.Io.Reader.fixed(bytes);
    var reader = Reader{ .reader = &r };
    return reader.readAll(allocator);
}

/// The recovery tests run on both stream chunk forms.
const StreamForm = struct {
    wide: bool,
    /// Bytes before the first record: name, [format version,] salt.
    header: usize,
    /// On-wire size of each test record.
    record: [2]usize,
};

const stream_forms = [_]StreamForm{
    .{ .wide = true, .header = 4 + 2 + 32, .record = .{ 26, 31 } },
    .{ .wide = false, .header = 4 + 32, .record = .{ 22, 27 } },
};

/// A file holding one stream chunk (SEV2 or SEVT) with `records`.
fn streamFile(buf: []u8, form: StreamForm, records: []const kwev.Event.EventData) ![]u8 {
    var w = std.Io.Writer.fixed(buf);
    var writer = Writer{ .writer = &w };
    const chunk = kwev.ChunkData{ .streamed_event = .{ .salt = testSalt(1), .records = records } };
    try writer.writeMagic();
    if (form.wide) try writer.writeChunk(chunk) else try old_format.writeChunk(&w, chunk);
    return w.buffered();
}

test "SEV2/SEVT recovery: torn end marker keeps all records" {
    for (stream_forms) |form| {
        var buf: [512]u8 = undefined;
        const file = try streamFile(&buf, form, &test_records);

        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();

        // Cut into the 44-byte end marker: both records stay valid.
        const read = try readBack(file[0 .. file.len - 10], arena.allocator());
        try std.testing.expectEqual(1, read.len);
        const sevt = read[0].streamed_event;
        try std.testing.expect(!sevt.sealed);
        try std.testing.expectEqual(2, sevt.records.len);
        try std.testing.expectEqualStrings("hello", sevt.records[0].data);
        try std.testing.expectEqualStrings("world!", sevt.records[1].data);
    }
}

test "SEV2/SEVT recovery: truncation mid-record keeps the valid prefix" {
    for (stream_forms) |form| {
        var buf: [512]u8 = undefined;
        const file = try streamFile(&buf, form, &test_records);

        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();

        // magic + chunk header + record 0, then cut 5 bytes into record 1.
        const read = try readBack(file[0 .. 4 + form.header + form.record[0] + 5], arena.allocator());
        try std.testing.expectEqual(1, read.len);
        const sevt = read[0].streamed_event;
        try std.testing.expect(!sevt.sealed);
        try std.testing.expectEqual(1, sevt.records.len);
        try std.testing.expectEqualStrings("hello", sevt.records[0].data);
    }
}

test "SEV2/SEVT recovery: corrupt record tears the chunk at that record" {
    for (stream_forms) |form| {
        var buf: [512]u8 = undefined;
        const file = try streamFile(&buf, form, &test_records);

        // Flip a byte in record 1's body: magic + chunk header + record 0 +
        // record 1's size field.
        file[4 + form.header + form.record[0] + 4] ^= 0xFF;

        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();

        const read = try readBack(file, arena.allocator());
        try std.testing.expectEqual(1, read.len);
        const sevt = read[0].streamed_event;
        try std.testing.expect(!sevt.sealed);
        try std.testing.expectEqual(1, sevt.records.len);
        try std.testing.expectEqualStrings("hello", sevt.records[0].data);
    }
}

test "SEV2/SEVT recovery: record body that is not an event tears the chunk" {
    // A record whose CRC verifies but whose body is not one event (here:
    // lengths that disagree with the record size) is invalid.
    const salt = testSalt(1);
    const Case = struct { head: []const u8, size: []const u8, body: []const u8, marker: []const u8 };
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
    const cases = [_]Case{
        .{
            .head = "SEV2\x00\x01",
            .size = "\x00\x00\x00\x0F", // record size = 15
            .body = "\x00\x00" ++ "\x00\x00\x00\xFF" ++ "\x00\x00\x00\x03" ++ "hi" ++ ".{}",
            .marker = &sev2_marker,
        },
        .{
            .head = "SEVT",
            .size = "\x00\x00\x00\x0B", // record size = 11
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

        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();

        const read = try readBack(w.buffered(), arena.allocator());
        try std.testing.expectEqual(1, read.len);
        const sevt = read[0].streamed_event;
        try std.testing.expect(!sevt.sealed);
        try std.testing.expectEqual(0, sevt.records.len);
    }
}

test "SEV2/SEVT recovery: corrupt end marker tears the chunk" {
    for (stream_forms) |form| {
        var buf: [512]u8 = undefined;
        const file = try streamFile(&buf, form, test_records[0..1]);

        // Flip a salt byte inside the end marker (marker starts at len - 44,
        // its salt 4 bytes after that).
        file[file.len - 40] ^= 0xFF;

        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();

        const read = try readBack(file, arena.allocator());
        try std.testing.expectEqual(1, read.len);
        const sevt = read[0].streamed_event;
        try std.testing.expect(!sevt.sealed);
        try std.testing.expectEqual(1, sevt.records.len);
    }
}

test "SEV2/SEVT recovery: an end marker naming the other form tears the chunk" {
    // A SEV2 chunk must end in a SEV2 marker, a SEVT chunk in a SEVT one.
    const salt = testSalt(1);
    var buf: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    var writer = Writer{ .writer = &w };
    try writer.writeMagic();
    try writer.writeStreamHeader(salt);
    try writer.writeStreamRecord(salt, test_records[0]);
    try old_format.writeSevtEndMarker(&w, salt);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const read = try readBack(w.buffered(), arena.allocator());
    try std.testing.expect(!read[0].streamed_event.sealed);
    try std.testing.expectEqual(1, read[0].streamed_event.records.len);
}

test "SEV2/SEVT reject an all-zero salt" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const zeros: [32]u8 = @splat(0);
    for ([_][]const u8{ "SEV2\x00\x01", "SEVT" }) |head| {
        const bytes = try std.mem.concat(arena.allocator(), u8, &.{ "KWEV", head, &zeros });
        try std.testing.expectError(
            error.FileCorrupt,
            readBack(bytes, arena.allocator()),
        );
    }
}

test "SEVT recovery: a zero tail after a sealed chunk is tolerated" {
    // A crashed writer leaves the rest of the file mapping zero-filled
    // because nothing truncated it; the sealed chunk must still read back.
    var buf: [512]u8 = @splat(0);
    var w = std.Io.Writer.fixed(&buf);
    var writer = Writer{ .writer = &w };
    _ = try writer.writeAll(&.{
        .{ .streamed_event = .{
            .salt = testSalt(1),
            .records = &test_records,
        } },
    });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // Read the whole buffer, zero tail included.
    const read = try readBack(&buf, arena.allocator());
    try std.testing.expectEqual(1, read.len);
    const sevt = read[0].streamed_event;
    try std.testing.expect(sevt.sealed);
    try std.testing.expectEqual(2, sevt.records.len);
}

test "no chunk may follow a SEVT chunk" {
    var buf: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    var writer = Writer{ .writer = &w };
    try writer.writeMagic();
    try writer.writeChunk(.{ .streamed_event = .{
        .salt = testSalt(1),
        .records = &.{test_records[0]},
    } });
    try writer.writeChunk(.{ .eof = {} });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try std.testing.expectError(
        error.FileCorrupt,
        readBack(w.buffered(), arena.allocator()),
    );
}

test "reader rejects a bad magic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var r = std.Io.Reader.fixed("NOPE");
    var reader = Reader{ .reader = &r };
    try std.testing.expectError(error.NotKWEV, reader.readAll(arena.allocator()));
}

test "reader rejects a corrupted chunk payload" {
    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    var writer = Writer{ .writer = &w };
    const size = try writer.writeAll(&.{
        .{ .header_a = .{
            .version = 1,
            .min_version = 1,
            .conf_by = "HDRA".*,
            .client_name = "test-client",
            .client_version = 3,
            .min_client_version = 2,
        } },
    });

    // Flip a byte inside the HDRA payload: the client name starts at offset 26
    // (4 magic + 4 name + 8 size + 2 version + 2 min version + 4 conf_by +
    // 2 name length), so this corrupts a name byte without breaking framing.
    buf[30] ^= 0xFF;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var r = std.Io.Reader.fixed(buf[0..size]);
    var reader = Reader{ .reader = &r };
    try std.testing.expectError(error.CRCMismatch, reader.readAll(arena.allocator()));
}

test "reader: a file cut inside a DRVS driver id is EndOfStream" {
    var buf: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    var writer = Writer{ .writer = &w };
    _ = try writer.writeAll(&.{.{ .drivers = .{ .drivers = &.{.{ .name = "p", .type = "T" }} } }});

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // magic (4) + name/size (12) + count (2) + lengths (4) + "p" "T" (2),
    // then one of the two id bytes.
    try std.testing.expectError(error.EndOfStream, readBack(buf[0 .. 4 + 12 + 2 + 4 + 2 + 1], arena.allocator()));
}

test "reader: an unknown LINK type is FileCorrupt" {
    var buf: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try w.writeAll("KWEV" ++ "LINK" ++ "\x00\x00\x00\x00\x00\x00\x00\x04" ++ "\x00\x09\x00\x00");
    try w.writeInt(u32, Crc32c.hash(buf[4..20]), .big);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.FileCorrupt, readBack(w.buffered(), arena.allocator()));
}

// Old and new formats side by side.

const old_format = @import("old_format.zig");

const fixture_chunks = [_]kwev.ChunkData{
    .{ .header_a = .{
        .version = 1,
        .min_version = 1,
        .conf_by = "HDRA".*,
        .client_name = "test-client",
        .client_version = 3,
        .min_client_version = 2,
    } },
    .{ .drivers = .{ .drivers = &.{.{ .name = "proc", .type = "ProcDriver" }} } },
    .{ .event = .{ .events = test_records[0..1] } },
};

test "reader: an old-format file (EVNT) and a new one (EVN2) read back the same chunks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const new_file = @import("writer.zig").whole_file_golden;
    for ([_][]const u8{ old_format.whole_file_golden, new_file }) |bytes| {
        const read = try readBack(bytes, arena.allocator());
        try std.testing.expectEqual(fixture_chunks.len + 1, read.len);
        for (fixture_chunks, read[0..fixture_chunks.len]) |e, a| try expectChunkEql(e, a);
        try std.testing.expect(read[read.len - 1] == .eof);
    }
}

test "reader: old EMTA, EDAT and SEVT chunks read back" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const chunks = [_]kwev.ChunkData{
        fixture_chunks[0],
        .{ .event_meta = .{ .events = &.{
            .{ .event_id = 0, .properties = ".{}" },
            .{ .event_id = 1, .properties = ".{.a=1}" },
        } } },
        .{ .event_payloads = .{ .payloads = &.{ .{ .data = "hello" }, .{ .data = "world!" } } } },
        .{ .event = .{ .events = &test_records } },
        .{ .streamed_event = .{ .salt = testSalt(1), .records = &test_records } },
        .{ .streamed_event = .{ .salt = testSalt(5), .records = test_records[1..] } },
    };
    const bytes = try old_format.file(arena.allocator(), &chunks);
    try std.testing.expect(std.mem.find(u8, bytes, "EMTA") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "SEVT") != null);
    const read = try readBack(bytes, arena.allocator());
    try std.testing.expectEqual(chunks.len, read.len);
    for (chunks, read) |e, a| try expectChunkEql(e, a);
}

/// `chunk` as Writer writes it, with its format version replaced and the
/// chunk CRC (framed chunks) recomputed; framed chunks get an EOF! after.
fn withFormatVersion(buf: []u8, chunk: kwev.ChunkData, version: u16) ![]u8 {
    var w = std.Io.Writer.fixed(buf);
    var writer = Writer{ .writer = &w };
    try writer.writeMagic();
    try writer.writeChunk(chunk);
    const bytes = w.buffered();
    if (chunk == .streamed_event) {
        // Name, then the version: no chunk CRC.
        std.mem.writeInt(u16, bytes[8..10], version, .big);
        return bytes;
    }
    // Name, u64 size, then the version; the CRC closes the chunk.
    std.mem.writeInt(u16, bytes[16..18], version, .big);
    std.mem.writeInt(u32, bytes[bytes.len - 4 ..][0..4], Crc32c.hash(bytes[4 .. bytes.len - 4]), .big);
    try writer.writeChunk(.{ .eof = {} });
    return w.buffered();
}

const wide_chunks = [_]kwev.ChunkData{
    .{ .event = .{ .events = &test_records } },
    .{ .event_meta = .{ .events = &.{.{ .event_id = 0, .properties = ".{}" }} } },
    .{ .event_payloads = .{ .payloads = &.{.{ .data = "hello" }} } },
    .{ .streamed_event = .{ .salt = testSalt(1), .records = &test_records } },
};

test "reader: a wide chunk with a format version it does not know is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (wide_chunks) |c| {
        var buf: [512]u8 = undefined;
        // Version 1 reads; the framing of the patched file is intact.
        _ = try readBack(try withFormatVersion(&buf, c, 1), arena.allocator());
        for ([_]u16{ 0, 2, 0xFFFF }) |v| {
            try std.testing.expectError(
                error.UnsupportedFormatVersion,
                readBack(try withFormatVersion(&buf, c, v), arena.allocator()),
            );
        }
    }
}

/// A framed chunk with any name: u64 size, payload, CRC.
fn writeFramed(w: *std.Io.Writer, name: *const [4]u8, payload: []const u8) !void {
    const start = w.end;
    try w.writeAll(name);
    try w.writeInt(u64, payload.len, .big);
    try w.writeAll(payload);
    try w.writeInt(u32, Crc32c.hash(w.buffer[start..w.end]), .big);
}

test "reader: an unknown sized chunk between known ones is skipped by its size" {
    var buf: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    var writer = Writer{ .writer = &w };
    try writer.writeMagic();
    try writer.writeChunk(fixture_chunks[0]);
    try writeFramed(&w, "XTRA", "a future chunk, EVN2 lookalike");
    try writeFramed(&w, "ZERO", "");
    try writer.writeChunk(fixture_chunks[2]);
    try writer.writeChunk(.{ .eof = {} });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const read = try readBack(w.buffered(), arena.allocator());
    try std.testing.expectEqual(3, read.len);
    try expectChunkEql(fixture_chunks[0], read[0]);
    try expectChunkEql(fixture_chunks[2], read[1]);
    try std.testing.expect(read[2] == .eof);
}

test "reader: a skipped unknown chunk still has its CRC and size checked" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [128]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try w.writeAll("KWEV");
    try writeFramed(&w, "XTRA", "payload");
    const good = w.buffered();

    var bad_crc: [128]u8 = undefined;
    @memcpy(bad_crc[0..good.len], good);
    bad_crc[4 + 12] ^= 0x01;
    try std.testing.expectError(error.CRCMismatch, readBack(bad_crc[0..good.len], arena.allocator()));

    // A size running past the end of the file (an unknown terminal chunk
    // read as if it were sized ends up here or at a CRC mismatch).
    try std.testing.expectError(error.EndOfStream, readBack(good[0 .. good.len - 1], arena.allocator()));
}

test "reader: an unknown terminal chunk is an error, not skipped or guessed at" {
    // A future streamed chunk read as if it were sized: its version and salt
    // become a size far past the end of the file.
    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    var writer = Writer{ .writer = &w };
    try writer.writeMagic();
    try writer.writeChunk(fixture_chunks[0]);
    try w.writeAll("SEV9\x00\x01");
    try w.writeAll(&testSalt(1));
    try writer.writeStreamRecord(testSalt(1), test_records[0]);
    try writer.writeStreamEndMarker(testSalt(1));

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.EndOfStream, readBack(w.buffered(), arena.allocator()));
}

test "reader: SEVT and SEV2 chunks may follow each other" {
    var buf: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    var writer = Writer{ .writer = &w };
    const chunks = [_]kwev.ChunkData{
        .{ .streamed_event = .{ .salt = testSalt(1), .records = test_records[0..1] } },
        .{ .streamed_event = .{ .salt = testSalt(3), .records = test_records[1..] } },
        .{ .streamed_event = .{ .salt = testSalt(5), .records = &test_records } },
    };
    try writer.writeMagic();
    try old_format.writeChunk(&w, chunks[0]);
    try writer.writeChunk(chunks[1]);
    try old_format.writeChunk(&w, chunks[2]);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const read = try readBack(w.buffered(), arena.allocator());
    try std.testing.expectEqual(chunks.len, read.len);
    for (chunks, read) |e, a| try expectChunkEql(e, a);
}
