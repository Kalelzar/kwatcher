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

//! `kwev consolidate` — merge files/dirs into one flattened archive: links
//! inlined, a single definition set (which must match across ALL inputs),
//! SEVT re-encoded as EVNT chunks, torn chunks salvaged with a warning.

const std = @import("std");
const metac = @import("kw-core").meta;

const kwev = @import("../kwev.zig");
const tools = @import("../tools.zig");

const archive = @import("archive.zig");
const inspection = @import("inspection.zig");
const parallel = @import("parallel.zig");
const Inspection = inspection.Inspection;

pub const Options = struct {
    /// null writes plain EVNT chunks; only zstd (and the degenerate `none`)
    /// are writable — xz/lz4 are rejected with error.UnsupportedCompression.
    compression: ?kwev.structures.CompressionType = null,
    /// Standalone dictionary file produced by `kwev train`, shared via a
    /// LINK chunk (never embedded). Requires compression.
    dict_path: ?[]const u8 = null,
};

pub const Result = struct {
    /// The expanded input list (arena-owned) — a daemon acts on exactly
    /// these (log, delete, move) after a successful run.
    files: []const []const u8,
    records: usize,
    /// Records recovered from torn (unsealed) chunks; the per-file detail is
    /// in the diagnostics.
    salvaged: usize,
    bytes_written: usize,
    dict: ?struct { id: u16, version: u16 },
};

