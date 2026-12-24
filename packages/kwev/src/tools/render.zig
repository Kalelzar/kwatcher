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

//! Human-readable rendering of the tools' results. Lives in the library, not
//! the CLI: a daemon wants the same summaries for its logs, and the listing
//! formats are part of the tools' contract.

const std = @import("std");
const metac = @import("kw-core").meta;

const kwev = @import("../kwev.zig");
const tools = @import("../tools.zig");

const Inspection = @import("inspection.zig").Inspection;

pub fn diagnostics(w: *std.Io.Writer, diag: *const tools.Diagnostics) !void {
    for (diag.messages.items) |m| {
        const prefix = switch (m.severity) {
            .note => "note: ",
            .warning => "warning: ",
            .err => "error: ",
        };
        try w.print("{s}{s}\n", .{ prefix, m.text });
    }
}

pub fn dump(w: *std.Io.Writer, r: @import("dump.zig").Result) !void {
    for (r.entries, 0..) |entry, i| {
        const c = entry.chunk;
        try w.print("[{d:04}] {t} | ", .{ i, std.meta.activeTag(c) });
        switch (c) {
            .header_a => |h| {
                try w.print("version {d} (min {d}), configured by {s}\n", .{
                    h.version,
                    h.min_version,
                    h.conf_by,
                });
                try w.print("[CLNT] {s} version {d} (min {d})\n", .{
                    h.client_name,
                    h.client_version,
                    h.min_client_version,
                });
            },
            .drivers => |d| {
                try w.print("{d} driver(s)\n", .{d.drivers.len});
                for (d.drivers, 0..) |drv, id| {
                    try w.print("[{d:04}] {s} ({s})\n", .{ id, drv.name, drv.type });
                }
            },
            .event_type => |e| {
                try w.print("{d} mapping(s) for driver {d}\n", .{ e.mappings.len, e.driver_id });
                for (e.mappings) |m| {
                    try w.print("[{d:04}] {s}\n", .{ m.value, m.identifier });
                }
            },
            .route_op_hash => |r_| {
                try w.print("{d} route op hash(es) for driver {d}\n", .{ r_.mappings.len, r_.driver_id });
                for (r_.mappings) |m| {
                    try w.print("[{x:0>8}] {s}\n", .{ m.hash, m.identifier });
                }
            },
            .dict => |d| {
                try w.print("dictionary {d} version {d}: {t}, {d} byte(s)\n", .{
                    d.id, d.version, d.algorithm, d.dictionary.len,
                });
            },
            .crpt => |k| try w.print("key {x}: {t}\n", .{ &k.key_id, k.algorithm }),
            .evnc => |e| {
                try w.print("{t}, dictionary {d} version {d}, {d} -> {d} byte(s)\n", .{
                    e.compression,
                    e.dictionary_id,
                    e.dictionary_version,
                    e.compressed_data.len,
                    e.uncompressed_size,
                });
                switch (entry.expansion) {
                    .none => {},
                    .failed => |err| try w.print("[????] cannot expand: {t}\n", .{err}),
                    .ok => |inner| for (inner) |ic| try dumpInner(w, ic),
                }
            },
            .link => |l| {
                try switch (l) {
                    inline .rel, .abs, .http => |value, tag| w.print("{t}: {s}\n", .{ tag, value }),
                    .jump => |value| w.print("jump to {s} at {d}\n", .{ value.name, value.offset }),
                };
            },
            .event => |e| {
                try w.print("{d} event(s)\n", .{e.events.len});
                try dumpRecords(w, e.events);
            },
            .event_meta => |e| try dumpMeta(w, e),
            .event_payloads => |e| try dumpPayloads(w, e),
            .ecpt => |e| try dumpEcpt(w, e),
            .streamed_event => |e| {
                try w.print("{s}\n", .{if (e.sealed) "SEALED" else "CORRUPT"});
                try dumpRecords(w, e.records);
            },
            .eof => try w.writeAll("end of file\n"),
        }
    }
}

fn dumpRecords(w: *std.Io.Writer, records: []const kwev.structures.Event.EventData) !void {
    for (records) |r| {
        try w.print("[----] ---{d}---\n", .{r.event_id});
        try w.print("[DATA] {s}\n", .{r.data});
        try w.print("[META] {s}\n", .{r.properties});
    }
}

fn dumpMeta(w: *std.Io.Writer, e: kwev.structures.EventMeta) !void {
    try w.print("{d} event(s), properties only\n", .{e.events.len});
    for (e.events) |m| {
        try w.print("[----] ---{d}---\n", .{m.event_id});
        try w.print("[META] {s}\n", .{m.properties});
    }
}

