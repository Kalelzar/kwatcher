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

//! Loading a kwev file (links resolved) into an `Inspection` and validating
//! its referential integrity — shared by every strict tool.

const std = @import("std");
const metac = @import("kw-core").meta;

const core = @import("kw-core");

const kwev = @import("../kwev.zig");
const tools = @import("../tools.zig");

const archive = @import("archive.zig");
const parallel = @import("parallel.zig");

pub const Inspection = struct {
    header: ?kwev.structures.HeaderA = null,
    /// From the single expected DRVS chunk (index = driver id); any further
    /// DRVS chunk is noted (diagnostics) and ignored.
    drivers: []const kwev.structures.Drivers.Driver = &.{},
    etyps: std.ArrayList(kwev.structures.EventType) = .empty,
    rophs: std.ArrayList(kwev.structures.RouteOpHash) = .empty,
    dicts: std.ArrayList(kwev.structures.Dict) = .empty,
    /// Keys the encrypted payloads use. Not part of what makes two files'
    /// definitions equal: a key says nothing about the events.
    crpts: std.ArrayList(kwev.structures.Crpt) = .empty,
    /// Events from the primary file only; linked files contribute
    /// definitions, not payloads.
    batches: std.ArrayList(Batch) = .empty,
    /// Batch sources in file order, collected during the walk. EVNC
    /// decompression is deferred so independent groups can expand in
    /// parallel; `expandPending` flattens this into `batches`.
    pending: std.ArrayList(BatchSource) = .empty,
    /// Linked definition files that were loaded.
    sources: std.ArrayList([]const u8) = .empty,
    /// Links that were not followed (unsupported kind, depth, read failure).
    skipped: std.ArrayList([]const u8) = .empty,
    /// Total uncompressed bytes expanded out of EVNC chunks — output-size
    /// budgeting must count these on top of the input file sizes.
    expanded_bytes: usize = 0,
    /// Set before `load` for a definitions-only load: files are streamed
    /// instead of read whole, event payloads are skipped (CRC-checked, not
    /// kept), and `batches` stays empty. EVNC dictionary references are
    /// still checked and `expanded_bytes` still counted.
    defs_only: bool = false,

    pub const Batch = struct {
        records: []const kwev.structures.Event.EventData,
        streamed: bool,
        sealed: bool,
        /// What the records' data holds; not `.present` only for records
        /// made from an EMT2 chunk (see `kwev.structures.Pairing`).
        payloads: kwev.structures.Payloads = .present,
    };

    pub const ResolvedEvent = struct {
        driver_id: u16,
        identifier: []const u8,
    };

    pub fn findDriver(self: *const Inspection, driver_id: u16) ?kwev.structures.Drivers.Driver {
        if (driver_id < self.drivers.len) return self.drivers[driver_id];
        return null;
    }

    /// Dictionary for an EVNC reference; version 0 means "latest".
    pub fn findDict(self: *const Inspection, id: u16, version: u16) ?[]const u8 {
        var best: ?kwev.structures.Dict = null;
        for (self.dicts.items) |d| {
            if (d.id != id) continue;
            if (version != 0) {
                if (d.version == version) return d.dictionary;
                continue;
            }
            if (best == null or d.version > best.?.version) best = d;
        }
        return if (best) |b| b.dictionary else null;
    }

    pub fn findCrpt(self: *const Inspection, key_id: [16]u8) ?kwev.structures.Crpt {
        for (self.crpts.items) |k| if (std.mem.eql(u8, &k.key_id, &key_id)) return k;
        return null;
    }

    /// Route operation hash (as carried in correlation ids) -> route id.
    pub fn resolveOp(self: *const Inspection, hash: u32) ?[]const u8 {
        for (self.rophs.items) |roph| {
            for (roph.mappings) |m| {
                if (m.hash == hash) return m.identifier;
            }
        }
        return null;
    }

    pub fn resolveEvent(self: *const Inspection, event_id: u16) ?ResolvedEvent {
        for (self.etyps.items) |etyp| {
            for (etyp.mappings) |m| {
                if (m.value == event_id) {
                    return .{ .driver_id = etyp.driver_id, .identifier = m.identifier };
                }
            }
        }
        return null;
    }
};

