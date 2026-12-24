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

pub const ChunkType = enum {
    header_a,
    drivers,
    event_type,
    route_op_hash,
    dict,
    crpt,
    link,
    event,
    event_meta,
    event_payloads,
    ecpt,
    evnc,
    streamed_event,
    eof,
};

/// The format version a wide event chunk (EVN2, EMT2, EDA2, SEV2) opens
/// with. Readers refuse any other: a later layout change to one of these
/// chunks bumps its version.
pub const wide_format_version: u16 = 1;

pub const CompressionType = enum(u8) {
    none = 0,
    zstd = 1,
    xz = 2,
    lz4 = 3,
};

pub const DictAlgorithm = enum(u8) {
    zstd = 0,
    lz4 = 1,
};

/// A pre-trained compression dictionary (definition chunk). Referenced by
/// EVNC chunks via (id, version); version 0 in a reference means "latest".
pub const Dict = struct {
    id: u16,
    version: u16,
    algorithm: DictAlgorithm,
    dictionary: []const u8,
};

/// How the payloads under a key are encrypted.
pub const CryptAlgorithm = enum(u8) {
    aes256_gcm = 0,
    chacha20_poly1305 = 1,
};

/// A key that ECPT chunks of this file use, and its algorithm (definition
/// chunk, one per key). The key itself is never in a file.
pub const Crpt = struct {
    key_id: [16]u8,
    algorithm: CryptAlgorithm,
};

/// Compressed event chunks for archival storage. The compressed data, when
/// decompressed, is a stream of framed event chunks (EVN2, EMT2, EDA2, ECPT,
/// or the old EVNT, EMTA, EDAT) — see compress.expandEvnc; the bytes are
/// kept raw here.
pub const Evnc = struct {
    compression: CompressionType,
    dictionary_id: u16,
    dictionary_version: u16,
    uncompressed_size: u64,
    compressed_data: []const u8,
};

pub const LinkType = enum {
    rel,
    abs,
    http,
    jump,
};

pub const Link = union(LinkType) {
    rel: []const u8,
    abs: []const u8,
    http: []const u8,
    jump: struct {
        offset: u64,
        name: [4]u8,
    },
};

pub const HeaderA = struct {
    version: u16,
    min_version: u16,
    conf_by: [4]u8,
    client_name: []const u8,
    client_version: u16,
    min_client_version: u16,
};

pub const Drivers = struct {
    drivers: []const Driver,

    pub const Driver = struct {
        name: []const u8,
        type: []const u8,
    };
};

pub const EventType = struct {
    driver_id: u16,
    mappings: []const Mapping,

    pub const Mapping = struct {
        value: u16,
        identifier: []const u8,
    };
};

/// Maps a driver's route operation hashes (FNV-1a-32 of the route id, as
/// carried in correlation ids) back to the route id strings. ETYP's sibling.
pub const RouteOpHash = struct {
    driver_id: u16,
    mappings: []const Mapping,

    pub const Mapping = struct {
        hash: u32,
        identifier: []const u8,
    };
};

/// Events with data and properties: an EVN2 chunk (EVNT in old files).
pub const Event = struct {
    events: []const EventData,

    pub const EventData = struct {
        event_id: u16,
        data: []const u8,
        properties: []const u8,
    };
};

/// Event properties without payloads: an EMT2 chunk (EMTA in old files). A
/// following EDA2 chunk carries the payloads, the nth for the nth event.
pub const EventMeta = struct {
    events: []const MetadataEvent,

    pub const MetadataEvent = struct {
        event_id: u16,
        properties: []const u8,
    };
};

/// Event payloads paired with the preceding EMT2 chunk: an EDA2 chunk (EDAT
/// in old files).
pub const EventPayloads = struct {
    payloads: []const Payload,

    pub const Payload = struct {
        data: []const u8,
    };
};

/// Encrypted payloads (ECPT): the payload chunk (EDA2, or EDAT in old files)
/// paired with the preceding EMT2, encrypted whole. `crypt.zig` seals and
/// opens it; everything else carries the envelope as it is.
pub const Ecpt = struct {
    key_id: [16]u8,
    nonce: [12]u8,
    encrypted_data: []const u8,
    auth_tag: [16]u8,

    /// Payload bytes around the encrypted data: key id, nonce, u64 data
    /// length, auth tag.
    pub const envelope_len = 16 + 12 + 8 + 16;
};

