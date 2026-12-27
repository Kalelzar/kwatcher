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

//! A `Reader` that works on any `std.Io.Reader` (a file read through a small
//! buffer) instead of needing the whole file in memory. It yields the same
//! chunks as `Reader`, one at a time through `next`, with the same SEV2/SEVT
//! recovery rules.
//!
//! Differences from `Reader`:
//! - Every returned slice is copied into the caller's allocator; `Reader`
//!   returns slices into its input buffer. A caller can free per chunk (an
//!   arena reset between `next` calls).
//! - A framed chunk's CRC is checked before its payload is parsed. On a
//!   corrupted payload that can make the error `CRCMismatch` where `Reader`
//!   reports `FileCorrupt`/`EndOfStream`. A payload
//!   whose CRC is valid but whose fields disagree with its size is
//!   `FileCorrupt`. Valid and truncated files read back identically.
//! - `skip_events` drops event payloads (EVN2/EMT2/EDA2 contents, ECPT
//!   envelopes, EVNC compressed data, SEV2 records, and their old forms)
//!   while still checking their CRCs and format versions, for
//!   definition-only loads that should not pay for the events.
//!
//! The payload parsers are `Reader`'s own, run over the chunk's payload.

const std = @import("std");
const metac = @import("kw-core").meta;
/// CRC-32C; std picks the SSE4.2 instruction when the target has it.
const Crc32c = std.hash.crc.@"CRC-32/ISCSI";
const kwev = @import("structure.zig");
const Reader = @import("reader.zig").Reader;