pub fn load(
    ctx: tools.Ctx,
    insp: *Inspection,
    path: []const u8,
    primary: bool,
    depth: u8,
) anyerror!void {
    // A missing or unreadable file is a hard error even for linked
    // definition files: without its definitions the events are opaque.
    const read = if (insp.defs_only)
        archive.readChunksStreaming(ctx.arena, ctx.io, ctx.dir, path, true)
    else
        archive.readChunks(ctx.arena, ctx.io, ctx.dir, path);
    const chunks = read catch |e| {
        try ctx.diag.err("failed to read {s}: {t}", .{ path, e });
        return e;
    };
    if (!primary) try insp.sources.append(ctx.arena, path);

    // Records come from the primary file only, so only it is paired.
    const pairs = primary and !insp.defs_only;
    var pairing = kwev.structures.Pairing{};
    for (chunks) |c| {
        if (pairs) {
            const paired = pairing.feed(ctx.arena, c) catch |e| return pairingError(ctx, path, e);
            if (paired) |b| try insp.pending.append(ctx.arena, .{ .direct = pairedBatch(b) });
        }
        switch (c) {
            .header_a => |h| {
                if (insp.header == null) {
                    insp.header = h;
                } else {
                    try ctx.diag.note("extra HDRA chunk in {s} ignored", .{path});
                }
            },
            .drivers => |d| {
                if (insp.drivers.len == 0) {
                    insp.drivers = d.drivers;
                } else {
                    try ctx.diag.note("extra DRVS chunk in {s} ignored", .{path});
                }
            },
            .event_type => |e| try insp.etyps.append(ctx.arena, e),
            .route_op_hash => |r| try insp.rophs.append(ctx.arena, r),
            .dict => |d| try insp.dicts.append(ctx.arena, d),
            .crpt => |k| try insp.crpts.append(ctx.arena, k),
            .evnc => |e| if (primary) {
                const dict: ?[]const u8 = if (e.dictionary_id == 0)
                    null
                else
                    insp.findDict(e.dictionary_id, e.dictionary_version) orelse {
                        try ctx.diag.err("{s}: EVNC references unknown dictionary {d} (version {d})", .{
                            path, e.dictionary_id, e.dictionary_version,
                        });
                        return error.UnknownDictionary;
                    };
                insp.expanded_bytes += e.uncompressed_size;
                if (!insp.defs_only) try insp.pending.append(ctx.arena, .{ .evnc = .{ .chunk = e, .dict = dict } });
            },
            .event => |e| if (primary and !insp.defs_only) {
                try insp.pending.append(ctx.arena, .{ .direct = .{
                    .records = e.events,
                    .streamed = false,
                    .sealed = true,
                } });
            },
            .streamed_event => |s| if (primary and !insp.defs_only) {
                try insp.pending.append(ctx.arena, .{ .direct = .{
                    .records = s.records,
                    .streamed = true,
                    .sealed = s.sealed,
                } });
            },
            // Paired into records above.
            .event_meta, .event_payloads, .ecpt => {},
            .link => |l| switch (l) {
                .rel => |rel| try followLink(ctx, insp, try archive.resolveRelative(ctx.arena, path, rel), depth),
                .abs => |abs| try followLink(ctx, insp, abs, depth),
                .jump => |j| try insp.skipped.append(ctx.arena, try ctx.arena.print(
                    "jump to {s} at offset {d} (unsupported)",
                    .{ j.name, j.offset },
                )),
                .http => |url| try insp.skipped.append(ctx.arena, try ctx.arena.print(
                    "http {s} (unsupported)",
                    .{url},
                )),
            },
            .eof => {},
        }
    }
    if (pairs) {
        const paired = pairing.feed(ctx.arena, null) catch |e| return pairingError(ctx, path, e);
        if (paired) |b| try insp.pending.append(ctx.arena, .{ .direct = pairedBatch(b) });
    }

    if (primary) try expandPending(ctx, insp, path);
}

pub fn pairedBatch(b: kwev.structures.PairedBatch) Inspection.Batch {
    return .{ .records = b.records, .streamed = false, .sealed = true, .payloads = b.payloads };
}

/// Reports a failed EMT2 pairing (KWEV §4.16.6) and returns its error.
pub fn pairingError(ctx: tools.Ctx, path: []const u8, e: kwev.structures.Pairing.Error) anyerror {
    const what: ?[]const u8 = switch (e) {
        error.UnpairedPayloads => "an EDA2/EDAT or ECPT chunk does not follow an EMT2/EMTA chunk",
        error.PayloadCountMismatch => "an EDA2/EDAT chunk holds a different number of payloads than its EMT2/EMTA has events",
        error.OutOfMemory => null,
    };
    if (what) |w| ctx.diag.err("{s}: {s}", .{ path, w }) catch |de| return de;
    return e;
}

const BatchSource = union(enum) {
    direct: Inspection.Batch,
    evnc: PendingEvnc,
};

const PendingEvnc = struct {
    chunk: kwev.structures.Evnc,
    dict: ?[]const u8,
};

const ExpandTask = struct {
    pending: PendingEvnc,
    /// Thread-safe allocator for the expanded data — the shared arena is not
    /// thread-safe and must never cross into a worker.
    gpa: std.mem.Allocator,
    out: anyerror![]const kwev.structures.ChunkData = &.{},
};