pub fn run(
    ctx: tools.Ctx,
    output: []const u8,
    inputs: []const []const u8,
    opts: Options,
) !Result {
    if (opts.compression) |algo| {
        if (algo == .xz or algo == .lz4) {
            try ctx.diag.err("writing {t} is not supported (use zstd or none)", .{algo});
            return error.UnsupportedCompression;
        }
    }
    if (opts.dict_path != null and (opts.compression == null or opts.compression == .none)) {
        // A dictionary is only meaningful for a compressed archive.
        try ctx.diag.err("a dictionary requires compression (use zstd)", .{});
        return error.DictionaryRequiresCompression;
    }

    const dict: ?kwev.structures.Dict = if (opts.dict_path) |p| try loadDictFile(ctx, p) else null;
    const files = try archive.collectInputs(ctx.arena, ctx.io, ctx.dir, inputs, ctx.diag);

    var reference: ?Inspection = null;
    var chunks = std.ArrayList(kwev.structures.ChunkData).empty;
    var events = std.ArrayList(kwev.structures.ChunkData).empty;
    var total_size: usize = 0;
    var total_records: usize = 0;
    var salvaged: usize = 0;

    for (files) |path| {
        total_size += (try ctx.dir.statFile(ctx.io, path, .{})).size;
        const insp = try inspection.loadValidated(ctx, path);
        total_size += insp.expanded_bytes;
        if (reference) |*ref| {
            try expectSameDefs(ref, &insp, path, ctx.diag);
        } else {
            reference = insp;
        }

        for (insp.batches.items) |b| {
            if (b.records.len == 0) continue;
            if (!b.sealed) {
                salvaged += b.records.len;
                try ctx.diag.warn("{s}: torn chunk, salvaged {d} record(s)", .{ path, b.records.len });
            }
            // One EVNT chunk per source chunk, split at the u16 count limit.
            var rest = b.records;
            while (rest.len > 0) {
                const n = @min(rest.len, std.math.maxInt(u16));
                try events.append(ctx.arena, .{ .event = .{ .events = rest[0..n] } });
                total_records += n;
                rest = rest[n..];
            }
        }
    }

    const ref = reference.?;
    try chunks.append(ctx.arena, .{ .header_a = ref.header.? });
    try chunks.append(ctx.arena, .{ .drivers = .{ .drivers = ref.drivers } });
    for (ref.etyps.items) |e| try chunks.append(ctx.arena, .{ .event_type = e });
    for (ref.rophs.items) |r| try chunks.append(ctx.arena, .{ .route_op_hash = r });
    for (ref.dicts.items) |d| {
        // The LINK emitted below supersedes carried copies of the same
        // dictionary (e.g. re-consolidating an archive that linked it):
        // embedding it too would defeat the shared-dictionary point.
        if (dict != null and d.id == dict.?.id) continue;
        try chunks.append(ctx.arena, .{ .dict = d });
    }

    if (opts.dict_path) |p| {
        // The dictionary is shared via LINK, never embedded — rel links
        // resolve relative to the linking file, so store the path relative
        // to where the OUTPUT lives (or absolute if given absolute).
        if (std.fs.path.isAbsolute(p)) {
            try chunks.append(ctx.arena, .{ .link = .{ .abs = p } });
        } else {
            const out_dir = std.fs.path.dirname(output) orelse ".";
            const cwd_path = try std.process.currentPathAlloc(ctx.io, ctx.arena);
            const rel = try std.fs.path.relativeAlloc(ctx.arena, cwd_path, null, out_dir, p);
            try chunks.append(ctx.arena, .{ .link = .{ .rel = rel } });
        }
    }

    if (opts.compression) |algo| {
        // One EVNC per group of event chunks, each group bounded by an
        // uncompressed-size budget — a chunk has framing and buffers cap out,
        // so a single unbounded EVNC is only reasonable while it fits.
        // Boundaries are computed up front so the groups (independent zstd
        // jobs) can compress on a thread pool; results append in order, so
        // the output stays byte-identical to the serial path.
        const max_evnc_uncompressed = 4 * 1024 * 1024;
        const Group = struct { start: usize, end: usize };
        var groups = std.ArrayList(Group).empty;
        var start_idx: usize = 0;
        var group_size: usize = 0;
        for (events.items, 0..) |ec, idx| {
            var chunk_size: usize = 18;
            for (ec.event.events) |ev| chunk_size += 6 + ev.data.len + ev.properties.len;
            if (group_size != 0 and group_size + chunk_size > max_evnc_uncompressed) {
                try groups.append(ctx.arena, .{ .start = start_idx, .end = idx });
                start_idx = idx;
                group_size = 0;
            }
            group_size += chunk_size;
        }
        if (start_idx < events.items.len) {
            try groups.append(ctx.arena, .{ .start = start_idx, .end = events.items.len });
        }

        const compresses = try ctx.arena.alloc(CompressTask, groups.items.len);
        for (groups.items, compresses) |g, *t| {
            t.* = .{
                .group = events.items[g.start..g.end],
                .algo = algo,
                .dict = dict,
                .gpa = ctx.gpa,
            };
        }
        try parallel.forEach(ctx.io, CompressTask, compresses, compressTask);
        for (compresses) |t| try chunks.append(ctx.arena, .{ .evnc = try t.out });
    } else {
        try chunks.appendSlice(ctx.arena, events.items);
    }

    // The output is strictly smaller than its inputs (SEVT framing and
    // per-file definitions collapse); the slack covers framing and defs.
    const size = try archive.writeArchive(ctx.arena, ctx.io, ctx.dir, output, chunks.items, total_size + 64 * 1024);

    return .{
        .files = files,
        .records = total_records,
        .salvaged = salvaged,
        .bytes_written = size,
        .dict = if (dict) |d| .{ .id = d.id, .version = d.version } else null,
    };
}