fn dumpPayloads(w: *std.Io.Writer, e: kwev.structures.EventPayloads) !void {
    try w.print("{d} payload(s)\n", .{e.payloads.len});
    for (e.payloads) |p| try w.print("[DATA] {s}\n", .{p.data});
}

fn dumpEcpt(w: *std.Io.Writer, e: kwev.structures.Ecpt) !void {
    try w.print("key {x}, {d} encrypted byte(s)\n", .{ &e.key_id, e.encrypted_data.len });
}

/// One chunk from inside an EVNC, labelled by its kind.
fn dumpInner(w: *std.Io.Writer, c: kwev.structures.ChunkData) !void {
    switch (c) {
        .event => |e| {
            try w.print("[EVNT] {d} event(s)\n", .{e.events.len});
            try dumpRecords(w, e.events);
        },
        .event_meta => |e| {
            try w.writeAll("[EMTA] ");
            try dumpMeta(w, e);
        },
        .event_payloads => |e| {
            try w.writeAll("[EDAT] ");
            try dumpPayloads(w, e);
        },
        .ecpt => |e| {
            try w.writeAll("[ECPT] ");
            try dumpEcpt(w, e);
        },
        // compress.expandEvnc returns nothing else.
        else => unreachable,
    }
}

pub fn inspection(w: *std.Io.Writer, insp: *const Inspection, file: []const u8) !void {
    const header = insp.header.?;

    try w.print("File: {s}\n", .{file});
    for (insp.sources.items) |s| try w.print("[DEFS] {s}\n", .{s});
    for (insp.skipped.items) |s| try w.print("[DEFS] skipped {s}\n", .{s});
    try w.print("[HDRA] client \"{s}\" version {d} (min {d}) | spec {d} (min {d}), configured by {s}\n", .{
        header.client_name,
        header.client_version,
        header.min_client_version,
        header.version,
        header.min_version,
        header.conf_by,
    });

    for (insp.dicts.items) |d| {
        try w.print("[DICT] {d} version {d}: {t}, {d} byte(s)\n", .{
            d.id, d.version, d.algorithm, d.dictionary.len,
        });
    }
    for (insp.crpts.items) |k| {
        try w.print("[CRPT] key {x}: {t}\n", .{ &k.key_id, k.algorithm });
    }
    try w.print("[DRVS] {d} driver(s)\n", .{insp.drivers.len});
    for (0..insp.drivers.len) |id| {
        var seen = false;
        for (insp.etyps.items) |etyp| {
            if (etyp.driver_id != id) continue;
            seen = true;
            try printMappings(insp, w, etyp);
        }
        if (!seen) {
            try w.writeAll("[----] 0 mapping(s) for driver ");
            try printDriverLabel(insp, w, @intCast(id));
            try w.writeAll("\n");
        }
        for (insp.rophs.items) |roph| {
            if (roph.driver_id != id) continue;
            try w.writeAll("[ROPH] ");
            try printDriverLabel(insp, w, @intCast(id));
            try w.writeAll("\n");
            for (roph.mappings) |m| {
                try w.print("[    ] {s} = {x:0>8}\n", .{ m.identifier, m.hash });
            }
        }
    }

    var total: usize = 0;
    for (insp.batches.items) |b| total += b.records.len;
    try w.print("[EVTS] {d} record(s) in {d} chunk(s)\n", .{ total, insp.batches.items.len });
    for (insp.batches.items) |b| {
        if (b.streamed) {
            try w.print("[SEVT] {s} | {d} record(s)\n", .{
                if (b.sealed) "SEALED" else "CORRUPT",
                b.records.len,
            });
        } else {
            try w.print("[EVNT] {d} record(s)", .{b.records.len});
            switch (b.payloads) {
                .present => {},
                .absent => try w.writeAll(", properties only"),
                .encrypted => try w.writeAll(", payloads encrypted"),
            }
            try w.writeAll("\n");
        }
        for (b.records) |r| {
            const res = insp.resolveEvent(r.event_id).?;
            try w.print("[----] {s} ({d}) via ", .{ res.identifier, r.event_id });
            try printDriverLabel(insp, w, res.driver_id);
            try w.writeAll("\n");
            try w.print("[    ] {s}\n", .{r.data});
            try w.print("[    ] {s}\n", .{r.properties});
        }
    }
}

fn printDriverLabel(insp: *const Inspection, w: *std.Io.Writer, driver_id: u16) !void {
    // References are validated before printing starts.
    const drv = insp.findDriver(driver_id).?;
    try w.print("{s}.{s} = {d}", .{ drv.type, drv.name, driver_id });
}

