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
const metac = @import("utils/meta_compat.zig");

/// A 32-byte trace identity:
/// An immutable trace identity (root timestamp, root operation, user, entropy)
/// Mutable hop identity (parent_span → span links).
/// Events that share the immutable part belong to one.
pub const CorrelationID = packed struct(u256) {
    // === IMMUTABLE TRACE IDENTITY (22 bytes) ===
    timestamp: u64,
    version: u8,
    root_op_id: u32,
    user_id: u32,
    flags: u8, // See `flag_*`; KWEV.md §5.4.
    entropy: u32,

    // === MUTABLE HOP IDENTITY (10 bytes) ===
    parent_span_id: u24,
    current_op_id: u32,
    span_id: u24,

    pub const unset: CorrelationID = @bitCast(@as(u256, 0));

    /// Bits of `flags`. Event is from a test/mock source.
    pub const flag_synthetic: u8 = 1 << 0;
    /// Bits of `flags`. Event replayed from tomb/archive.
    pub const flag_replay: u8 = 1 << 1;

    pub fn isSynthetic(self: CorrelationID) bool {
        return self.flags & flag_synthetic != 0;
    }

    pub fn isReplay(self: CorrelationID) bool {
        return self.flags & flag_replay != 0;
    }

    /// The same id with the replay bit set. Everything else is untouched.
    pub fn asReplay(self: CorrelationID) CorrelationID {
        var next = self;
        next.flags |= flag_replay;
        return next;
    }

    pub fn isUnset(self: CorrelationID) bool {
        return @as(u256, @bitCast(self)) == 0;
    }

    /// FNV-1a-32 over an operation (route) identifier.
    /// FNV-1a-32 is chosen because it runs at comptime and this doesn't blow up the quota that much.
    pub fn hash(op: []const u8) u32 {
        if (@inComptime()) {
            @setEvalBranchQuota(comptime @intCast(100 * op.len));
            return std.hash.Fnv1a_32.hash(op);
        }
        return std.hash.Fnv1a_32.hash(op);
    }

    /// Globally-unique operation identity: route ids are only unique within
    /// one driver, so the client name and driver key must be part of the
    /// hash or same-named routes in different drivers (or apps) collide.
    pub fn opHash(
        comptime client: []const u8,
        comptime driver_key: []const u8,
        comptime route_id: []const u8,
    ) u32 {
        return comptime hash(client ++ ":" ++ driver_key ++ ":" ++ route_id);
    }

    /// Start a new trace rooted at the given (pre-hashed) operation.
    pub fn newRoot(io: std.Io, user_id: u32, op_id: u32) CorrelationID {
        return newRootWithFlags(io, user_id, op_id, 0);
    }

    /// Start a new trace whose events come from a test/mock source
    /// (KWSPEC harness inputs). `hop` carries the bit down the trace.
    pub fn newSyntheticRoot(io: std.Io, user_id: u32, op_id: u32) CorrelationID {
        return newRootWithFlags(io, user_id, op_id, flag_synthetic);
    }

    fn newRootWithFlags(io: std.Io, user_id: u32, op_id: u32, flags: u8) CorrelationID {
        return .{
            .timestamp = @intCast(std.Io.Clock.real.now(io).toNanoseconds()),
            .version = 0x01,
            .root_op_id = op_id,
            .user_id = user_id,
            .flags = flags,
            .entropy = randomInt(io, u32),
            .parent_span_id = 0,
            .current_op_id = op_id,
            .span_id = randomInt(io, u24),
        };
    }

    /// Continue the trace into the next operation.
    pub fn hop(self: CorrelationID, io: std.Io, op_id: u32) CorrelationID {
        var next = self;
        next.current_op_id = op_id;
        next.parent_span_id = self.span_id;
        next.span_id = randomInt(io, u24);
        return next;
    }

    /// Non-secret identifier entropy from the Io's per-thread RNG.
    fn randomInt(io: std.Io, comptime T: type) T {
        const Backing = @Int(.unsigned, @sizeOf(T) * 8);
        var raw: Backing = undefined;
        io.random(std.mem.asBytes(&raw));
        return @truncate(raw);
    }

    /// Big-endian, declaration-ordered encoding.
    /// The result is time-sortable like a UUID v7
    pub fn toBytes(self: CorrelationID) [32]u8 {
        var out: [32]u8 = undefined;
        std.mem.writeInt(u64, out[0..8], self.timestamp, .big);
        out[8] = self.version;
        std.mem.writeInt(u32, out[9..13], self.root_op_id, .big);
        std.mem.writeInt(u32, out[13..17], self.user_id, .big);
        out[17] = self.flags;
        std.mem.writeInt(u32, out[18..22], self.entropy, .big);
        std.mem.writeInt(u24, out[22..25], self.parent_span_id, .big);
        std.mem.writeInt(u32, out[25..29], self.current_op_id, .big);
        std.mem.writeInt(u24, out[29..32], self.span_id, .big);
        return out;
    }

    pub fn fromBytes(bytes: [32]u8) CorrelationID {
        return .{
            .timestamp = std.mem.readInt(u64, bytes[0..8], .big),
            .version = bytes[8],
            .root_op_id = std.mem.readInt(u32, bytes[9..13], .big),
            .user_id = std.mem.readInt(u32, bytes[13..17], .big),
            .flags = bytes[17],
            .entropy = std.mem.readInt(u32, bytes[18..22], .big),
            .parent_span_id = std.mem.readInt(u24, bytes[22..25], .big),
            .current_op_id = std.mem.readInt(u32, bytes[25..29], .big),
            .span_id = std.mem.readInt(u24, bytes[29..32], .big),
        };
    }

    /// The immutable trace identity.
    pub fn traceId(self: CorrelationID) [22]u8 {
        return self.toBytes()[0..22].*;
    }

    pub fn sameTrace(self: CorrelationID, other: CorrelationID) bool {
        return std.mem.eql(u8, &self.traceId(), &other.traceId());
    }

    /// 64 lowercase hex characters of the big-endian encoding.
    pub fn format(self: CorrelationID, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const bytes = self.toBytes();
        try writer.print("{x}", .{&bytes});
    }

    /// Inverse of `format`: exactly 64 hex characters, else null.
    pub fn parse(text: []const u8) ?CorrelationID {
        if (text.len != 64) return null;
        var bytes: [32]u8 = undefined;
        _ = std.fmt.hexToBytes(&bytes, text) catch return null;
        return fromBytes(bytes);
    }
};