fn expandTask(t: *ExpandTask) void {
    t.out = kwev.compress.expandEvnc(t.gpa, t.pending.chunk, t.pending.dict);
}

/// Decompress every pending EVNC group — decompress + inner-chunk parse +
/// CRC per group is independent, so groups fan out on a thread pool — then
/// flatten the ordered sources into `batches`. Each EVNC's chunks are paired
/// on their own (a pair never crosses an EVNC boundary).
fn expandPending(ctx: tools.Ctx, insp: *Inspection, path: []const u8) !void {
    var n: usize = 0;
    for (insp.pending.items) |s| {
        if (s == .evnc) n += 1;
    }
    const expands = try ctx.arena.alloc(ExpandTask, n);
    {
        var i: usize = 0;
        for (insp.pending.items) |s| {
            if (s != .evnc) continue;
            expands[i] = .{ .pending = s.evnc, .gpa = ctx.gpa };
            i += 1;
        }
    }
    try parallel.forEach(ctx.io, ExpandTask, expands, expandTask);

    var i: usize = 0;
    for (insp.pending.items) |s| switch (s) {
        .direct => |b| try insp.batches.append(ctx.arena, b),
        .evnc => {
            const inner = try expands[i].out;
            i += 1;
            var pairing = kwev.structures.Pairing{};
            for (inner) |ic| {
                const paired = pairing.feed(ctx.arena, ic) catch |e| return pairingError(ctx, path, e);
                if (paired) |b| try insp.batches.append(ctx.arena, pairedBatch(b));
                if (ic == .event) try insp.batches.append(ctx.arena, .{
                    .records = ic.event.events,
                    .streamed = false,
                    .sealed = true,
                });
            }
            const paired = pairing.feed(ctx.arena, null) catch |e| return pairingError(ctx, path, e);
            if (paired) |b| try insp.batches.append(ctx.arena, pairedBatch(b));
        },
    };
    insp.pending.clearRetainingCapacity();
}

fn followLink(ctx: tools.Ctx, insp: *Inspection, target: []const u8, depth: u8) anyerror!void {
    if (depth == 0) {
        try ctx.diag.err("link depth limit reached at {s} (link cycle?)", .{target});
        return error.TooManyLinks;
    }
    try load(ctx, insp, target, false, depth - 1);
}

/// Referential integrity every strict command demands: a HDRA must exist,
/// every ETYP/ROPH must reference a known driver, every event record a known
/// event type.
pub fn validateRefs(insp: *const Inspection, path: []const u8, diag: *tools.Diagnostics) !void {
    if (insp.header == null) {
        try diag.err("{s} has no HDRA header, not even via links", .{path});
        return error.MissingHeader;
    }
    for (insp.etyps.items) |etyp| {
        if (insp.findDriver(etyp.driver_id) == null) {
            try diag.err("{s}: ETYP chunk references unknown driver {d}", .{ path, etyp.driver_id });
            return error.UnknownDriver;
        }
    }
    for (insp.rophs.items) |roph| {
        if (insp.findDriver(roph.driver_id) == null) {
            try diag.err("{s}: ROPH chunk references unknown driver {d}", .{ path, roph.driver_id });
            return error.UnknownDriver;
        }
    }
    for (insp.batches.items) |b| {
        for (b.records) |r| {
            if (insp.resolveEvent(r.event_id) == null) {
                try diag.err("{s}: event references unknown event type {d}", .{ path, r.event_id });
                return error.UnknownEventType;
            }
        }
    }
}

/// Load a file with links resolved (depth 4) and validate it — the shape of
/// `kwev inspect`. Definition chunks keep their file order.
pub fn inspect(ctx: tools.Ctx, path: []const u8) !Inspection {
    var insp = Inspection{};
    try load(ctx, &insp, path, true, 4);
    try validateRefs(&insp, path, ctx.diag);
    return insp;
}

/// Loads one input for consolidation: resolve links, sort the definition
/// chunks so definition comparison is chunk-order insensitive, and enforce
/// the same referential integrity `inspect` demands.
pub fn loadValidated(ctx: tools.Ctx, path: []const u8) !Inspection {
    var insp = Inspection{};
    try load(ctx, &insp, path, true, 4);
    sortDefs(&insp);
    try validateRefs(&insp, path, ctx.diag);
    return insp;
}

/// `loadValidated` without the events: definitions (links resolved, sorted)
/// and the HDRA/driver reference checks, read without loading the file
/// whole or expanding any EVNC. Event records are not checked against the
/// event types — there are none in `batches`.
pub fn loadDefs(ctx: tools.Ctx, path: []const u8) !Inspection {
    var insp = Inspection{ .defs_only = true };
    try load(ctx, &insp, path, true, 4);
    sortDefs(&insp);
    try validateRefs(&insp, path, ctx.diag);
    return insp;
}

