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

//! `kwev dump` — raw per-chunk listing; stays lenient on broken input, so
//! expansion failures are data in the result, not errors.

const std = @import("std");
const metac = @import("kw-core").meta;

const kwev = @import("../kwev.zig");

const archive = @import("archive.zig");

pub const Entry = struct {
    chunk: kwev.structures.ChunkData,
    /// EVNC only: expansion outcome. Dump stays lenient — a failed expansion
    /// is recorded, not raised.
    expansion: union(enum) {
        none,
        ok: []const kwev.structures.ChunkData,
        failed: anyerror,
    } = .none,
};

pub const Result = struct {
    entries: []const Entry,
};

pub fn run(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, file: []const u8) !Result {
    const chunks = try archive.readChunks(allocator, io, dir, file);
    var entries = try std.ArrayList(Entry).initCapacity(allocator, chunks.len);
    var dicts = std.ArrayList(kwev.structures.Dict).empty;
    for (chunks) |c| {
        var entry = Entry{ .chunk = c };
        switch (c) {
            .dict => |d| try dicts.append(allocator, d),
            .evnc => |e| {
                const dict: ?[]const u8 = blk: {
                    if (e.dictionary_id == 0) break :blk null;
                    for (dicts.items) |d| {
                        if (d.id == e.dictionary_id and
                            (e.dictionary_version == 0 or d.version == e.dictionary_version))
                            break :blk d.dictionary;
                    }
                    break :blk null;
                };
                entry.expansion = if (kwev.compress.expandEvnc(allocator, e, dict)) |inner|
                    .{ .ok = inner }
                else |err|
                    .{ .failed = err };
            },
            .link => |l| {
                // EVNC expansion above needs linked dictionaries; pull DICT
                // chunks out of resolvable link targets (best effort — dump
                // stays lenient).
                const target: ?[]const u8 = switch (l) {
                    .abs => |abs| abs,
                    .rel => |rel| try archive.resolveRelative(allocator, file, rel),
                    else => null,
                };
                if (target) |t| {
                    if (archive.readChunks(allocator, io, dir, t)) |linked| {
                        for (linked) |lc| {
                            if (lc == .dict) try dicts.append(allocator, lc.dict);
                        }
                    } else |_| {}
                }
            },
            else => {},
        }
        entries.appendAssumeCapacity(entry);
    }
    return .{ .entries = entries.items };
}

comptime {
    metac.refAllDeclsRecursive(@This());
}
