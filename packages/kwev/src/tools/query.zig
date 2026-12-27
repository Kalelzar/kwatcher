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

//! `kwev query` — every record belonging to one trace, pulled out of a set of
//! archives. `run` selects; the caller renders the selection or writes it
//! back out as a new archive via `writeArchive`.
//!
//! Matching is by trace identity, not by exact id: the 22 immutable bytes of
//! the correlation id are shared by every hop of a trace, so any id from the
//! trace selects the whole thing (see `CorrelationID.sameTrace`). That is what
//! makes a single id pulled off a log line or an AMQP header enough to
//! reconstruct a flow spanning several services.

const std = @import("std");
const metac = @import("kw-core").meta;

const core = @import("kw-core");

const kwev = @import("../kwev.zig");
const tools = @import("../tools.zig");

const archive = @import("archive.zig");
const consolidate = @import("consolidate.zig");
const inspection = @import("inspection.zig");
const Inspection = inspection.Inspection;

/// A matching record together with the inspection that can resolve its ids.
/// Inputs may come from different services with different driver tables, so a
/// record is only ever resolved against the file it was read from.
pub const Match = struct {
    record: kwev.structures.Event.EventData,
    insp: *const Inspection,
    source: []const u8,
    /// What the record's data holds (see `Inspection.Batch.payloads`).
    payloads: kwev.structures.Payloads = .present,
};

pub const Result = struct {
    target: core.correlation.CorrelationID,
    matches: []const Match,
    /// Files that actually contributed a record — only these constrain a
    /// written output's definition set, so a query that happens to touch one
    /// service still writes cleanly even when unrelated inputs disagree.
    contributors: []const *const Inspection,
    contributor_paths: []const []const u8,
    files: usize,
    scanned: usize,
    uncorrelated: usize,
};

pub fn run(
    ctx: tools.Ctx,
    target: core.correlation.CorrelationID,
    inputs: []const []const u8,
) !Result {
    const files = try archive.collectInputs(ctx.arena, ctx.io, ctx.dir, inputs, ctx.diag);

    var matches = std.ArrayList(Match).empty;
    var scanned: usize = 0;
    var uncorrelated: usize = 0;
    var contributors = std.ArrayList(*const Inspection).empty;
    var contributor_paths = std.ArrayList([]const u8).empty;

    var scratch = std.heap.ArenaAllocator.init(ctx.gpa);
    defer scratch.deinit();

    for (files) |path| {
        const insp = try ctx.arena.create(Inspection);
        insp.* = try inspection.loadValidated(ctx, path);

        var matched_here: usize = 0;
        for (insp.batches.items) |b| {
            for (b.records) |r| {
                scanned += 1;
                defer _ = scratch.reset(.retain_capacity);
                const cid = (try inspection.recordCid(scratch.allocator(), r.properties)) orelse {
                    uncorrelated += 1;
                    continue;
                };
                if (!target.sameTrace(cid)) continue;
                try matches.append(ctx.arena, .{ .record = r, .insp = insp, .source = path, .payloads = b.payloads });
                matched_here += 1;
            }
        }
        if (matched_here != 0) {
            try contributors.append(ctx.arena, insp);
            try contributor_paths.append(ctx.arena, path);
        }
    }

    if (uncorrelated != 0) {
        try ctx.diag.warn("{d} record(s) without a usable correlation id were skipped", .{uncorrelated});
    }

    return .{
        .target = target,
        .matches = matches.items,
        .contributors = contributors.items,
        .contributor_paths = contributor_paths.items,
        .files = files.len,
        .scanned = scanned,
        .uncorrelated = uncorrelated,
    };
}

/// Write the selection as a standalone archive; returns the serialized size.
/// The definitions come from the contributing files, which must agree: event
/// ids are only meaningful against the driver table that declared them, so
/// records from services with different tables cannot share one output.
pub fn writeArchive(ctx: tools.Ctx, result: *const Result, output: []const u8) !usize {
    const ref = result.contributors[0];
    for (result.contributors[1..], result.contributor_paths[1..]) |insp, path| {
        consolidate.expectSameDefs(ref, insp, path, ctx.diag) catch |e| {
            try ctx.diag.err(
                "query: matching records span files with different definitions; " ++
                    "the output needs one definition set (query them separately, or " ++
                    "`consolidate` compatible inputs first)",
                .{},
            );
            return e;
        };
    }

    var chunks = std.ArrayList(kwev.structures.ChunkData).empty;
    try chunks.append(ctx.arena, .{ .header_a = ref.header.? });
    try chunks.append(ctx.arena, .{ .drivers = .{ .drivers = ref.drivers } });
    for (ref.etyps.items) |e| try chunks.append(ctx.arena, .{ .event_type = e });
    for (ref.rophs.items) |r| try chunks.append(ctx.arena, .{ .route_op_hash = r });
    // Records are stored uncompressed — a trace is a handful of records, and
    // an EVNC frame would cost more than it saves. That is also why no DICT
    // is carried: dictionaries only exist to expand EVNC chunks, and a
    // 100 KiB dictionary attached to a 6-record trace is pure weight.
    // Records read without payloads stay EMT2 (as in consolidate); records
    // whose payloads are encrypted are refused rather than written without
    // them.
    var payload: usize = 0;
    var start: usize = 0;
    while (start < result.matches.len) {
        const kind = result.matches[start].payloads;
        if (kind == .encrypted) {
            try ctx.diag.err("query: a matching record's payloads are in an ECPT chunk, which cannot be written out", .{});
            return error.UnsupportedChunk;
        }
        var end = start;
        while (end < result.matches.len and end - start < std.math.maxInt(u16) and
            result.matches[end].payloads == kind) : (end += 1)
        {}
        const records = try ctx.arena.alloc(kwev.structures.Event.EventData, end - start);
        for (result.matches[start..end], records) |m, *r| {
            r.* = m.record;
            payload += 10 + m.record.data.len + m.record.properties.len;
        }
        try chunks.append(ctx.arena, try consolidate.repacked(ctx.arena, records, kind));
        start = end;
    }

    var defs: usize = 0;
    for (ref.etyps.items) |e| defs += 64 * e.mappings.len;
    for (ref.rophs.items) |r| defs += 64 * r.mappings.len;
    return archive.writeArchive(ctx.arena, ctx.io, ctx.dir, output, chunks.items, payload + defs + 64 * 1024);
}

comptime {
    metac.refAllDeclsRecursive(@This());
}