const test_id = CorrelationID{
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

test "toBytes: golden big-endian, declaration-ordered layout" {
    const expected = [_]u8{
        0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, // timestamp
        0x01, // version
        0xAA, 0xBB, 0xCC, 0xDD, // root_op_id
        0x11, 0x22, 0x33, 0x44, // user_id
        0x02, // flags
        0xDE, 0xAD, 0xBE, 0xEF, // entropy
        0x0A, 0x0B, 0x0C, // parent_span_id
        0x55, 0x66, 0x77, 0x88, // current_op_id
        0x0D, 0x0E, 0x0F, // span_id
    };
    try std.testing.expectEqualSlices(u8, &expected, &test_id.toBytes());
}

test "fromBytes inverts toBytes" {
    try std.testing.expectEqual(test_id, CorrelationID.fromBytes(test_id.toBytes()));
}

test "format and parse roundtrip as hex-64" {
    var buf: [128]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "{f}", .{test_id});
    try std.testing.expectEqual(64, text.len);
    try std.testing.expectEqualStrings(
        "0102030405060708" ++ "01" ++ "aabbccdd" ++ "11223344" ++ "02" ++
            "deadbeef" ++ "0a0b0c" ++ "55667788" ++ "0d0e0f",
        text,
    );
    try std.testing.expectEqual(test_id, CorrelationID.parse(text).?);
}

test "parse rejects wrong lengths and non-hex" {
    try std.testing.expectEqual(null, CorrelationID.parse(""));
    try std.testing.expectEqual(null, CorrelationID.parse("0123abc"));
    const zz: [64]u8 = @splat('z');
    const zeros: [66]u8 = @splat('0');
    try std.testing.expectEqual(null, CorrelationID.parse(&zz));
    try std.testing.expectEqual(null, CorrelationID.parse(&zeros));
}