fn sortDefs(insp: *Inspection) void {
    std.mem.sort(kwev.structures.EventType, insp.etyps.items, {}, etypLessThan);
    std.mem.sort(kwev.structures.RouteOpHash, insp.rophs.items, {}, rophLessThan);
    std.mem.sort(kwev.structures.Dict, insp.dicts.items, {}, dictLessThan);
}

fn etypLessThan(_: void, a: kwev.structures.EventType, b: kwev.structures.EventType) bool {
    return a.driver_id < b.driver_id;
}

fn rophLessThan(_: void, a: kwev.structures.RouteOpHash, b: kwev.structures.RouteOpHash) bool {
    return a.driver_id < b.driver_id;
}

fn dictLessThan(_: void, a: kwev.structures.Dict, b: kwev.structures.Dict) bool {
    if (a.id != b.id) return a.id < b.id;
    return a.version < b.version;
}

/// Pull the correlation id out of a record's zon-encoded properties.
///
/// Returns null when the record carries no usable id (unparseable properties
/// or an unset id) — callers count those as uncorrelated rather than failing.
/// `scratch` is only touched on the slow path; callers reusing an arena
/// across records should reset it between calls.
pub fn recordCid(
    scratch: std.mem.Allocator,
    props: []const u8,
) !?core.correlation.CorrelationID {
    const cid = parseCidFast(props) orelse blk: {
        // Non-canonical properties (foreign writer, extra whitespace): pay
        // for a real zon parse into the wire shape. The correlation id is a
        // hex-64 string on the wire, so the packed struct cannot be the
        // parse target.
        const Wire = struct {
            attempts: u8 = 0,
            correlation_id: []const u8 = "",
        };
        const source = try scratch.dupeSentinel(u8, props, 0);
        var zon_diag: std.zon.parse.Diagnostics = undefined;
        const parsed = std.zon.parse.fromSlice(Wire, .{
            .gpa = scratch,
            .arena = scratch,
            .source = source,
            .diagnostics = &zon_diag,
            .ignore_unknown_fields = true,
        }) catch |e| switch (e) {
            error.ParseZon => return null,
            else => return e,
        };
        break :blk core.correlation.CorrelationID.parse(parsed.correlation_id) orelse return null;
    };
    return if (cid.isUnset()) null else cid;
}

/// Fast path for pulling the correlation id out of the canonical zon the
/// recorder writes (`.{.attempts=N,.correlation_id="<hex-64>"}`): a full zon
/// parse per record dominates graph's runtime on large archives. Anything
/// unexpected returns null and `recordCid` falls back to std.zon.
fn parseCidFast(props: []const u8) ?core.correlation.CorrelationID {
    const marker = ".correlation_id=\"";
    const start = (std.mem.find(u8, props, marker) orelse return null) + marker.len;
    if (props.len < start + 65 or props[start + 64] != '"') return null;
    return core.correlation.CorrelationID.parse(props[start .. start + 64]);
}

test "parseCidFast matches the full parser on canonical properties" {
    const hex = "18cbd2135d8d662d01deed35ec0486915c00cc8ffe30000000deed35ec429238";
    const props = ".{.attempts=0,.correlation_id=\"" ++ hex ++ "\"}";
    const fast = parseCidFast(props).?;
    const slow = core.correlation.CorrelationID.parse(hex).?;
    try std.testing.expectEqual(slow, fast);

    // Truncated id or missing closing quote must fall through to null.
    try std.testing.expectEqual(
        @as(?core.correlation.CorrelationID, null),
        parseCidFast(".{.correlation_id=\"" ++ hex[0..32] ++ "\"}"),
    );
    try std.testing.expectEqual(
        @as(?core.correlation.CorrelationID, null),
        parseCidFast(".{.correlation_id=\"" ++ hex),
    );
    try std.testing.expectEqual(@as(?core.correlation.CorrelationID, null), parseCidFast(".{}"));
}

test "recordCid falls back to a zon parse for non-canonical properties" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const hex = "18cbd2135d8d662d01deed35ec0486915c00cc8ffe30000000deed35ec429238";
    // Whitespace defeats the fast path's exact marker match.
    const props = ".{ .attempts = 0, .correlation_id = \"" ++ hex ++ "\" }";
    const cid = (try recordCid(arena.allocator(), props)).?;
    try std.testing.expectEqual(core.correlation.CorrelationID.parse(hex).?, cid);

    try std.testing.expectEqual(
        @as(?core.correlation.CorrelationID, null),
        try recordCid(arena.allocator(), "not zon at all"),
    );
}

comptime {
    metac.refAllDeclsRecursive(@This());
}