fn printMappings(insp: *const Inspection, w: *std.Io.Writer, etyp: kwev.structures.EventType) !void {
    try w.print("[----] ", .{});
    try printDriverLabel(insp, w, etyp.driver_id);
    try w.writeAll("\n");
    for (etyp.mappings) |m| {
        try w.print("[    ] {s} = {d}\n", .{ m.identifier, m.value });
    }
}

pub fn consolidateSummary(
    w: *std.Io.Writer,
    output: []const u8,
    r: @import("consolidate.zig").Result,
    opts: @import("consolidate.zig").Options,
) !void {
    try w.print("consolidated {d} file(s), {d} record(s)", .{ r.files.len, r.records });
    if (opts.compression) |algo| try w.print(" ({t}-compressed)", .{algo});
    if (r.dict) |d| try w.print(" (dictionary {d} version {d})", .{ d.id, d.version });
    if (r.salvaged != 0) try w.print(" ({d} salvaged from torn chunks)", .{r.salvaged});
    try w.print(" -> {s} ({d} bytes)\n", .{ output, r.bytes_written });
}

pub fn trainSummary(
    w: *std.Io.Writer,
    output: []const u8,
    r: @import("train.zig").Result,
    opts: @import("train.zig").Options,
) !void {
    try w.print("trained dictionary {d} version {d}: {d} sample(s), {d} corpus byte(s) -> {d} dictionary byte(s) -> {s}\n", .{
        opts.dict_id,
        opts.dict_version,
        r.samples,
        r.corpus_bytes,
        r.dict_bytes,
        output,
    });
}

/// Inspect-style listing of a query selection, grouped by the file each
/// record came from so a cross-service trace reads as its per-service
/// segments. An empty selection prints the no-records summary.
pub fn queryListing(w: *std.Io.Writer, r: @import("query.zig").Result) !void {
    if (r.matches.len == 0) {
        try w.print("no records for trace {f} in {d} file(s) ({d} record(s) scanned)\n", .{
            r.target, r.files, r.scanned,
        });
        return;
    }

    try w.print("Trace: {f}\n", .{r.target});
    try w.print("[QURY] {d} record(s) from {d} of {d} file(s) ({d} scanned)\n", .{
        r.matches.len, r.contributor_paths.len, r.files, r.scanned,
    });

    for (r.contributor_paths) |src| {
        var n: usize = 0;
        for (r.matches) |m| {
            if (std.mem.eql(u8, m.source, src)) n += 1;
        }
        try w.print("[FILE] {s} | {d} record(s)\n", .{ src, n });
        for (r.matches) |m| {
            if (!std.mem.eql(u8, m.source, src)) continue;
            // References were validated at load, but a record can still name
            // an event id its own file never declared (torn chunk, salvaged
            // tail) — print the raw id rather than crashing the query.
            if (m.insp.resolveEvent(m.record.event_id)) |res| {
                try w.print("[----] {s} ({d}) via ", .{ res.identifier, m.record.event_id });
                try printLenientDriverLabel(m.insp, w, res.driver_id);
                try w.writeAll("\n");
            } else {
                try w.print("[----] <unresolved> ({d})\n", .{m.record.event_id});
            }
            try w.print("[    ] {s}\n", .{m.record.data});
            try w.print("[    ] {s}\n", .{m.record.properties});
        }
    }
}

fn printLenientDriverLabel(insp: *const Inspection, w: *std.Io.Writer, driver_id: u16) !void {
    if (insp.findDriver(driver_id)) |drv| {
        try w.print("{s}.{s} = {d}", .{ drv.type, drv.name, driver_id });
    } else {
        try w.print("<unknown driver {d}>", .{driver_id});
    }
}

pub fn queryWriteSummary(
    w: *std.Io.Writer,
    output: []const u8,
    r: @import("query.zig").Result,
    size: usize,
) !void {
    try w.print("trace {f}: {d} record(s) from {d} file(s) -> {s} ({d} bytes)\n", .{
        r.target, r.matches.len, r.contributors.len, output, size,
    });
}

pub fn graphSummary(w: *std.Io.Writer, output: []const u8, r: @import("graph.zig").Result) !void {
    try w.print("graphed {d} file(s): {d} record(s), {d} trace(s), {d} client(s), {d} operation tree(s)", .{
        r.files,
        r.records,
        r.traces,
        r.clients,
        r.roots,
    });
    if (r.orphaned != 0) try w.print(" ({d} orphaned record(s) hang off \"?\")", .{r.orphaned});
    try w.print(" -> {s}\n", .{output});
}

comptime {
    metac.refAllDeclsRecursive(@This());
}