/// What a batch of records holds as each record's data.
pub const Payloads = enum {
    /// The payloads (EVN2, SEV2, or an EMT2 paired with an EDA2).
    present,
    /// None: an EMT2 that no EDA2 or ECPT follows (recorded without
    /// payloads). Every record's data is empty.
    absent,
    /// An ECPT envelope holds them; the records' data is empty.
    encrypted,
};

/// Records made from an EMT2 chunk and the chunk paired with it.
pub const PairedBatch = struct {
    records: []const Event.EventData,
    payloads: Payloads,
    /// The two chunks as they were read, when `payloads` is `.encrypted`:
    /// the envelope is bound to its EMT2, so they only move together.
    sealed: ?SealedPair = null,
};

/// An EMT2 and the ECPT holding its payloads.
pub const SealedPair = struct {
    meta: EventMeta,
    ecpt: Ecpt,
};

/// Pairs each EMT2 (EMTA) chunk with the EDA2 (EDAT) or ECPT chunk right
/// after it (KWEV §4.16.6). Feed it every chunk of one sequence, in order —
/// a file's top level, or the inside of one EVNC (a pair never crosses an
/// EVNC boundary) — then null at the end of the sequence.
pub const Pairing = struct {
    /// An EMT2 waiting to see what follows it.
    pending: ?EventMeta = null,

    pub const Error = error{ OutOfMemory, UnpairedPayloads, PayloadCountMismatch };

    /// The batch to take before handling `chunk` itself: the pending EMT2
    /// alone (`.absent`) when `chunk` does not pair with it, or the EMT2
    /// paired with `chunk` when that is an EDA2 (`.present`) or an ECPT
    /// (`.encrypted`). EMT2, EDA2 and ECPT chunks are handled here in full;
    /// the caller handles any other chunk after taking the returned batch.
    /// An EDA2 or ECPT with no EMT2 right before it is
    /// error.UnpairedPayloads, an EDA2 holding a different number of
    /// payloads than its EMT2 has events error.PayloadCountMismatch.
    ///
    /// The records array comes from `allocator`; its slices point into the
    /// chunks, so a pending EMT2's memory must outlive the next `feed`.
    pub fn feed(self: *Pairing, allocator: std.mem.Allocator, chunk: ?ChunkData) Error!?PairedBatch {
        const c = chunk orelse return self.flush(allocator);
        switch (c) {
            .event_meta => |m| {
                const out = try self.flush(allocator);
                self.pending = m;
                return out;
            },
            .event_payloads => |p| {
                const m = self.pending orelse return error.UnpairedPayloads;
                if (p.payloads.len != m.events.len) return error.PayloadCountMismatch;
                self.pending = null;
                const records = try allocator.alloc(Event.EventData, m.events.len);
                for (records, m.events, p.payloads) |*r, e, d| r.* = .{
                    .event_id = e.event_id,
                    .data = d.data,
                    .properties = e.properties,
                };
                return .{ .records = records, .payloads = .present };
            },
            .ecpt => |e| {
                const m = self.pending orelse return error.UnpairedPayloads;
                self.pending = null;
                var batch = try withoutData(allocator, m, .encrypted);
                batch.sealed = .{ .meta = m, .ecpt = e };
                return batch;
            },
            else => return self.flush(allocator),
        }
    }

    fn flush(self: *Pairing, allocator: std.mem.Allocator) Error!?PairedBatch {
        const m = self.pending orelse return null;
        self.pending = null;
        return try withoutData(allocator, m, .absent);
    }

    fn withoutData(allocator: std.mem.Allocator, m: EventMeta, payloads: Payloads) Error!PairedBatch {
        const records = try allocator.alloc(Event.EventData, m.events.len);
        for (records, m.events) |*r, e| r.* = .{
            .event_id = e.event_id,
            .data = "",
            .properties = e.properties,
        };
        return .{ .records = records, .payloads = payloads };
    }
};

