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

//! Encrypted payloads: sealing an EMT2 and its payloads into an ECPT, and
//! opening one.
//!
//! The plaintext of an ECPT is one framed EVNC (zstd) holding exactly one
//! EDA2: ciphertext does not compress, so the payloads are compressed first.
//! A plain framed EDA2 is read too.
//!
//! The envelope is bound to its key and to its EMT2 by the additional data
//! (`"kwev.ecpt.v1" || 0x00 || key id || BLAKE3(framed EMT2)`): moved behind
//! another EMT2, or with that EMT2 changed, it does not open. So the two may
//! be copied and recompressed together, but never merged or split.

const std = @import("std");
const metac = @import("kw-core").meta;
const kwev = @import("structure.zig");
const compress = @import("compress.zig");
const Reader = @import("reader.zig").Reader;
const StreamingWriter = @import("stream_writer.zig").StreamingWriter;

const Aead = std.crypto.aead.chacha_poly.ChaCha20Poly1305;
const Blake3 = std.crypto.hash.Blake3;

/// What `seal` uses; the other algorithm of `CryptAlgorithm` is reserved.
pub const algorithm: kwev.CryptAlgorithm = .chacha20_poly1305;

/// A payload key and the id files name it by. As text (a secret's value, a
/// key file) it is `<32 hex digits of the id>:<base64 of the 32 key bytes>`,
/// so the two can't be mixed up.
pub const Key = struct {
    id: [16]u8,
    secret: [Aead.key_length]u8,

    const b64 = std.base64.standard;
    pub const text_len = 32 + 1 + b64.Encoder.calcSize(Aead.key_length);

    pub fn generate(io: std.Io) !Key {
        var key: Key = undefined;
        try io.randomSecure(&key.id);
        try io.randomSecure(&key.secret);
        return key;
    }

    /// Surrounding whitespace (a file's final newline) is ignored.
    pub fn parse(text: []const u8) error{InvalidKey}!Key {
        const t = std.mem.trim(u8, text, " \t\r\n");
        if (t.len != text_len or t[32] != ':') return error.InvalidKey;
        var key: Key = undefined;
        _ = std.fmt.hexToBytes(&key.id, t[0..32]) catch return error.InvalidKey;
        b64.Decoder.decode(&key.secret, t[33..]) catch return error.InvalidKey;
        return key;
    }

    pub fn toText(self: *const Key) [text_len]u8 {
        var out: [text_len]u8 = undefined;
        out[0..32].* = std.fmt.bytesToHex(self.id, .lower);
        out[32] = ':';
        _ = b64.Encoder.encode(out[33..], &self.secret);
        return out;
    }

    pub fn crpt(self: *const Key) kwev.Crpt {
        return .{ .key_id = self.id, .algorithm = algorithm };
    }
};

pub fn findKey(keys: []const Key, id: [16]u8) ?*const Key {
    for (keys) |*k| if (std.mem.eql(u8, &k.id, &id)) return k;
    return null;
}

const domain = "kwev.ecpt.v1\x00";

fn additionalData(key_id: [16]u8, meta: kwev.EventMeta) ![domain.len + 16 + Blake3.digest_length]u8 {
    var buf: [256]u8 = undefined;
    var hashing = std.Io.Writer.Hashing(Blake3).initHasher(Blake3.init(.{}), &buf);
    var w = StreamingWriter{ .writer = &hashing.writer };
    try w.writeChunk(.{ .event_meta = meta });
    try hashing.writer.flush();
    var ad: [domain.len + 16 + Blake3.digest_length]u8 = undefined;
    ad[0..domain.len].* = domain.*;
    ad[domain.len..][0..16].* = key_id;
    hashing.hasher.final(ad[domain.len + 16 ..]);
    return ad;
}

/// The payloads of `meta`'s events, compressed and encrypted. The envelope's
/// data is allocated with `allocator`, as is everything on the way there (an
/// arena suits it).
pub fn seal(
    allocator: std.mem.Allocator,
    io: std.Io,
    key: *const Key,
    meta: kwev.EventMeta,
    payloads: kwev.EventPayloads,
) !kwev.Ecpt {
    std.debug.assert(meta.events.len == payloads.payloads.len);
    const evnc = kwev.ChunkData{
        .evnc = try compress.compressChunks(allocator, &.{.{ .event_payloads = payloads }}, .zstd, 0, 0, null),
    };
    const plain = try allocator.alloc(u8, @intCast(StreamingWriter.encodedLen(evnc)));
    var fixed = std.Io.Writer.fixed(plain);
    var w = StreamingWriter{ .writer = &fixed };
    try w.writeChunk(evnc);

    var ecpt = kwev.Ecpt{ .key_id = key.id, .nonce = undefined, .encrypted_data = plain, .auth_tag = undefined };
    try io.randomSecure(&ecpt.nonce);
    const ad = try additionalData(key.id, meta);
    // In place: ChaCha20 is a stream cipher, and std allows c == m.
    Aead.encrypt(plain, &ecpt.auth_tag, plain, &ad, ecpt.nonce, key.secret);
    return ecpt;
}

