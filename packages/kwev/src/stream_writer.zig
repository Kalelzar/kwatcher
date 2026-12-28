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

//! A `Writer` that works on any `std.Io.Writer` (a buffered file, a socket)
//! instead of needing the whole output in one fixed buffer. It produces the
//! same bytes as `Writer`: chunk sizes are computed before the payload is
//! written, and CRCs are taken as the bytes stream past. The payload
//! encoders are `Writer`'s own, so the payload layout cannot drift.
//!
//! `Writer` stays the recorder's choice (mmap, patch-in-place); this one is
//! for tooling whose output does not fit in memory.

const std = @import("std");
const metac = @import("kw-core").meta;
/// CRC-32C; std picks the SSE4.2 instruction when the target has it.
const Crc32c = std.hash.crc.@"CRC-32/ISCSI";
const kwev = @import("structure.zig");
const Writer = @import("writer.zig").Writer;

pub const StreamingWriter = struct {
    writer: *std.Io.Writer,
    /// Bytes written through this writer. EOF! stores it as the absolute
    /// end-of-file offset, so set it when appending to existing content.
    pos: u64 = 0,

    pub const Error = std.Io.Writer.Error || Writer.FieldError;

    /// CRC plus a byte count, so payload sizes can be checked against what
    /// was actually written.
    const Tally = struct {
        crc: Crc32c,
        len: u64 = 0,

        pub fn update(self: *Tally, bytes: []const u8) void {
            self.crc.update(bytes);
            self.len += bytes.len;
        }
    };
    const Hashed = std.Io.Writer.Hashed(Tally);

    fn hashed(self: *StreamingWriter) Hashed {
        return Hashed.initHasher(self.writer, .{ .crc = Crc32c.init() }, &.{});
    }

    fn put(self: *StreamingWriter, bytes: []const u8) std.Io.Writer.Error!void {
        try self.writer.writeAll(bytes);
        self.pos += bytes.len;
    }

    pub fn writeMagic(self: *StreamingWriter) Error!void {
        try self.put("KWEV");
    }

    /// Same contract as `Writer.writeAll`: magic, the chunks, and a trailing
    /// EOF! unless the file ends in SEV2 chunks. Returns the end offset.
    /// Does not flush.
    pub fn writeAll(self: *StreamingWriter, chunks: []const kwev.ChunkData) Error!u64 {
        try self.writeMagic();
        var streaming = false;
        for (chunks) |chunk| {
            const tag = std.meta.activeTag(chunk);
            std.debug.assert(tag != .eof);
            if (streaming) std.debug.assert(tag == .streamed_event);
            if (tag == .streamed_event) streaming = true;
            try self.writeChunk(chunk);
        }
        if (!streaming) try self.writeChunk(.{ .eof = {} });
        return self.pos;
    }

    pub fn writeChunk(self: *StreamingWriter, chunk: kwev.ChunkData) Error!void {
        switch (chunk) {
            .streamed_event => |s| return self.writeStreamedEvent(s),
            .eof => {
                // Size field = absolute offset just past this 16-byte chunk.
                var buf: [16]u8 = undefined;
                buf[0..4].* = "EOF!".*;
                std.mem.writeInt(u64, buf[4..12], self.pos + 16, .big);
                std.mem.writeInt(u32, buf[12..16], 0xAAAAAAAA, .big);
                return self.put(&buf);
            },
            else => {},
        }

        const size = payloadSize(chunk);
        var h = self.hashed();
        var head: [12]u8 = undefined;
        head[0..4].* = kwev.ChunkNames.get(std.meta.activeTag(chunk))[0..4].*;
        std.mem.writeInt(u64, head[4..12], size, .big);
        try h.writer.writeAll(&head);

        var payload = Writer{ .writer = &h.writer };
        switch (chunk) {
            .header_a => |a| try payload.writeHeaderA(a),
            .drivers => |d| try payload.writeDrivers(d),
            .event_type => |e| try payload.writeEventTypes(e),
            .route_op_hash => |r| try payload.writeRouteOpHashes(r),
            .dict => |d| try payload.writeDict(d),
            .crpt => |c| try payload.writeCrpt(c),
            .link => |l| try payload.writeLink(l),
            .event => |e| try payload.writeEvent(e),
            .event_meta => |e| try payload.writeEventMeta(e),
            .event_payloads => |e| try payload.writeEventPayloads(e),
            .evnc => |e| try payload.writeEvnc(e),
            .ecpt => |e| try payload.writeEcpt(e),
            .streamed_event, .eof => unreachable,
        }
        std.debug.assert(h.hasher.len == 12 + size);

        var crc: [4]u8 = undefined;
        std.mem.writeInt(u32, &crc, h.hasher.crc.final(), .big);
        try self.writer.writeAll(&crc);
        self.pos += 12 + size + 4;
    }

    pub fn writeStreamedEvent(self: *StreamingWriter, s: kwev.StreamedEvent) Error!void {
        std.debug.assert(!std.mem.allEqual(u8, &s.salt, 0));
        var head: [4 + 2 + 32]u8 = undefined;
        head[0..4].* = Writer.stream_name[0..4].*;
        std.mem.writeInt(u16, head[4..6], kwev.wide_format_version, .big);
        head[6..38].* = s.salt;
        try self.put(&head);
        for (s.records) |record| try self.writeStreamRecord(s.salt, record);
        try self.writeStreamEndMarker(s.salt);
    }

    pub fn writeStreamRecord(self: *StreamingWriter, salt: [32]u8, record: kwev.Event.EventData) Error!void {
        const header = try Writer.streamRecordHeader(record);
        var crc = Crc32c.init();
        crc.update(&salt);
        crc.update(&header);
        crc.update(record.data);
        crc.update(record.properties);
        var tail: [4]u8 = undefined;
        std.mem.writeInt(u32, &tail, crc.final(), .big);
        try self.put(&header);
        try self.put(record.data);
        try self.put(record.properties);
        try self.put(&tail);
    }

    pub fn writeStreamEndMarker(self: *StreamingWriter, salt: [32]u8) Error!void {
        var marker: [44]u8 = undefined;
        @memset(marker[0..4], 0);
        marker[4..36].* = salt;
        marker[36..40].* = Writer.stream_name[0..4].*;
        std.mem.writeInt(u32, marker[40..44], Crc32c.hash(marker[0..40]), .big);
        try self.put(&marker);
    }

    /// Payload bytes `Writer` emits for a framed chunk (everything between
    /// the size field and the CRC).
    pub fn payloadSize(chunk: kwev.ChunkData) u64 {
        var n: u64 = 0;
        switch (chunk) {
            .header_a => |a| n = 14 + a.client_name.len,
            .drivers => |d| {
                n = 2;
                for (d.drivers) |drv| n += 6 + drv.name.len + drv.type.len;
            },
            .event_type => |e| {
                n = 4;
                for (e.mappings) |m| n += 4 + m.identifier.len;
            },
            .route_op_hash => |r| {
                n = 4;
                for (r.mappings) |m| n += 6 + m.identifier.len;
            },
            .dict => |d| n = 9 + d.dictionary.len,
            .crpt => n = 17,
            .link => |l| n = switch (l) {
                .rel, .abs, .http => |s| 4 + s.len,
                .jump => 14,
            },
            // Wide event chunks: u16 format version + u32 count.
            .event => |e| {
                n = 6;
                for (e.events) |ev| n += 10 + ev.data.len + ev.properties.len;
            },
            .event_meta => |e| {
                n = 6;
                for (e.events) |ev| n += 6 + ev.properties.len;
            },
            .event_payloads => |e| {
                n = 6;
                for (e.payloads) |p| n += 4 + p.data.len;
            },
            .evnc => |e| n = 13 + e.compressed_data.len,
            .ecpt => |e| n = kwev.Ecpt.envelope_len + e.encrypted_data.len,
            .streamed_event, .eof => unreachable,
        }
        return n;
    }

    /// Bytes `writeChunk` emits for this chunk.
    pub fn encodedLen(chunk: kwev.ChunkData) u64 {
        return switch (chunk) {
            .eof => 16,
            .streamed_event => |s| blk: {
                // Name, format version, salt, end marker.
                var n: u64 = 4 + 2 + 32 + 44;
                for (s.records) |r| n += 4 + 10 + r.data.len + r.properties.len + 4;
                break :blk n;
            },
            else => 16 + payloadSize(chunk),
        };
    }
};

comptime {
    metac.refAllDeclsRecursive(@This());
}