/// A terminal chunk written by rolling recorders: SEV2 (SEVT in old files).
/// It diverges from the regular chunk framing: no size field and no
/// trailing chunk CRC. Instead it carries a per-chunk random salt,
/// self-delimiting records (each with its own CRC over salt || size ||
/// body), and a 44-byte end marker. Mutually exclusive with EOF!; only
/// further SEV2/SEVT chunks may follow it.
pub const StreamedEvent = struct {
    salt: [32]u8,
    records: []const Event.EventData,
    /// False when the chunk was torn: `records` holds only the valid prefix
    /// and all bytes beyond it are untrusted.
    sealed: bool = true,

    /// Bytes before a record body's data: u16 event id and the two lengths
    /// (u32 each in SEV2, u16 each in SEVT).
    pub fn recordHeaderLen(wide: bool) usize {
        return if (wide) 10 else 6;
    }

    /// A record body is one event on the wire: in SEV2 an EVN2 event (u16
    /// event id, u32 data length, u32 properties length, data, properties);
    /// in SEVT an EVNT event, whose lengths are u16.
    pub fn parseRecord(body: []const u8, wide: bool) error{Malformed}!Event.EventData {
        const head = recordHeaderLen(wide);
        if (body.len < head) return error.Malformed;
        const event_id = std.mem.readInt(u16, body[0..2], .big);
        const data_len: u64 = if (wide)
            std.mem.readInt(u32, body[2..6], .big)
        else
            std.mem.readInt(u16, body[2..4], .big);
        const prop_len: u64 = if (wide)
            std.mem.readInt(u32, body[6..10], .big)
        else
            std.mem.readInt(u16, body[4..6], .big);
        if (body.len != head + data_len + prop_len) return error.Malformed;
        const data_end = head + @as(usize, @intCast(data_len));
        return .{
            .event_id = event_id,
            .data = body[head..data_end],
            .properties = body[data_end..],
        };
    }
};

pub const ChunkData = union(ChunkType) {
    header_a: HeaderA,
    drivers: Drivers,
    event_type: EventType,
    route_op_hash: RouteOpHash,
    dict: Dict,
    crpt: Crpt,
    link: Link,
    event: Event,
    event_meta: EventMeta,
    event_payloads: EventPayloads,
    ecpt: Ecpt,
    evnc: Evnc,
    streamed_event: StreamedEvent,
    eof: void,
};

/// The name writers give each chunk type. Event chunks are always written
/// in their wide form.
pub const ChunkNames = std.EnumArray(ChunkType, []const u8).init(.{
    .header_a = "HDRA",
    .drivers = "DRVS",
    .event_type = "ETYP",
    .route_op_hash = "ROPH",
    .dict = "DICT",
    .crpt = "CRPT",
    .link = "LINK",
    .event = "EVN2",
    .event_meta = "EMT2",
    .event_payloads = "EDA2",
    .ecpt = "ECPT",
    .evnc = "EVNC",
    .streamed_event = "SEV2",
    .eof = "EOF!",
});

/// What a chunk name read from a file means.
pub const NamedChunk = struct {
    type: ChunkType,
    /// The wide form of an event chunk (EVN2, EMT2, EDA2, SEV2): it opens
    /// with a u16 format version and its counts and lengths are u32. Old
    /// files carry the narrow forms (EVNT, EMTA, EDAT, SEVT), whose counts
    /// and lengths are u16.
    wide: bool = false,
};

/// Every chunk name readers know: both forms of each event chunk.
pub const ChunkTypes = std.StaticStringMap(NamedChunk).initComptime(&.{
    .{ "HDRA", NamedChunk{ .type = .header_a } },
    .{ "DRVS", NamedChunk{ .type = .drivers } },
    .{ "ETYP", NamedChunk{ .type = .event_type } },
    .{ "ROPH", NamedChunk{ .type = .route_op_hash } },
    .{ "DICT", NamedChunk{ .type = .dict } },
    .{ "CRPT", NamedChunk{ .type = .crpt } },
    .{ "LINK", NamedChunk{ .type = .link } },
    .{ "EVNT", NamedChunk{ .type = .event } },
    .{ "EVN2", NamedChunk{ .type = .event, .wide = true } },
    .{ "EMTA", NamedChunk{ .type = .event_meta } },
    .{ "EMT2", NamedChunk{ .type = .event_meta, .wide = true } },
    .{ "EDAT", NamedChunk{ .type = .event_payloads } },
    .{ "EDA2", NamedChunk{ .type = .event_payloads, .wide = true } },
    .{ "ECPT", NamedChunk{ .type = .ecpt } },
    .{ "EVNC", NamedChunk{ .type = .evnc } },
    .{ "SEVT", NamedChunk{ .type = .streamed_event } },
    .{ "SEV2", NamedChunk{ .type = .streamed_event, .wide = true } },
    .{ "EOF!", NamedChunk{ .type = .eof } },
});