test "unset semantics" {
    try std.testing.expect(CorrelationID.unset.isUnset());
    try std.testing.expect(!test_id.isUnset());
    const dflt: CorrelationID = .unset;
    try std.testing.expectEqual(@as(u256, 0), @as(u256, @bitCast(dflt)));
}

test "hash is comptime-callable and matches runtime" {
    const at_comptime = comptime CorrelationID.hash("GET /api/users");
    var buf: [32]u8 = undefined;
    const runtime_op = try std.fmt.bufPrint(&buf, "{s}", .{"GET /api/users"});
    try std.testing.expectEqual(at_comptime, CorrelationID.hash(runtime_op));
}

test "opHash pins the client:driver:route formula" {
    const qualified = comptime CorrelationID.opHash("example", "sqlite", "insert");
    try std.testing.expectEqual(CorrelationID.hash("example:sqlite:insert"), qualified);
    // Same route id under two drivers must no longer collide.
    try std.testing.expect(qualified != comptime CorrelationID.opHash("example", "public", "insert"));
    // Golden value: locks the joined-string format itself.
    try std.testing.expectEqual(0x5824a3a4, qualified);
}

test "newRoot and hop preserve the trace identity and chain spans" {
    const root_op = comptime CorrelationID.hash("cron: heartbeat");
    const root = CorrelationID.newRoot(std.testing.io, 7, root_op);
    try std.testing.expect(!root.isUnset());
    try std.testing.expectEqual(0x01, root.version);
    try std.testing.expectEqual(root_op, root.root_op_id);
    try std.testing.expectEqual(root_op, root.current_op_id);
    try std.testing.expectEqual(0, root.parent_span_id);
    try std.testing.expectEqual(7, root.user_id);

    const next_op = comptime CorrelationID.hash("amqp: heartbeat_tick");
    const child = root.hop(std.testing.io, next_op);
    try std.testing.expect(child.sameTrace(root));
    try std.testing.expectEqual(root.span_id, child.parent_span_id);
    try std.testing.expectEqual(next_op, child.current_op_id);
    try std.testing.expectEqual(root.root_op_id, child.root_op_id);

    const grandchild = child.hop(std.testing.io, root_op);
    try std.testing.expect(grandchild.sameTrace(root));
    try std.testing.expectEqual(child.span_id, grandchild.parent_span_id);
}

test "flags: newRoot is plain, newSyntheticRoot is synthetic, hop keeps both bits" {
    const op = comptime CorrelationID.hash("harness: input");
    const plain = CorrelationID.newRoot(std.testing.io, 1, op);
    try std.testing.expect(!plain.isSynthetic());
    try std.testing.expect(!plain.isReplay());
    try std.testing.expectEqual(0, plain.flags);

    const synth = CorrelationID.newSyntheticRoot(std.testing.io, 1, op);
    try std.testing.expect(synth.isSynthetic());
    try std.testing.expect(!synth.isReplay());
    try std.testing.expectEqual(op, synth.root_op_id);
    try std.testing.expectEqual(0, synth.parent_span_id);

    const hopped = synth.hop(std.testing.io, 5).hop(std.testing.io, 6);
    try std.testing.expect(hopped.isSynthetic());
    try std.testing.expect(!hopped.isReplay());
    try std.testing.expect(hopped.sameTrace(synth));

    const replayed = synth.asReplay();
    try std.testing.expect(replayed.isSynthetic());
    try std.testing.expect(replayed.isReplay());
    try std.testing.expectEqual(replayed, replayed.asReplay());
    try std.testing.expect(replayed.hop(std.testing.io, 5).isReplay());
    try std.testing.expect(plain.asReplay().isReplay());
    try std.testing.expect(!plain.asReplay().isSynthetic());

    // Bit positions are the wire format (KWEV.md §5.4).
    try std.testing.expectEqual(0x01, synth.flags);
    try std.testing.expectEqual(0x03, replayed.flags);
    try std.testing.expect(test_id.isReplay());
    try std.testing.expect(!test_id.isSynthetic());
    try std.testing.expect(!CorrelationID.unset.isReplay());
}

comptime {
    metac.refAllDeclsRecursive(@This());
}