/// The payloads of `meta`'s events. `error.AuthenticationFailed` when the
/// key is wrong, or the envelope or its EMT2 was changed.
pub fn open(
    allocator: std.mem.Allocator,
    key: *const Key,
    meta: kwev.EventMeta,
    ecpt: kwev.Ecpt,
) anyerror!kwev.EventPayloads {
    if (!std.mem.eql(u8, &key.id, &ecpt.key_id)) return error.AuthenticationFailed;
    const plain = try allocator.alloc(u8, ecpt.encrypted_data.len);
    const ad = try additionalData(key.id, meta);
    try Aead.decrypt(plain, ecpt.encrypted_data, ecpt.auth_tag, &ad, ecpt.nonce, key.secret);

    const outer = try only(allocator, plain);
    const payloads = switch (outer) {
        .event_payloads => |p| p,
        .evnc => |e| blk: {
            const inner = try compress.expandEvnc(allocator, e, null);
            if (inner.len != 1 or inner[0] != .event_payloads) return error.FileCorrupt;
            break :blk inner[0].event_payloads;
        },
        else => return error.FileCorrupt,
    };
    if (payloads.payloads.len != meta.events.len) return error.PayloadCountMismatch;
    return payloads;
}

/// The one chunk `bytes` holds.
fn only(allocator: std.mem.Allocator, bytes: []const u8) !kwev.ChunkData {
    var fixed = std.Io.Reader.fixed(bytes);
    var r = Reader{ .reader = &fixed };
    var chunk: kwev.ChunkData = undefined;
    if (!try r.readChunk(&chunk, allocator) or fixed.bufferedLen() != 0) return error.FileCorrupt;
    return chunk;
}

const testing = std.testing;

const test_meta = kwev.EventMeta{ .events = &.{
    .{ .event_id = 1, .properties = ".{.a=1}" },
    .{ .event_id = 2, .properties = ".{.a=2}" },
} };
const test_payloads = kwev.EventPayloads{ .payloads = &.{ .{ .data = "MARKER-first" }, .{ .data = "" } } };

test "a key survives its text form, and bad text is refused" {
    const key = try Key.generate(testing.io);
    const text = key.toText();
    try testing.expectEqual(key, try Key.parse(&text));
    try testing.expectEqual(key, try Key.parse(text ++ "\r\n"));
    for ([_][]const u8{ "", text[0..40], text ++ "A", text[0..32] ++ ";" ++ text[33..], "zz" ++ text[2..], text[0..33] ++ "*" ++ text[34..] }) |bad| {
        try testing.expectError(error.InvalidKey, Key.parse(bad));
    }
}

test "seal and open return the payloads; nothing readable is left" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const key = try Key.generate(testing.io);

    const ecpt = try seal(a, testing.io, &key, test_meta, test_payloads);
    try testing.expect(std.mem.find(u8, ecpt.encrypted_data, "MARKER") == null);
    try testing.expect(std.mem.find(u8, ecpt.encrypted_data, "EVNC") == null);
    const opened = try open(a, &key, test_meta, ecpt);
    try testing.expectEqualDeep(test_payloads, opened);

    // Every envelope has its own nonce.
    const again = try seal(a, testing.io, &key, test_meta, test_payloads);
    try testing.expect(!std.mem.eql(u8, &ecpt.nonce, &again.nonce));
}

test "open refuses another key, another EMT2 and any changed bit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const key = try Key.generate(testing.io);
    const ecpt = try seal(a, testing.io, &key, test_meta, test_payloads);

    var other = try Key.generate(testing.io);
    try testing.expectError(error.AuthenticationFailed, open(a, &other, test_meta, ecpt));
    other.id = key.id;
    try testing.expectError(error.AuthenticationFailed, open(a, &other, test_meta, ecpt));

    const moved = kwev.EventMeta{ .events = &.{ test_meta.events[1], test_meta.events[0] } };
    try testing.expectError(error.AuthenticationFailed, open(a, &key, moved, ecpt));

    for (0..ecpt.encrypted_data.len) |i| {
        const data = try a.dupe(u8, ecpt.encrypted_data);
        data[i] ^= 1;
        var bad = ecpt;
        bad.encrypted_data = data;
        try testing.expectError(error.AuthenticationFailed, open(a, &key, test_meta, bad));
    }
    var bad = ecpt;
    bad.nonce[0] ^= 1;
    try testing.expectError(error.AuthenticationFailed, open(a, &key, test_meta, bad));
    bad = ecpt;
    bad.auth_tag[15] ^= 1;
    try testing.expectError(error.AuthenticationFailed, open(a, &key, test_meta, bad));
}

test "open reads a plain EDA2 inside, and nothing else" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const key = try Key.generate(testing.io);
    const Case = struct { chunk: kwev.ChunkData, err: ?anyerror };
    for ([_]Case{
        .{ .chunk = .{ .event_payloads = test_payloads }, .err = null },
        .{ .chunk = .{ .event_meta = test_meta }, .err = error.FileCorrupt },
        .{ .chunk = .{ .event_payloads = .{ .payloads = &.{.{ .data = "x" }} } }, .err = error.PayloadCountMismatch },
    }) |c| {
        const plain = try a.alloc(u8, @intCast(StreamingWriter.encodedLen(c.chunk)));
        var fixed = std.Io.Writer.fixed(plain);
        var w = StreamingWriter{ .writer = &fixed };
        try w.writeChunk(c.chunk);
        var ecpt = kwev.Ecpt{ .key_id = key.id, .nonce = @splat(7), .encrypted_data = plain, .auth_tag = undefined };
        const ad = try additionalData(key.id, test_meta);
        Aead.encrypt(plain, &ecpt.auth_tag, plain, &ad, ecpt.nonce, key.secret);
        if (c.err) |e| {
            try testing.expectError(e, open(a, &key, test_meta, ecpt));
        } else {
            try testing.expectEqualDeep(test_payloads, try open(a, &key, test_meta, ecpt));
        }
    }
}

comptime {
    metac.refAllDeclsRecursive(@This());
}
