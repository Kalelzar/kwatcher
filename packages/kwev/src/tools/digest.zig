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

//! What a set of files holds, as numbers to compare: how many records, how
//! their payloads are stored, and a hash over all of them in order. Two sets
//! with the same `Digest` hold the same records, whatever their chunking,
//! compression and (given the keys) encryption, so a daemon can check its
//! output before it deletes the input.

const std = @import("std");
const metac = @import("kw-core").meta;

const kwev = @import("../kwev.zig");
const tools = @import("../tools.zig");

const archive = @import("archive.zig");
const consolidate = @import("consolidate.zig");
const inspection = @import("inspection.zig");
const Inspection = inspection.Inspection;

const Blake3 = std.crypto.hash.Blake3;

pub const Digest = struct {
    /// Records with a payload anyone can read.
    readable: u64 = 0,
    /// Records whose payload is encrypted in the file.
    encrypted: u64 = 0,
    /// Records that were recorded without a payload.
    without_payload: u64 = 0,
    hash: [32]u8 = @splat(0),

    pub fn records(self: Digest) u64 {
        return self.readable + self.encrypted + self.without_payload;
    }

    /// Same records in the same order (their encryption may differ).
    pub fn sameRecords(a: Digest, b: Digest) bool {
        return a.records() == b.records() and std.mem.eql(u8, &a.hash, &b.hash);
    }
};

pub const Options = struct {
    /// Keys to hash encrypted payloads by their content with; an unknown key
    /// is error.MissingKey. null hashes the envelopes as they are, which
    /// needs no key and only equals other copies of the same envelopes.
    keys: ?[]const kwev.crypt.Key = null,
};

/// Reads every input whole (all CRCs are checked) and fails as consolidating
/// it would.
pub fn run(ctx: tools.Ctx, inputs: []const []const u8, opts: Options) !Digest {
    const files = try archive.collectInputs(ctx.arena, ctx.io, ctx.dir, inputs, ctx.diag);
    var sink = Sink{ .ctx = ctx, .keys = opts.keys };
    for (files) |path| {
        const insp = try inspection.loadDefs(ctx, path);
        try consolidate.streamEvents(ctx, path, &insp, &sink);
    }
    sink.hasher.final(&sink.out.hash);
    return sink.out;
}

const Sink = struct {
    ctx: tools.Ctx,
    keys: ?[]const kwev.crypt.Key,
    hasher: Blake3 = .init(.{}),
    out: Digest = .{},

    pub fn batch(
        self: *Sink,
        scratch: std.mem.Allocator,
        path: []const u8,
        insp: *const Inspection,
        b: consolidate.Batch,
    ) !void {
        try consolidate.checkRecords(self.ctx, path, insp, b);
        const n = b.records.len;
        switch (b.payloads) {
            .present => {
                self.out.readable += n;
                for (b.records) |r| self.record(1, r);
            },
            .absent => {
                self.out.without_payload += n;
                for (b.records) |r| self.record(0, r);
            },
            .encrypted => {
                self.out.encrypted += n;
                if (self.keys) |keys| {
                    const opened = try consolidate.openBatch(self.ctx, scratch, path, insp, b, keys);
                    for (opened.records) |r| self.record(1, r);
                } else {
                    for (b.records) |r| self.record(2, r);
                    const e = b.pair.?.ecpt;
                    self.field(&e.key_id);
                    self.field(&e.nonce);
                    self.field(e.encrypted_data);
                    self.field(&e.auth_tag);
                }
            },
        }
    }

    fn record(self: *Sink, kind: u8, r: kwev.structures.Event.EventData) void {
        var head: [3]u8 = undefined;
        head[0] = kind;
        std.mem.writeInt(u16, head[1..3], r.event_id, .big);
        self.hasher.update(&head);
        self.field(r.data);
        self.field(r.properties);
    }

    /// Length first, so that no two different records hash the same bytes.
    fn field(self: *Sink, bytes: []const u8) void {
        var len: [8]u8 = undefined;
        std.mem.writeInt(u64, &len, bytes.len, .big);
        self.hasher.update(&len);
        self.hasher.update(bytes);
    }
};

comptime {
    metac.refAllDeclsRecursive(@This());
}