pub const StreamingReader = struct {
    reader: *std.Io.Reader,
    /// Bytes consumed from `reader`. EOF! is checked against it, so set it
    /// when the stream does not start at offset 0.
    pos: u64 = 0,
    /// Return event chunks with their payloads emptied (see the file docs).
    skip_events: bool = false,
    state: State = .start,

    pub const Error = std.Io.Reader.Error || error{
        NotKWEV,
        CRCMismatch,
        FileCorrupt,
        UnsupportedFormatVersion,
        OutOfMemory,
    };

    const State = enum { start, chunks, after_sealed_sevt, done };

    /// What `skip_events` returns for an ECPT chunk: the envelope dropped
    /// whole (its CRC still checked).
    pub const skipped_ecpt = kwev.Ecpt{
        .key_id = @splat(0),
        .nonce = @splat(0),
        .encrypted_data = &.{},
        .auth_tag = @splat(0),
    };

    /// Largest body a valid SEVT record can have (6-byte header + two
    /// u16-sized fields); anything bigger cannot parse and tears the chunk.
    /// SEV2's u32 lengths leave no such bound below the u32 size field.
    const max_narrow_record_body = 6 + 2 * @as(u64, std.math.maxInt(u16));

    fn read(self: *StreamingReader, buf: []u8) Error!void {
        try self.reader.readSliceAll(buf);
        self.pos += buf.len;
    }

    fn readInt(self: *StreamingReader, comptime T: type) Error!T {
        var buf: [@sizeOf(T)]u8 = undefined;
        try self.read(&buf);
        return std.mem.readInt(T, &buf, .big);
    }

    /// Read `n` bytes into a new allocation. It grows as data arrives, so a
    /// corrupt size on a short stream fails with EndOfStream instead of
    /// allocating the claimed size up front.
    fn readOwned(self: *StreamingReader, allocator: std.mem.Allocator, n: u64) Error![]u8 {
        var list = std.ArrayList(u8).empty;
        errdefer list.deinit(allocator);
        var remaining = n;
        while (remaining > 0) {
            const step: usize = @intCast(@min(remaining, @max(list.items.len, 1 << 20)));
            try list.ensureTotalCapacityPrecise(allocator, list.items.len + step);
            const dst = list.unusedCapacitySlice()[0..step];
            try self.read(dst);
            list.items.len += step;
            remaining -= step;
        }
        return list.toOwnedSlice(allocator);
    }

    /// Consume `n` bytes, feeding them to `crc` without keeping them.
    fn discardHashed(self: *StreamingReader, crc: *Crc32c, n: u64) Error!void {
        var buf: [4096]u8 = undefined;
        var remaining = n;
        while (remaining > 0) {
            const step: usize = @intCast(@min(remaining, buf.len));
            try self.read(buf[0..step]);
            crc.update(buf[0..step]);
            remaining -= step;
        }
    }

    pub fn readMagic(self: *StreamingReader) Error!void {
        var buf: [4]u8 = undefined;
        try self.read(&buf);
        if (!std.mem.eql(u8, &buf, "KWEV")) {
            std.log.warn("Expected: KWEV, found: {s}", .{buf});
            return error.NotKWEV;
        }
    }

    /// The next chunk, or null once the file ends: after EOF!, after a torn
    /// SEV2/SEVT chunk, or when no further SEV2/SEVT chunk follows a sealed
    /// one. Reads the magic on the first call. Chunks of unknown type are
    /// skipped (KWEV §11.2), never returned.
    pub fn next(self: *StreamingReader, allocator: std.mem.Allocator) Error!?kwev.ChunkData {
        var chunk: kwev.ChunkData = undefined;
        switch (self.state) {
            .done => return null,
            .start => {
                try self.readMagic();
                self.state = .chunks;
                while (!try self.readChunk(&chunk, allocator)) {}
            },
            .chunks => while (!try self.readChunk(&chunk, allocator)) {},
            .after_sealed_sevt => {
                // Only another SEV2/SEVT chunk may follow. A different known
                // chunk is corruption; anything else (a short or non-chunk
                // tail, e.g. a zero-filled mapping a crashed writer never
                // truncated) ends the file.
                var name: [4]u8 = undefined;
                const n = try self.reader.readSliceShort(&name);
                self.pos += n;
                if (n < 4) {
                    self.state = .done;
                    return null;
                }
                const t = kwev.ChunkTypes.get(&name) orelse {
                    self.state = .done;
                    return null;
                };
                if (t.type != .streamed_event) return error.FileCorrupt;
                try self.readStreamedEvent(&chunk, allocator, t.wide);
            },
        }
        switch (std.meta.activeTag(chunk)) {
            .eof => self.state = .done,
            .streamed_event => self.state = if (chunk.streamed_event.sealed) .after_sealed_sevt else .done,
            else => {},
        }
        return chunk;
    }

    /// Every chunk, as `Reader.readAll` returns them.
    pub fn readAll(self: *StreamingReader, allocator: std.mem.Allocator) Error![]const kwev.ChunkData {
        var list = std.ArrayList(kwev.ChunkData).empty;
        errdefer list.deinit(allocator);
        while (try self.next(allocator)) |c| try list.append(allocator, c);
        return list.toOwnedSlice(allocator);
    }

    /// One chunk, name included. Does not enforce chunk ordering; `next`
    /// does. Returns false, leaving `chunk` alone, when the chunk's type is
    /// unknown: it is skipped by its size field, its CRC still checked.
    pub fn readChunk(self: *StreamingReader, chunk: *kwev.ChunkData, allocator: std.mem.Allocator) Error!bool {
        var name: [4]u8 = undefined;
        try self.read(&name);
        const named = kwev.ChunkTypes.get(&name);
        if (named) |n| {
            if (n.type == .streamed_event) {
                try self.readStreamedEvent(chunk, allocator, n.wide);
                return true;
            }
        }

        var size_be: [8]u8 = undefined;
        try self.read(&size_be);
        const size = std.mem.readInt(u64, &size_be, .big);

        var crc = Crc32c.init();
        crc.update(&name);
        crc.update(&size_be);

        const n = named orelse {
            std.log.warn("Skipping unknown chunk {s} ({d} bytes)", .{ name, size });
            try self.discardHashed(&crc, size);
            try self.checkCrc(crc);
            return false;
        };

        if (n.type == .eof) {
            const eof_crc = try self.readInt(u32);
            if (eof_crc != 0xAAAAAAAA) {
                std.log.warn("EOF! chunk has bad CRC: {d}", .{eof_crc});
                return error.CRCMismatch;
            }
            if (size != self.pos) return error.FileCorrupt;
            chunk.* = .{ .eof = {} };
            return true;
        }

        const skip = self.skip_events and switch (n.type) {
            .event, .event_meta, .event_payloads, .ecpt, .evnc => true,
            else => false,
        };
        if (skip) {
            switch (n.type) {
                .ecpt => {
                    // Nothing of the envelope is kept.
                    try self.discardHashed(&crc, size);
                    try self.checkCrc(crc);
                    if (size < kwev.Ecpt.envelope_len) return error.FileCorrupt;
                    chunk.* = .{ .ecpt = skipped_ecpt };
                    return true;
                },
                .event, .event_meta, .event_payloads => {
                    // The payload is dropped, but a wide chunk's format
                    // version is still checked, after the CRC, as a full
                    // read would.
                    var version: [2]u8 = undefined;
                    const head: usize = if (n.wide) @intCast(@min(size, 2)) else 0;
                    try self.read(version[0..head]);
                    crc.update(version[0..head]);
                    try self.discardHashed(&crc, size - head);
                    try self.checkCrc(crc);
                    if (n.wide) {
                        if (head < 2) return error.FileCorrupt;
                        try Reader.checkFormatVersion(&name, std.mem.readInt(u16, &version, .big));
                    }
                    chunk.* = switch (n.type) {
                        .event => .{ .event = .{ .events = &.{} } },
                        .event_meta => .{ .event_meta = .{ .events = &.{} } },
                        .event_payloads => .{ .event_payloads = .{ .payloads = &.{} } },
                        else => unreachable,
                    };
                    return true;
                },
                .evnc => {
                    const envelope = 13;
                    if (size < envelope) return error.FileCorrupt;
                    var env: [envelope]u8 = undefined;
                    try self.read(&env);
                    crc.update(&env);
                    try self.discardHashed(&crc, size - envelope);
                    chunk.* = .{ .evnc = .{
                        .compression = std.enums.fromInt(kwev.CompressionType, env[0]) orelse
                            return error.FileCorrupt,
                        .dictionary_id = std.mem.readInt(u16, env[1..3], .big),
                        .dictionary_version = std.mem.readInt(u16, env[3..5], .big),
                        .uncompressed_size = std.mem.readInt(u64, env[5..13], .big),
                        .compressed_data = &.{},
                    } };
                },
                else => unreachable,
            }
            try self.checkCrc(crc);
            return true;
        }

        const payload = try self.readOwned(allocator, size);
        crc.update(payload);
        try self.checkCrc(crc);
        try parsePayload(n, payload, chunk, allocator);
        return true;
    }

    fn checkCrc(self: *StreamingReader, crc: Crc32c) Error!void {
        const expected = try self.readInt(u32);
        const actual = crc.final();
        if (expected != actual) {
            std.log.warn("BAD CRC: {d:04}, expected {d:04}", .{ actual, expected });
            return error.CRCMismatch;
        }
    }

    /// Run `Reader`'s payload parser over a CRC-checked payload. The parsed
    /// fields must account for exactly the payload.
    fn parsePayload(
        named: kwev.NamedChunk,
        payload: []const u8,
        chunk: *kwev.ChunkData,
        allocator: std.mem.Allocator,
    ) Error!void {
        var fixed = std.Io.Reader.fixed(payload);
        var r = Reader{ .reader = &fixed };
        const parsed = switch (named.type) {
            .header_a => r.readHeaderA(chunk),
            .drivers => r.readDrivers(chunk, allocator),
            .event => r.readEvents(chunk, allocator, named.wide),
            .event_meta => r.readEventMeta(chunk, allocator, named.wide),
            .event_payloads => r.readEventPayloads(chunk, allocator, named.wide),
            .event_type => r.readEventTypes(chunk, allocator),
            .route_op_hash => r.readRouteOpHashes(chunk, allocator),
            .dict => r.readDict(chunk),
            .crpt => r.readCrpt(chunk),
            .link => r.readLink(chunk),
            .evnc => r.readEvnc(chunk, payload.len),
            .ecpt => r.readEcpt(chunk, payload.len),
            .streamed_event, .eof => unreachable,
        };
        parsed catch |e| return switch (e) {
            error.EndOfStream => error.FileCorrupt,
            else => |other| other,
        };
        if (fixed.seek != payload.len) return error.FileCorrupt;
    }

    /// A SEV2 (`wide`) or SEVT chunk whose name was already consumed. Same
    /// recovery as `Reader.readStreamedEvent`: valid records are kept, and
    /// the chunk is sealed only if a valid end marker follows them.
    pub fn readStreamedEvent(self: *StreamingReader, chunk: *kwev.ChunkData, allocator: std.mem.Allocator, wide: bool) Error!void {
        const name: []const u8 = if (wide) "SEV2" else "SEVT";
        if (wide) try Reader.checkFormatVersion(name, try self.readInt(u16));
        var salt: [32]u8 = undefined;
        try self.read(&salt);
        if (std.mem.allEqual(u8, &salt, 0)) {
            std.log.warn("{s} chunk has an all-zero salt", .{name});
            return error.FileCorrupt;
        }

        const head_len = kwev.StreamedEvent.recordHeaderLen(wide);
        var records = std.ArrayList(kwev.Event.EventData).empty;
        errdefer records.deinit(allocator);
        var sealed = false;
        var kept: usize = 0;

        walk: while (true) {
            const size = self.readInt(u32) catch |e| switch (e) {
                error.EndOfStream => break :walk, // torn
                else => return e,
            };
            if (size == 0) {
                var marker: [40]u8 = undefined;
                self.read(&marker) catch |e| switch (e) {
                    error.EndOfStream => break :walk, // torn
                    else => return e,
                };
                var crc = Crc32c.init();
                crc.update(&[_]u8{ 0, 0, 0, 0 });
                crc.update(marker[0..36]);
                sealed = std.mem.eql(u8, marker[0..32], &salt) and
                    std.mem.eql(u8, marker[32..36], name) and
                    crc.final() == std.mem.readInt(u32, marker[36..40], .big);
                break :walk;
            }
            // A body that cannot be one event can never parse: torn.
            if (size < head_len or (!wide and size > max_narrow_record_body)) break :walk;

            var crc = Crc32c.init();
            crc.update(&salt);
            var size_be: [4]u8 = undefined;
            std.mem.writeInt(u32, &size_be, size, .big);
            crc.update(&size_be);

            if (self.skip_events) {
                var head: [10]u8 = undefined;
                self.read(head[0..head_len]) catch |e| switch (e) {
                    error.EndOfStream => break :walk,
                    else => return e,
                };
                crc.update(head[0..head_len]);
                self.discardHashed(&crc, size - head_len) catch |e| switch (e) {
                    error.EndOfStream => break :walk,
                    else => return e,
                };
                const rcrc = self.readInt(u32) catch |e| switch (e) {
                    error.EndOfStream => break :walk,
                    else => return e,
                };
                if (crc.final() != rcrc) break :walk;
                const dl: u64 = if (wide) std.mem.readInt(u32, head[2..6], .big) else std.mem.readInt(u16, head[2..4], .big);
                const pl: u64 = if (wide) std.mem.readInt(u32, head[6..10], .big) else std.mem.readInt(u16, head[4..6], .big);
                if (head_len + dl + pl != size) break :walk;
                kept += 1;
                continue;
            }

            // Grows as the bytes arrive: a torn record's size can claim up
            // to 4 GiB.
            const body = self.readOwned(allocator, size) catch |e| switch (e) {
                error.EndOfStream => break :walk,
                else => return e,
            };
            var keep = false;
            defer if (!keep) allocator.free(body);
            const rcrc = self.readInt(u32) catch |e| switch (e) {
                error.EndOfStream => break :walk,
                else => return e,
            };
            crc.update(body);
            if (crc.final() != rcrc) break :walk;
            const record = kwev.StreamedEvent.parseRecord(body, wide) catch break :walk;
            try records.append(allocator, record);
            keep = true;
        }

        if (!sealed) {
            std.log.warn(
                "{s} chunk is torn; keeping {d} valid records",
                .{ name, records.items.len + kept },
            );
        }

        chunk.* = .{ .streamed_event = .{
            .salt = salt,
            .records = try records.toOwnedSlice(allocator),
            .sealed = sealed,
        } };
    }
};

comptime {
    metac.refAllDeclsRecursive(@This());
}