/// All consolidated inputs must describe their events identically: same
/// HDRA, same driver table, same event type mappings.
pub fn expectSameDefs(
    reference: *const Inspection,
    insp: *const Inspection,
    path: []const u8,
    diag: *tools.Diagnostics,
) !void {
    const a = reference.header.?;
    const b = insp.header.?;
    const header_match = a.version == b.version and
        a.min_version == b.min_version and
        std.mem.eql(u8, &a.conf_by, &b.conf_by) and
        std.mem.eql(u8, a.client_name, b.client_name) and
        a.client_version == b.client_version and
        a.min_client_version == b.min_client_version;
    if (!header_match) {
        try diag.err("{s}: HDRA differs from the first input's", .{path});
        return error.DefinitionMismatch;
    }

    if (reference.drivers.len != insp.drivers.len) {
        try diag.err("{s}: driver table differs from the first input's", .{path});
        return error.DefinitionMismatch;
    }
    for (reference.drivers, insp.drivers, 0..) |rd, id, i| {
        if (!std.mem.eql(u8, rd.name, id.name) or !std.mem.eql(u8, rd.type, id.type)) {
            try diag.err("{s}: driver {d} differs from the first input's", .{ path, i });
            return error.DefinitionMismatch;
        }
    }

    if (reference.etyps.items.len != insp.etyps.items.len) {
        try diag.err("{s}: event type set differs from the first input's", .{path});
        return error.DefinitionMismatch;
    }
    for (reference.etyps.items, insp.etyps.items) |re, ie| {
        var match = re.driver_id == ie.driver_id and re.mappings.len == ie.mappings.len;
        if (match) for (re.mappings, ie.mappings) |rm, im| {
            if (rm.value != im.value or !std.mem.eql(u8, rm.identifier, im.identifier)) {
                match = false;
                break;
            }
        };
        if (!match) {
            try diag.err("{s}: event types for driver {d} differ from the first input's", .{ path, ie.driver_id });
            return error.DefinitionMismatch;
        }
    }

    if (reference.dicts.items.len != insp.dicts.items.len) {
        try diag.err("{s}: dictionary set differs from the first input's", .{path});
        return error.DefinitionMismatch;
    }
    for (reference.dicts.items, insp.dicts.items) |rd, id| {
        if (rd.id != id.id or rd.version != id.version or rd.algorithm != id.algorithm or
            !std.mem.eql(u8, rd.dictionary, id.dictionary))
        {
            try diag.err("{s}: dictionary {d} differs from the first input's", .{ path, id.id });
            return error.DefinitionMismatch;
        }
    }

    if (reference.rophs.items.len != insp.rophs.items.len) {
        try diag.err("{s}: route op hash set differs from the first input's", .{path});
        return error.DefinitionMismatch;
    }
    for (reference.rophs.items, insp.rophs.items) |rr, ir| {
        var match = rr.driver_id == ir.driver_id and rr.mappings.len == ir.mappings.len;
        if (match) for (rr.mappings, ir.mappings) |rm, im| {
            if (rm.hash != im.hash or !std.mem.eql(u8, rm.identifier, im.identifier)) {
                match = false;
                break;
            }
        };
        if (!match) {
            try diag.err("{s}: route op hashes for driver {d} differ from the first input's", .{ path, ir.driver_id });
            return error.DefinitionMismatch;
        }
    }
}

/// Load a standalone dictionary file (produced by `kwev train`): exactly one
/// dictionary id must be present; the highest version of it wins.
fn loadDictFile(ctx: tools.Ctx, path: []const u8) !kwev.structures.Dict {
    const chunks = try archive.readChunks(ctx.arena, ctx.io, ctx.dir, path);
    var best: ?kwev.structures.Dict = null;
    for (chunks) |c| {
        switch (c) {
            .dict => |d| {
                if (best) |b| {
                    if (d.id != b.id) {
                        try ctx.diag.err("{s}: contains multiple dictionary ids ({d}, {d})", .{ path, b.id, d.id });
                        return error.AmbiguousDictionary;
                    }
                    if (d.version > b.version) best = d;
                } else {
                    best = d;
                }
            },
            else => {},
        }
    }
    return best orelse {
        try ctx.diag.err("{s}: contains no DICT chunk", .{path});
        return error.MissingDictionary;
    };
}

const CompressTask = struct {
    group: []const kwev.structures.ChunkData,
    algo: kwev.structures.CompressionType,
    dict: ?kwev.structures.Dict,
    /// Thread-safe allocator for the compressed group — the shared arena is
    /// not thread-safe and must never cross into a worker.
    gpa: std.mem.Allocator,
    out: anyerror!kwev.structures.Evnc = error.Unresolved,
};

fn compressTask(t: *CompressTask) void {
    t.out = kwev.compress.compressChunks(
        t.gpa,
        t.group,
        t.algo,
        if (t.dict) |d| d.id else 0,
        if (t.dict) |d| d.version else 0,
        if (t.dict) |d| d.dictionary else null,
    );
}

comptime {
    metac.refAllDeclsRecursive(@This());
}
