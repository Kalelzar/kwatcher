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

//! `kwev encrypt` — encrypts the readable payloads of existing archives in
//! place. The new file replaces the old one only after it was read back,
//! decrypted and found to hold the same records.

const std = @import("std");
const metac = @import("kw-core").meta;

const kwev = @import("../kwev.zig");
const tools = @import("../tools.zig");

const consolidate = @import("consolidate.zig");
const digest = @import("digest.zig");

pub const Outcome = union(enum) {
    /// Nothing in the file was readable; it was left alone.
    unchanged,
    encrypted: struct { records: u64, bytes_before: u64, bytes_after: u64 },
};

/// Fails, leaving `path` as it was, if anything about it can't be read, or
/// if it already holds payloads under another key.
pub fn inPlace(ctx: tools.Ctx, key: *const kwev.crypt.Key, path: []const u8) !Outcome {
    const keys: []const kwev.crypt.Key = key[0..1];
    const before = try digest.run(ctx, &.{path}, .{ .keys = keys });
    if (before.readable == 0) return .unchanged;
    const bytes_before = (try ctx.dir.statFile(ctx.io, path, .{})).size;

    // Not a .kwev name: nothing that scans the folder picks it up.
    const staged = try ctx.arena.print("{s}.encrypting", .{path});
    errdefer ctx.dir.deleteFile(ctx.io, staged) catch {};
    _ = try consolidate.run(ctx, staged, &.{path}, .{ .compression = .zstd, .seal = key });

    const after = try digest.run(ctx, &.{staged}, .{ .keys = keys });
    if (after.readable != 0 or !after.sameRecords(before)) {
        try ctx.diag.err("{s}: the encrypted copy does not hold the same records; the file was left as it was", .{path});
        return error.VerificationFailed;
    }
    const bytes_after = (try ctx.dir.statFile(ctx.io, staged, .{})).size;
    try ctx.dir.rename(staged, ctx.dir, path, ctx.io);
    return .{ .encrypted = .{
        .records = after.records(),
        .bytes_before = bytes_before,
        .bytes_after = bytes_after,
    } };
}

comptime {
    metac.refAllDeclsRecursive(@This());
}
