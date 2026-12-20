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
//! SEV2/SEVT, old EVNT and EMT2/EMTA + EDA2/EDAT pairs re-encoded as EVN2
//! chunks (an old file comes out in the wide format; events recorded
//! without payloads stay EMT2), torn chunks salvaged with a warning. ECPT
//! (encrypted payloads) is refused rather than dropped.

const std = @import("std");
const metac = @import("kw-core").meta;

const kwev = @import("../kwev.zig");
const tools = @import("../tools.zig");

const archive = @import("archive.zig");
const inspection = @import("inspection.zig");
const parallel = @import("parallel.zig");
const Inspection = inspection.Inspection;

pub const Options = struct {
    /// null writes plain EVN2 chunks; only zstd (and the degenerate `none`)
    /// are writable — xz/lz4 are rejected with error.UnsupportedCompression.
    compression: ?kwev.structures.CompressionType = null,
    /// Standalone dictionary file produced by `kwev train`, shared via a
    /// LINK chunk (never embedded). Requires compression.
    dict_path: ?[]const u8 = null,
    /// How many EVNC groups compress at once. Each one in flight holds up
    /// to 4 MiB of serialized events plus its compressed copy, so this
    /// bounds the compression memory. null = the CPU count, at most 8.
    parallel_groups: ?usize = null,
    /// When `run` fails because of one input (unreadable, corrupt, its
    /// definitions differ, an unknown event type, an EVNC that does not
    /// expand), this receives that input's path and the error. Untouched
    /// when the failure is not tied to an input (bad options, the output).
    failed_input: ?*FailedInput = null,
};

pub const FailedInput = struct {
    /// Arena-owned (one of `collectInputs`' expanded paths).
    path: []const u8,
    err: anyerror,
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

/// Most uncompressed bytes per EVNC group: a chunk has framing and buffers
/// cap out, so a single unbounded EVNC is only reasonable while it fits.
const max_evnc_uncompressed = 4 * 1024 * 1024;

/// Consolidate `inputs` into `output`.
///
/// Memory: inputs are streamed, never loaded whole. Pass 1 reads every
/// input's definitions (event payloads skipped) and checks they match, so a
/// mismatch fails before anything is written. Pass 2 streams each input's
/// events into `<output>.part`, expanding one EVNC at a time and compressing
/// `parallel_groups` groups at once. Peak use is roughly one input chunk
/// (expanded) plus the groups in flight, whatever the input sizes.
///
/// Allocators: everything taken from `ctx.gpa` is freed before returning,
/// on success and on error. `Result` and `FailedInput` reference only
/// `ctx.arena` memory.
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

    // Pass 1: definitions only. All inputs must describe their events
    // identically.
    const defs = try ctx.arena.alloc(Inspection, files.len);
    for (files, defs, 0..) |path, *insp, i| {
        insp.* = inspection.loadDefs(ctx, path) catch |e| return failInput(opts, path, e);
        if (i != 0) expectSameDefs(&defs[0], insp, path, ctx.diag) catch |e| return failInput(opts, path, e);
    }

    const ref = &defs[0];
    var head = std.ArrayList(kwev.structures.ChunkData).empty;
    try head.append(ctx.arena, .{ .header_a = ref.header.? });
    try head.append(ctx.arena, .{ .drivers = .{ .drivers = ref.drivers } });
    for (ref.etyps.items) |e| try head.append(ctx.arena, .{ .event_type = e });
    for (ref.rophs.items) |r| try head.append(ctx.arena, .{ .route_op_hash = r });
    for (ref.dicts.items) |d| {
        // The LINK emitted below supersedes carried copies of the same
        // dictionary (e.g. re-consolidating an archive that linked it):
        // embedding it too would defeat the shared-dictionary point.
        if (dict != null and d.id == dict.?.id) continue;
        try head.append(ctx.arena, .{ .dict = d });
    }

    if (opts.dict_path) |p| {
        // The dictionary is shared via LINK, never embedded — rel links
        // resolve relative to the linking file, so store the path relative
        // to where the OUTPUT lives (or absolute if given absolute).
        if (std.fs.path.isAbsolute(p)) {
            try head.append(ctx.arena, .{ .link = .{ .abs = p } });
        } else {
            const out_dir = std.fs.path.dirname(output) orelse ".";
            const cwd_path = try std.process.currentPathAlloc(ctx.io, ctx.arena);
            const rel = try std.fs.path.relativeAlloc(ctx.arena, cwd_path, null, out_dir, p);
            try head.append(ctx.arena, .{ .link = .{ .rel = rel } });
        }
    }

    // Pass 2: stream the events into the output.
    const out_buf = try ctx.gpa.alloc(u8, 64 * 1024);
    defer ctx.gpa.free(out_buf);
    var out: archive.ArchiveWriter = undefined;
    try out.create(ctx.arena, ctx.io, ctx.dir, output, out_buf);
    errdefer out.abort();

    try out.writer.writeMagic();
    for (head.items) |c| try out.writer.writeChunk(c);

    var sink = EventSink{
        .gpa = ctx.gpa,
        .io = ctx.io,
        .out = &out.writer,
        .compression = opts.compression,
        .dict = dict,
        .width = opts.parallel_groups orelse @min(8, std.Thread.getCpuCount() catch 1),
        .group = .init(ctx.gpa),
    };
    defer sink.deinit();

    var stats = Stats{};
    for (files, defs) |path, *insp| {
        streamEvents(ctx, path, insp, &sink, &stats) catch |e| {
            if (sink.output_failed) return e;
            return failInput(opts, path, e);
        };
    }
    try sink.finish();
    try out.writer.writeChunk(.{ .eof = {} });
    const size = try out.finish();

    return .{
        .files = files,
        .records = stats.records,
        .salvaged = stats.salvaged,
        .bytes_written = @intCast(size),
        .dict = if (dict) |d| .{ .id = d.id, .version = d.version } else null,
    };
}

fn failInput(opts: Options, path: []const u8, e: anyerror) anyerror {
    if (opts.failed_input) |f| f.* = .{ .path = path, .err = e };
    return e;
}

const Stats = struct {
    records: usize = 0,
    salvaged: usize = 0,
};

/// One input's events, chunk by chunk, into the sink. Every chunk is read
/// into (and an EVNC expanded into) a scratch arena reset per chunk; an
/// EMT2 waiting for its payloads keeps its own arena for one more chunk.
fn streamEvents(
    ctx: tools.Ctx,
    path: []const u8,
    insp: *const Inspection,
    sink: *EventSink,
    stats: *Stats,
) !void {
    const file = ctx.dir.openFile(ctx.io, path, .{}) catch |e| {
        try ctx.diag.err("failed to read {s}: {t}", .{ path, e });
        return e;
    };
    defer file.close(ctx.io);
    const buf = try ctx.gpa.alloc(u8, 64 * 1024);
    defer ctx.gpa.free(buf);
    var fr = file.reader(ctx.io, buf);
    var reader = kwev.StreamingReader{ .reader = &fr.interface };

    // Two scratch arenas, used in turn: a pending EMT2 must outlive the read
    // of the chunk after it, so it stays in its arena while the next chunk
    // goes into the other one. Every batch is in the sink (written or
    // serialized) before its iteration ends, so at most two input chunks
    // are live, however many EMT2 chunks follow each other.
    var arenas = [2]std.heap.ArenaAllocator{ .init(ctx.gpa), .init(ctx.gpa) };
    defer for (&arenas) |*s| s.deinit();
    var cur: usize = 0;

    var pairing = kwev.structures.Pairing{};
    while (true) {
        // `arenas[cur]` holds nothing live; a pending EMT2 is in the other.
        if (pairing.pending == null) _ = arenas[cur ^ 1].reset(.{ .retain_with_limit = 2 * max_evnc_uncompressed });
        _ = arenas[cur].reset(.{ .retain_with_limit = 2 * max_evnc_uncompressed });
        const scratch = &arenas[cur];
        const next = reader.next(scratch.allocator()) catch |e| {
            const err = if (e == error.ReadFailed) fr.err orelse e else e;
            try ctx.diag.err("failed to read {s}: {t}", .{ path, err });
            return err;
        };
        const paired = pairing.feed(scratch.allocator(), next) catch |e| return inspection.pairingError(ctx, path, e);
        if (paired) |b| try addBatch(ctx, path, insp, sink, stats, scratch.allocator(), b.records, true, b.payloads);
        const chunk = next orelse break;
        switch (chunk) {
            .event => |e| try addBatch(ctx, path, insp, sink, stats, scratch.allocator(), e.events, true, .present),
            .streamed_event => |s| try addBatch(ctx, path, insp, sink, stats, scratch.allocator(), s.records, s.sealed, .present),
            .evnc => |e| {
                const d: ?[]const u8 = if (e.dictionary_id == 0)
                    null
                else
                    insp.findDict(e.dictionary_id, e.dictionary_version) orelse {
                        try ctx.diag.err("{s}: EVNC references unknown dictionary {d} (version {d})", .{
                            path, e.dictionary_id, e.dictionary_version,
                        });
                        return error.UnknownDictionary;
                    };
                const inner = kwev.compress.expandEvnc(scratch.allocator(), e, d) catch |err| {
                    try ctx.diag.err("{s}: EVNC chunk does not expand: {t}", .{ path, err });
                    return err;
                };
                // The EVNC's chunks pair among themselves.
                var inner_pairing = kwev.structures.Pairing{};
                for (inner) |ic| {
                    const p = inner_pairing.feed(scratch.allocator(), ic) catch |err| return inspection.pairingError(ctx, path, err);
                    if (p) |b| try addBatch(ctx, path, insp, sink, stats, scratch.allocator(), b.records, true, b.payloads);
                    if (ic == .event) try addBatch(ctx, path, insp, sink, stats, scratch.allocator(), ic.event.events, true, .present);
                }
                const p = inner_pairing.feed(scratch.allocator(), null) catch |err| return inspection.pairingError(ctx, path, err);
                if (p) |b| try addBatch(ctx, path, insp, sink, stats, scratch.allocator(), b.records, true, b.payloads);
            },
            else => {},
        }
        // The EMT2 just read is pending: keep its arena, read the next
        // chunk into the other one.
        if (pairing.pending != null) cur ^= 1;
    }
}

/// One source chunk's records: checked against the event types, then one
/// EVN2 chunk per source chunk, split at the u16 count limit (kept from
/// EVNT, so the output grouping does not change). Records recorded without
/// payloads (`.absent`: a lone EMT2) stay EMT2 chunks. Encrypted payloads
/// (an ECPT) are refused: consolidate does not decrypt them, and dropping
/// them would lose them.
fn addBatch(
    ctx: tools.Ctx,
    path: []const u8,
    insp: *const Inspection,
    sink: *EventSink,
    stats: *Stats,
    scratch: std.mem.Allocator,
    records: []const kwev.structures.Event.EventData,
    sealed: bool,
    payloads: kwev.structures.Payloads,
) !void {
    if (payloads == .encrypted) {
        try ctx.diag.err("{s}: an ECPT chunk (encrypted payloads) cannot be repacked; consolidate would lose it", .{path});
        return error.UnsupportedChunk;
    }
    if (records.len == 0) return;
    for (records) |r| {
        if (insp.resolveEvent(r.event_id) == null) {
            try ctx.diag.err("{s}: event references unknown event type {d}", .{ path, r.event_id });
            return error.UnknownEventType;
        }
    }
    if (!sealed) {
        stats.salvaged += records.len;
        try ctx.diag.warn("{s}: torn chunk, salvaged {d} record(s)", .{ path, records.len });
    }
    var rest = records;
    while (rest.len > 0) {
        const n = @min(rest.len, std.math.maxInt(u16));
        try sink.add(try repacked(scratch, rest[0..n], payloads));
        stats.records += n;
        rest = rest[n..];
    }
}

/// The output chunk for records: EVN2, or EMT2 for records without payloads.
pub fn repacked(
    a: std.mem.Allocator,
    records: []const kwev.structures.Event.EventData,
    payloads: kwev.structures.Payloads,
) !kwev.structures.ChunkData {
    switch (payloads) {
        .present => return .{ .event = .{ .events = records } },
        .absent => {
            const events = try a.alloc(kwev.structures.EventMeta.MetadataEvent, records.len);
            for (events, records) |*e, r| e.* = .{ .event_id = r.event_id, .properties = r.properties };
            return .{ .event_meta = .{ .events = events } };
        },
        .encrypted => unreachable,
    }
}

/// Where event chunks go: straight to the output, or (compressed) into
/// groups of at most `max_evnc_uncompressed` serialized bytes, `width` of
/// which compress in parallel before their EVNC chunks are written in
/// order. The grouping rule is the one the in-memory path used, so the
/// output bytes are unchanged.
const EventSink = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    out: *kwev.StreamingWriter,
    compression: ?kwev.structures.CompressionType,
    dict: ?kwev.structures.Dict,
    width: usize,
    /// The group being filled (serialized EVN2 chunks).
    group: std.Io.Writer.Allocating,
    /// Full groups waiting to be compressed.
    ready: std.ArrayList([]u8) = .empty,
    /// The failure came from the output side (writing or compressing), not
    /// from an input.
    output_failed: bool = false,

    fn add(self: *EventSink, chunk: kwev.structures.ChunkData) !void {
        if (self.compression == null) {
            self.out.writeChunk(chunk) catch |e| return self.outputError(e);
            return;
        }
        const len = self.group.written().len;
        if (len != 0 and len + kwev.StreamingWriter.encodedLen(chunk) > max_evnc_uncompressed) {
            try self.sealGroup();
        }
        var w = kwev.StreamingWriter{ .writer = &self.group.writer };
        w.writeChunk(chunk) catch return self.outputError(error.OutOfMemory);
    }

    fn sealGroup(self: *EventSink) !void {
        try self.ready.ensureUnusedCapacity(self.gpa, 1);
        const raw = self.group.toOwnedSlice() catch |e| return self.outputError(e);
        self.ready.appendAssumeCapacity(raw);
        if (self.ready.items.len >= @max(1, self.width)) try self.flushReady();
    }

    fn flushReady(self: *EventSink) !void {
        const raws = self.ready.items;
        defer {
            for (raws) |r| self.gpa.free(r);
            self.ready.clearRetainingCapacity();
        }
        if (raws.len == 0) return;
        const tasks = try self.gpa.alloc(CompressTask, raws.len);
        defer self.gpa.free(tasks);
        for (raws, tasks) |r, *t| t.* = .{
            .raw = r,
            .algo = self.compression.?,
            .dict = self.dict,
            .gpa = self.gpa,
        };
        defer for (tasks) |t| {
            if (t.out) |evnc| self.gpa.free(evnc.compressed_data) else |_| {}
        };
        parallel.forEach(self.io, CompressTask, tasks, compressTask) catch |e| return self.outputError(e);
        for (tasks) |t| {
            const evnc = t.out catch |e| return self.outputError(e);
            self.out.writeChunk(.{ .evnc = evnc }) catch |e| return self.outputError(e);
        }
    }

    fn finish(self: *EventSink) !void {
        if (self.compression == null) return;
        if (self.group.written().len != 0) {
            try self.ready.ensureUnusedCapacity(self.gpa, 1);
            self.ready.appendAssumeCapacity(self.group.toOwnedSlice() catch |e| return self.outputError(e));
        }
        try self.flushReady();
    }

    fn outputError(self: *EventSink, e: anyerror) anyerror {
        self.output_failed = true;
        return e;
    }

    fn deinit(self: *EventSink) void {
        for (self.ready.items) |r| self.gpa.free(r);
        self.ready.deinit(self.gpa);
        self.group.deinit();
    }
};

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
    raw: []const u8,
    algo: kwev.structures.CompressionType,
    dict: ?kwev.structures.Dict,
    /// Thread-safe allocator for the compressed group — the shared arena is
    /// not thread-safe and must never cross into a worker.
    gpa: std.mem.Allocator,
    out: anyerror!kwev.structures.Evnc = error.Unresolved,
};

fn compressTask(t: *CompressTask) void {
    t.out = kwev.compress.compressRaw(
        t.gpa,
        t.raw,
        t.algo,
        if (t.dict) |d| d.id else 0,
        if (t.dict) |d| d.version else 0,
        if (t.dict) |d| d.dictionary else null,
    );
}

// === Tests ===

const testing = std.testing;
const S = kwev.structures;

/// The pre-streaming algorithm, kept as the reference the streaming `run`
/// must match byte for byte: whole inputs loaded, every chunk in memory,
/// one serialization buffer.
fn referenceRun(ctx: tools.Ctx, output: []const u8, inputs: []const []const u8, opts: Options) !Result {
    const dict: ?S.Dict = if (opts.dict_path) |p| try loadDictFile(ctx, p) else null;
    const files = try archive.collectInputs(ctx.arena, ctx.io, ctx.dir, inputs, ctx.diag);
    var reference: ?Inspection = null;
    var chunks = std.ArrayList(S.ChunkData).empty;
    var events = std.ArrayList(S.ChunkData).empty;
    var total_size: usize = 0;
    var total_records: usize = 0;
    var salvaged: usize = 0;
    for (files) |path| {
        total_size += (try ctx.dir.statFile(ctx.io, path, .{})).size;
        const insp = try inspection.loadValidated(ctx, path);
        total_size += insp.expanded_bytes;
        if (reference) |*r| try expectSameDefs(r, &insp, path, ctx.diag) else reference = insp;
        for (insp.batches.items) |b| {
            if (b.payloads == .encrypted) return error.UnsupportedChunk;
            if (b.records.len == 0) continue;
            if (!b.sealed) {
                salvaged += b.records.len;
                try ctx.diag.warn("{s}: torn chunk, salvaged {d} record(s)", .{ path, b.records.len });
            }
            var rest = b.records;
            while (rest.len > 0) {
                const n = @min(rest.len, std.math.maxInt(u16));
                try events.append(ctx.arena, try repacked(ctx.arena, rest[0..n], b.payloads));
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
        if (dict != null and d.id == dict.?.id) continue;
        try chunks.append(ctx.arena, .{ .dict = d });
    }
    if (opts.dict_path) |p| try chunks.append(ctx.arena, .{ .link = .{ .rel = p } });
    if (opts.compression) |algo| {
        var start_idx: usize = 0;
        var group_size: usize = 0;
        for (events.items, 0..) |ec, idx| {
            const chunk_size: usize = @intCast(kwev.StreamingWriter.encodedLen(ec));
            if (group_size != 0 and group_size + chunk_size > max_evnc_uncompressed) {
                try chunks.append(ctx.arena, .{ .evnc = try compressGroup(ctx, events.items[start_idx..idx], algo, dict) });
                start_idx = idx;
                group_size = 0;
            }
            group_size += chunk_size;
        }
        if (start_idx < events.items.len) {
            try chunks.append(ctx.arena, .{ .evnc = try compressGroup(ctx, events.items[start_idx..], algo, dict) });
        }
    } else {
        try chunks.appendSlice(ctx.arena, events.items);
    }
    const size = try archive.writeArchive(ctx.arena, ctx.io, ctx.dir, output, chunks.items, total_size + 64 * 1024);
    return .{
        .files = files,
        .records = total_records,
        .salvaged = salvaged,
        .bytes_written = size,
        .dict = if (dict) |d| .{ .id = d.id, .version = d.version } else null,
    };
}

fn compressGroup(ctx: tools.Ctx, group: []const S.ChunkData, algo: S.CompressionType, dict: ?S.Dict) !S.Evnc {
    return kwev.compress.compressChunks(
        ctx.arena,
        group,
        algo,
        if (dict) |d| d.id else 0,
        if (dict) |d| d.version else 0,
        if (dict) |d| d.dictionary else null,
    );
}

const test_header: S.ChunkData = .{ .header_a = .{
    .version = 1,
    .min_version = 1,
    .conf_by = "HDRA".*,
    .client_name = "test-client",
    .client_version = 3,
    .min_client_version = 2,
} };
const test_drivers: S.ChunkData = .{ .drivers = .{ .drivers = &.{
    .{ .name = "proc", .type = "ProcDriver" },
    .{ .name = "net", .type = "NetDriver" },
} } };
const test_etyps = [_]S.ChunkData{
    .{ .event_type = .{ .driver_id = 1, .mappings = &.{.{ .value = 2, .identifier = "net_up" }} } },
    .{ .event_type = .{ .driver_id = 0, .mappings = &.{
        .{ .value = 0, .identifier = "started" },
        .{ .value = 1, .identifier = "stopped" },
    } } },
};
const test_roph: S.ChunkData = .{ .route_op_hash = .{ .driver_id = 0, .mappings = &.{
    .{ .hash = 0x07CA1195, .identifier = "heartbeat_tick" },
} } };

/// Records of roughly `size` bytes each, event ids cycling over 0..2.
fn makeRecords(a: std.mem.Allocator, rand: std.Random, n: usize, size: usize) ![]S.Event.EventData {
    const out = try a.alloc(S.Event.EventData, n);
    for (out, 0..) |*r, i| {
        const data = try a.alloc(u8, rand.uintAtMost(usize, size));
        // Compressible but not trivially: a few distinct letters.
        for (data) |*b| b.* = 'a' + rand.uintLessThan(u8, 6);
        r.* = .{
            .event_id = @intCast(i % 3),
            .data = data,
            .properties = try a.print(".{{.n={d}}}", .{i}),
        };
    }
    return out;
}

fn salt(seed: u8) [32]u8 {
    var s_: [32]u8 = undefined;
    for (&s_, 0..) |*b, i| b.* = seed +% @as(u8, @intCast(i)) | 1;
    return s_;
}

fn writeInput(dir: std.Io.Dir, a: std.mem.Allocator, name: []const u8, chunks: []const S.ChunkData) !void {
    var size: usize = 4 + 16;
    for (chunks) |c| size += @intCast(kwev.StreamingWriter.encodedLen(c));
    const buf = try a.alloc(u8, size);
    var w = std.Io.Writer.fixed(buf);
    var writer = kwev.Writer{ .writer = &w };
    const n = try writer.writeAll(chunks);
    try dir.writeFile(testing.io, .{ .sub_path = name, .data = buf[0..n] });
}

/// `records` as an EMT2 chunk and the EDA2 chunk paired with it.
fn splitPair(a: std.mem.Allocator, records: []const S.Event.EventData) ![2]S.ChunkData {
    const metas = try a.alloc(S.EventMeta.MetadataEvent, records.len);
    const datas = try a.alloc(S.EventPayloads.Payload, records.len);
    for (records, metas, datas) |r, *m, *d| {
        m.* = .{ .event_id = r.event_id, .properties = r.properties };
        d.* = .{ .data = r.data };
    }
    return .{ .{ .event_meta = .{ .events = metas } }, .{ .event_payloads = .{ .payloads = datas } } };
}

/// A recorder-shaped input: definitions (in `order` so sorting matters),
/// then EVNT / EMT2 + EDA2 / a lone EMT2 / EVNC / SEVT event chunks.
fn writeTypicalInput(dir: std.Io.Dir, a: std.mem.Allocator, name: []const u8, rand: std.Random, records_per_chunk: usize, record_size: usize) !void {
    var chunks = std.ArrayList(S.ChunkData).empty;
    try chunks.append(a, test_header);
    try chunks.append(a, test_drivers);
    if (rand.boolean()) {
        try chunks.appendSlice(a, &test_etyps);
    } else {
        try chunks.append(a, test_etyps[1]);
        try chunks.append(a, test_etyps[0]);
    }
    try chunks.append(a, test_roph);
    try chunks.append(a, .{ .event = .{ .events = try makeRecords(a, rand, records_per_chunk, record_size) } });
    try chunks.appendSlice(a, &try splitPair(a, try makeRecords(a, rand, records_per_chunk / 3, record_size)));
    try chunks.append(a, (try splitPair(a, try makeRecords(a, rand, 4, record_size)))[0]);
    const inner_pair = try splitPair(a, try makeRecords(a, rand, records_per_chunk / 3, record_size));
    const inner = [_]S.ChunkData{
        .{ .event = .{ .events = try makeRecords(a, rand, records_per_chunk, record_size) } },
        inner_pair[0],
        inner_pair[1],
        .{ .event = .{ .events = try makeRecords(a, rand, records_per_chunk / 2, record_size) } },
    };
    try chunks.append(a, .{ .evnc = try kwev.compress.compressChunks(a, &inner, .zstd, 0, 0, null) });
    try chunks.append(a, .{ .event = .{ .events = &.{} } });
    try chunks.append(a, .{ .streamed_event = .{
        .salt = salt(3),
        .records = try makeRecords(a, rand, records_per_chunk, record_size),
    } });
    try writeInput(dir, a, name, chunks.items);
}

const Run = struct {
    result: Result,
    bytes: []const u8,
    diag: []const tools.Diagnostics.Message,
};

fn doRun(
    comptime f: anytype,
    dir: std.Io.Dir,
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    output: []const u8,
    inputs: []const []const u8,
    opts: Options,
) !Run {
    const diag = try arena.create(tools.Diagnostics);
    diag.* = .init(arena);
    const ctx = tools.Ctx{ .arena = arena, .gpa = gpa, .io = testing.io, .dir = dir, .diag = diag };
    const result = try f(ctx, output, inputs, opts);
    return .{
        .result = result,
        .bytes = try dir.readFileAlloc(testing.io, output, arena, .unlimited),
        .diag = diag.messages.items,
    };
}

fn expectSameRun(e: Run, a: Run) !void {
    try testing.expectEqualSlices(u8, e.bytes, a.bytes);
    try testing.expectEqual(e.result.records, a.result.records);
    try testing.expectEqual(e.result.salvaged, a.result.salvaged);
    try testing.expectEqual(e.result.bytes_written, a.result.bytes_written);
    try testing.expectEqual(e.result.files.len, a.result.files.len);
    for (e.result.files, a.result.files) |x, y| try testing.expectEqualStrings(x, y);
    try testing.expectEqual(e.diag.len, a.diag.len);
    for (e.diag, a.diag) |x, y| {
        try testing.expectEqual(x.severity, y.severity);
        try testing.expectEqualStrings(x.text, y.text);
    }
}

test "streaming run matches the in-memory algorithm byte for byte" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var prng = std.Random.DefaultPrng.init(7);
    const rand = prng.random();

    try tmp.dir.createDirPath(testing.io, "in");
    try writeTypicalInput(tmp.dir, a, "in/a.kwev", rand, 40, 120);
    try writeTypicalInput(tmp.dir, a, "in/b.kwev", rand, 25, 300);
    // A torn SEVT tail (cut mid-record) to exercise salvage.
    {
        var chunks = [_]S.ChunkData{
            test_header,                                                                              test_drivers, test_etyps[0], test_etyps[1], test_roph,
            .{ .streamed_event = .{ .salt = salt(9), .records = try makeRecords(a, rand, 10, 50) } },
        };
        var size: usize = 4;
        for (chunks) |c| size += @intCast(kwev.StreamingWriter.encodedLen(c));
        const buf = try a.alloc(u8, size);
        var w = std.Io.Writer.fixed(buf);
        var writer = kwev.Writer{ .writer = &w };
        _ = try writer.writeAll(&chunks);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "in/c.kwev.part", .data = buf[0 .. size - 60] });
    }

    for ([_]?S.CompressionType{ null, .none, .zstd }) |compression| {
        for ([_]?usize{ 1, 3, null }) |width| {
            const opts = Options{ .compression = compression, .parallel_groups = width };
            const old = try doRun(referenceRun, tmp.dir, a, a, "old.kwev", &.{"in"}, opts);
            const new = try doRun(run, tmp.dir, a, testing.allocator, "new.kwev", &.{"in"}, opts);
            try expectSameRun(old, new);
            try testing.expect(new.result.salvaged > 0);
        }
    }
}

test "streaming run matches across several EVNC groups" {
    // ~11 MiB of events: three 4 MiB groups, compressed 2 at a time.
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var prng = std.Random.DefaultPrng.init(11);
    const rand = prng.random();

    try tmp.dir.createDirPath(testing.io, "in");
    for ([_][]const u8{ "in/1.kwev", "in/2.kwev", "in/3.kwev" }) |name| {
        try writeTypicalInput(tmp.dir, a, name, rand, 2000, 1200);
    }
    for ([_]?usize{ 1, 2 }) |width| {
        const opts = Options{ .compression = .zstd, .parallel_groups = width };
        const old = try doRun(referenceRun, tmp.dir, a, a, "old.kwev", &.{"in"}, opts);
        const new = try doRun(run, tmp.dir, a, testing.allocator, "new.kwev", &.{"in"}, opts);
        try expectSameRun(old, new);
    }
}

test "streaming run keeps gpa memory bounded" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var prng = std.Random.DefaultPrng.init(13);
    const rand = prng.random();

    try tmp.dir.createDirPath(testing.io, "in");
    var total: u64 = 0;
    for ([_][]const u8{ "in/1.kwev", "in/2.kwev", "in/3.kwev", "in/4.kwev" }) |name| {
        try writeTypicalInput(tmp.dir, a, name, rand, 3000, 1500);
        total += (try tmp.dir.statFile(testing.io, name, .{})).size;
    }

    var peak = PeakAllocator{ .child = testing.allocator };
    const new = try doRun(run, tmp.dir, a, peak.allocator(), "new.kwev", &.{"in"}, .{
        .compression = .zstd,
        .parallel_groups = 2,
    });
    try testing.expect(new.result.records > 0);
    // Two groups in flight (raw + compressed bound each) plus one input
    // chunk and buffers — well under the input total, independent of it.
    try testing.expect(total > 16 * 1024 * 1024);
    try testing.expect(peak.peak.load(.monotonic) < 24 * 1024 * 1024);
    try testing.expectEqual(@as(usize, 0), peak.current.load(.monotonic));
}

test "streaming run keeps gpa memory bounded across consecutive payload-less EMT2 chunks" {
    // Each EMT2 waits for the chunk after it; a run of them must not keep
    // the earlier ones alive. Inputs of 128 and 1024 EMT2 chunks (one
    // 32 KiB record each) peak alike, records in order.
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const props_len = 32 * 1024;
    const filler = try a.alloc(u8, props_len);
    @memset(filler, 'p');
    var peaks: [2]usize = undefined;
    for ([_]usize{ 128, 1024 }, &peaks) |n, *peak_out| {
        var chunks = std.ArrayList(S.ChunkData).empty;
        try chunks.appendSlice(a, &.{ test_header, test_drivers, test_etyps[0], test_etyps[1] });
        for (0..n) |i| {
            const props = try a.dupe(u8, filler);
            _ = try std.fmt.bufPrint(props, "{d:0>8}", .{i});
            const ev = try a.alloc(S.EventMeta.MetadataEvent, 1);
            ev[0] = .{ .event_id = @intCast(i % 2), .properties = props };
            try chunks.append(a, .{ .event_meta = .{ .events = ev } });
        }
        try writeInput(tmp.dir, a, "meta.kwev", chunks.items);
        try testing.expect((try tmp.dir.statFile(testing.io, "meta.kwev", .{})).size > n * props_len);

        for ([_]?S.CompressionType{ null, .zstd }) |compression| {
            var peak = PeakAllocator{ .child = testing.allocator };
            const out = try doRun(run, tmp.dir, a, peak.allocator(), "out.kwev", &.{"meta.kwev"}, .{
                .compression = compression,
                .parallel_groups = 1,
            });
            try testing.expectEqual(n, out.result.records);
            try testing.expectEqual(@as(usize, 0), peak.current.load(.monotonic));
            if (compression == null) peak_out.* = peak.peak.load(.monotonic);
            // A compressed group is at most 4 MiB raw, plus its compressed
            // copy: bounded, whatever the run length.
            try testing.expect(peak.peak.load(.monotonic) < 12 * 1024 * 1024);

            // Every record, once, in input order, still without payloads.
            var fixed = std.Io.Reader.fixed(out.bytes);
            var reader = kwev.StreamingReader{ .reader = &fixed };
            var seen: usize = 0;
            while (try reader.next(a)) |c| {
                const inner: []const S.ChunkData = switch (c) {
                    .evnc => |e| try kwev.compress.expandEvnc(a, e, null),
                    else => &.{c},
                };
                for (inner) |ic| switch (ic) {
                    .event_meta => |m| for (m.events) |e| {
                        var want: [8]u8 = undefined;
                        _ = try std.fmt.bufPrint(&want, "{d:0>8}", .{seen});
                        try testing.expectEqualStrings(&want, e.properties[0..8]);
                        try testing.expectEqual(props_len, e.properties.len);
                        try testing.expectEqual(@as(u16, @intCast(seen % 2)), e.event_id);
                        seen += 1;
                    },
                    .event, .event_payloads, .streamed_event => return error.TestUnexpectedResult,
                    else => {},
                };
            }
            try testing.expectEqual(n, seen);
        }
    }
    // Uncompressed, only the input chunks in flight and the I/O buffers
    // are held: the same for 8x the input.
    try testing.expect(peaks[1] < 1024 * 1024);
    try testing.expect(peaks[1] < peaks[0] + 256 * 1024);
}

test "failures name the input, free all gpa memory and leave no output" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var prng = std.Random.DefaultPrng.init(17);
    const rand = prng.random();

    try tmp.dir.createDirPath(testing.io, "in");
    try writeTypicalInput(tmp.dir, a, "in/a.kwev", rand, 30, 100);
    const good = try tmp.dir.readFileAlloc(testing.io, "in/a.kwev", a, .unlimited);

    const Case = struct { name: []const u8, err: anyerror };
    const cases = [_]Case{
        .{ .name = "in/b-mismatch.kwev", .err = error.DefinitionMismatch },
        .{ .name = "in/b-unknown-event.kwev", .err = error.UnknownEventType },
        .{ .name = "in/b-corrupt.kwev", .err = error.CRCMismatch },
        .{ .name = "in/b-bad-evnc.kwev", .err = error.DecompressionFailed },
    };
    try writeInput(tmp.dir, a, cases[0].name, &.{
        .{ .header_a = .{ .version = 2, .min_version = 1, .conf_by = "HDRA".*, .client_name = "other", .client_version = 1, .min_client_version = 1 } },
        test_drivers,
        test_etyps[0],
        test_etyps[1],
        test_roph,
    });
    try writeInput(tmp.dir, a, cases[1].name, &.{
        test_header,                                                                            test_drivers, test_etyps[0], test_etyps[1], test_roph,
        .{ .event = .{ .events = &.{.{ .event_id = 99, .data = "x", .properties = ".{}" }} } },
    });
    {
        const bad = try a.dupe(u8, good);
        bad[30] ^= 0xFF; // inside the HDRA payload
        try tmp.dir.writeFile(testing.io, .{ .sub_path = cases[2].name, .data = bad });
    }
    try writeInput(tmp.dir, a, cases[3].name, &.{
        test_header,                                                                                                                                 test_drivers, test_etyps[0], test_etyps[1], test_roph,
        .{ .evnc = .{ .compression = .zstd, .dictionary_id = 0, .dictionary_version = 0, .uncompressed_size = 64, .compressed_data = "not zstd" } },
    });

    for (cases) |c| {
        var failed: FailedInput = undefined;
        var diag = tools.Diagnostics.init(a);
        const ctx = tools.Ctx{ .arena = a, .gpa = testing.allocator, .io = testing.io, .dir = tmp.dir, .diag = &diag };
        try testing.expectError(c.err, run(ctx, "out.kwev", &.{ "in/a.kwev", c.name }, .{
            .compression = .zstd,
            .failed_input = &failed,
        }));
        try testing.expectEqualStrings(c.name, failed.path);
        try testing.expectEqual(c.err, failed.err);
        try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "out.kwev", .{}));
        try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "out.kwev.part", .{}));
    }

    // A missing input is named too.
    var failed: FailedInput = undefined;
    var diag = tools.Diagnostics.init(a);
    const ctx = tools.Ctx{ .arena = a, .gpa = testing.allocator, .io = testing.io, .dir = tmp.dir, .diag = &diag };
    try testing.expectError(error.FileNotFound, run(ctx, "out.kwev", &.{ "in/a.kwev", "in/missing.kwev" }, .{ .failed_input = &failed }));
    try testing.expectEqualStrings("in/missing.kwev", failed.path);
}

/// Tracks the current and peak bytes held through it (thread-safe: the
/// compression workers allocate concurrently).
const PeakAllocator = struct {
    child: std.mem.Allocator,
    current: std.atomic.Value(usize) = .init(0),
    peak: std.atomic.Value(usize) = .init(0),

    fn allocator(self: *PeakAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn grow(self: *PeakAllocator, n: usize) void {
        const now = self.current.fetchAdd(n, .monotonic) + n;
        _ = self.peak.fetchMax(now, .monotonic);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        const p = self.child.rawAlloc(len, alignment, ra) orelse return null;
        self.grow(len);
        return p;
    }

    fn resize(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(mem, alignment, new_len, ra)) return false;
        self.adjust(mem.len, new_len);
        return true;
    }

    fn remap(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        const p = self.child.rawRemap(mem, alignment, new_len, ra) orelse return null;
        self.adjust(mem.len, new_len);
        return p;
    }

    fn free(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(mem, alignment, ra);
        _ = self.current.fetchSub(mem.len, .monotonic);
    }

    fn adjust(self: *PeakAllocator, old: usize, new: usize) void {
        if (new > old) self.grow(new - old) else _ = self.current.fetchSub(old - new, .monotonic);
    }
};

comptime {
    metac.refAllDeclsRecursive(@This());
}

// An old-format recording (EVNT and SEVT chunks) consolidates into wide
// chunks only; graph, dump and render read both forms the same.

const old_format = @import("../old_format.zig");
const correlation = @import("kw-core").correlation;

/// The chunk names of a file, walking its framing (SEV2/SEVT chunks are
/// not expected here).
fn chunkNames(a: std.mem.Allocator, bytes: []const u8) ![]const []const u8 {
    var names = std.ArrayList([]const u8).empty;
    try testing.expectEqualStrings("KWEV", bytes[0..4]);
    var at: usize = 4;
    while (at < bytes.len) {
        const name = bytes[at..][0..4];
        try names.append(a, name);
        if (std.mem.eql(u8, name, "EOF!")) break;
        const size = std.mem.readInt(u64, bytes[at + 4 ..][0..8], .big);
        at += 12 + @as(usize, @intCast(size)) + 4;
    }
    return names.items;
}

fn cidProps(a: std.mem.Allocator, parent: u24, span: u24, op: u32) ![]const u8 {
    const cid = correlation.CorrelationID{
        .timestamp = 0x0102030405060708,
        .version = 1,
        .root_op_id = 0x07CA1195,
        .user_id = 7,
        .flags = 0,
        .entropy = 0xDEADBEEF,
        .parent_span_id = parent,
        .current_op_id = op,
        .span_id = span,
    };
    return a.print(".{{.correlation_id=\"{f}\"}}", .{cid});
}

test "consolidate repacks an old-format file into wide chunks; graph, dump and render read both" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const evnt_records = [_]S.Event.EventData{
        .{ .event_id = 0, .data = ".{.n=1}", .properties = try cidProps(a, 0, 1, 0x07CA1195) },
        .{ .event_id = 1, .data = ".{.n=2}", .properties = try cidProps(a, 1, 2, 0xA79E4417) },
    };
    const sevt_records = [_]S.Event.EventData{
        .{ .event_id = 2, .data = ".{.n=3}", .properties = try cidProps(a, 2, 3, 0x11111111) },
        .{ .event_id = 0, .data = ".{.n=4}", .properties = ".{}" },
    };
    const chunks = [_]S.ChunkData{
        test_header,
        test_drivers,
        test_etyps[0],
        test_etyps[1],
        test_roph,
        .{ .event = .{ .events = &evnt_records } },
        .{ .streamed_event = .{ .salt = salt(5), .records = &sevt_records } },
    };
    const old_bytes = try old_format.file(a, &chunks);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "old.kwev", .data = old_bytes });
    try testing.expect(std.mem.find(u8, old_bytes, "EVNT") != null);
    try testing.expect(std.mem.find(u8, old_bytes, "SEVT") != null);
    // The same recording in the new format.
    try writeInput(tmp.dir, a, "new.kwev", &chunks);

    for ([_]?S.CompressionType{ null, .zstd }) |compression| {
        const out = try doRun(run, tmp.dir, a, testing.allocator, "out.kwev", &.{"old.kwev"}, .{ .compression = compression });
        try testing.expectEqual(@as(usize, 4), out.result.records);

        // Only wide event chunks in the output.
        const names = try chunkNames(a, out.bytes);
        for (names) |n| {
            for ([_][]const u8{ "EVNT", "EMTA", "EDAT", "SEVT" }) |old| {
                try testing.expect(!std.mem.eql(u8, n, old));
            }
        }
        const event_chunk = if (compression == null) "EVN2" else "EVNC";
        var found = false;
        for (names) |n| found = found or std.mem.eql(u8, n, event_chunk);
        try testing.expect(found);
        if (compression != null) {
            // The EVNC holds EVN2 chunks.
            const read = try archive.readChunks(a, testing.io, tmp.dir, "out.kwev");
            for (read) |c| if (c == .evnc) {
                const raw = try kwev.compress.zstdDecompress(a, c.evnc.compressed_data, c.evnc.uncompressed_size, null);
                try testing.expectEqualStrings("EVN2", raw[0..4]);
                try testing.expect(std.mem.find(u8, raw, "EVNT") == null);
            };
        }

        // The records survive, in order.
        var load_diag = tools.Diagnostics.init(a);
        const insp = try inspection.loadValidated(.{ .arena = a, .gpa = a, .io = testing.io, .dir = tmp.dir, .diag = &load_diag }, "out.kwev");
        var all = std.ArrayList(S.Event.EventData).empty;
        for (insp.batches.items) |b| try all.appendSlice(a, b.records);
        const expected = [_]S.Event.EventData{ evnt_records[0], evnt_records[1], sevt_records[0], sevt_records[1] };
        try testing.expectEqual(expected.len, all.items.len);
        for (expected, all.items) |e, r| {
            try testing.expectEqual(e.event_id, r.event_id);
            try testing.expectEqualStrings(e.data, r.data);
            try testing.expectEqualStrings(e.properties, r.properties);
        }

        // graph: the old file and its consolidation give the same graph.
        // (The arena is thread-safe, so it can serve as the workers' gpa.)
        var diag = tools.Diagnostics.init(a);
        const ctx = tools.Ctx{ .arena = a, .gpa = a, .io = testing.io, .dir = tmp.dir, .diag = &diag };
        const g_old = try tools.graph.run(ctx, &.{"old.kwev"});
        const g_out = try tools.graph.run(ctx, &.{"out.kwev"});
        try testing.expectEqual(@as(usize, 4), g_old.records);
        try testing.expectEqual(@as(usize, 1), g_old.uncorrelated);
        try testing.expectEqual(@as(usize, 1), g_old.traces);
        try testing.expectEqual(g_old.records, g_out.records);
        try testing.expectEqual(g_old.traces, g_out.traces);
        try testing.expectEqualStrings(g_old.dot, g_out.dot);
    }

    // dump + render: the old file and the same chunks written new render
    // the same listing, and so does inspect.
    var renders: [2][]const u8 = undefined;
    var inspects: [2][]const u8 = undefined;
    for ([_][]const u8{ "old.kwev", "new.kwev" }, &renders, &inspects) |name, *r, *i| {
        var listing = std.Io.Writer.Allocating.init(a);
        try tools.render.dump(&listing.writer, try tools.dump.run(a, testing.io, tmp.dir, name));
        r.* = listing.written();

        var diag = tools.Diagnostics.init(a);
        const ctx = tools.Ctx{ .arena = a, .gpa = a, .io = testing.io, .dir = tmp.dir, .diag = &diag };
        const insp = try inspection.inspect(ctx, name);
        var text = std.Io.Writer.Allocating.init(a);
        try tools.render.inspection(&text.writer, &insp, "f");
        i.* = text.written();
    }
    try testing.expectEqualStrings(renders[0], renders[1]);
    try testing.expectEqualStrings(inspects[0], inspects[1]);
    try testing.expect(std.mem.find(u8, renders[0], ".{.n=3}") != null);
}

test "split recordings (EMT2 + EDA2, EMTA + EDAT, inside EVNC too) graph, render and consolidate like combined ones" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const recs = [_]S.Event.EventData{
        .{ .event_id = 0, .data = ".{.n=1}", .properties = try cidProps(a, 0, 1, 0x07CA1195) },
        .{ .event_id = 1, .data = ".{.n=2}", .properties = try cidProps(a, 1, 2, 0xA79E4417) },
        .{ .event_id = 2, .data = ".{.n=3}", .properties = ".{}" },
    };
    const defs = [_]S.ChunkData{ test_header, test_drivers, test_etyps[0], test_etyps[1], test_roph };
    const pair = try splitPair(a, &recs);
    var old_pair_buf: [1024]u8 = undefined;
    var old_pair = std.Io.Writer.fixed(&old_pair_buf);
    for (pair) |c| try old_format.writeChunk(&old_pair, c);

    try writeInput(tmp.dir, a, "combined.kwev", &(defs ++ [_]S.ChunkData{.{ .event = .{ .events = &recs } }}));
    try writeInput(tmp.dir, a, "split-wide.kwev", &(defs ++ pair));
    const old_bytes = try old_format.file(a, &(defs ++ pair));
    try testing.expect(std.mem.find(u8, old_bytes, "EMTA") != null and std.mem.find(u8, old_bytes, "EDAT") != null);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "split-old.kwev", .data = old_bytes });
    try writeInput(tmp.dir, a, "evnc-wide.kwev", &(defs ++ [_]S.ChunkData{
        .{ .evnc = try kwev.compress.compressChunks(a, &pair, .zstd, 0, 0, null) },
    }));
    try writeInput(tmp.dir, a, "evnc-old.kwev", &(defs ++ [_]S.ChunkData{
        .{ .evnc = try kwev.compress.compressRaw(a, old_pair.buffered(), .zstd, 0, 0, null) },
    }));

    var diag = tools.Diagnostics.init(a);
    const ctx = tools.Ctx{ .arena = a, .gpa = a, .io = testing.io, .dir = tmp.dir, .diag = &diag };
    const g_ref = try tools.graph.run(ctx, &.{"combined.kwev"});
    try testing.expectEqual(@as(usize, 3), g_ref.records);
    const i_ref = try inspection.inspect(ctx, "combined.kwev");
    var r_ref = std.Io.Writer.Allocating.init(a);
    try tools.render.inspection(&r_ref.writer, &i_ref, "f");

    var c_ref: [2][]const u8 = undefined;
    for ([_]?S.CompressionType{ null, .zstd }, &c_ref) |compression, *c| {
        c.* = (try doRun(run, tmp.dir, a, testing.allocator, "combined-out.kwev", &.{"combined.kwev"}, .{ .compression = compression })).bytes;
    }
    const target = (try inspection.recordCid(a, recs[0].properties)).?;
    const q_ref = try tools.query.run(ctx, target, &.{"combined.kwev"});
    try testing.expectEqual(@as(usize, 2), q_ref.matches.len);
    _ = try tools.query.writeArchive(ctx, &q_ref, "q-ref.kwev");
    const q_ref_bytes = try tmp.dir.readFileAlloc(testing.io, "q-ref.kwev", a, .unlimited);

    for ([_][]const u8{ "split-wide.kwev", "split-old.kwev", "evnc-wide.kwev", "evnc-old.kwev" }) |name| {
        errdefer std.debug.print("input: {s}\n", .{name});
        // graph: the same records, ids, properties, payloads.
        const g = try tools.graph.run(ctx, &.{name});
        try testing.expectEqual(g_ref.records, g.records);
        try testing.expectEqualStrings(g_ref.dot, g.dot);
        // inspect/render: the same listing, payloads paired.
        const insp = try inspection.inspect(ctx, name);
        var r = std.Io.Writer.Allocating.init(a);
        try tools.render.inspection(&r.writer, &insp, "f");
        try testing.expectEqualStrings(r_ref.written(), r.written());
        // dump: expands and lists the payloads.
        var listing = std.Io.Writer.Allocating.init(a);
        try tools.render.dump(&listing.writer, try tools.dump.run(a, testing.io, tmp.dir, name));
        try testing.expect(std.mem.find(u8, listing.written(), "cannot expand") == null);
        try testing.expect(std.mem.find(u8, listing.written(), ".{.n=2}") != null);
        // consolidate: repacked into EVN2, byte for byte the combined input's output.
        for ([_]?S.CompressionType{ null, .zstd }, c_ref) |compression, expected| {
            const out = try doRun(run, tmp.dir, a, testing.allocator, "out.kwev", &.{name}, .{ .compression = compression });
            try testing.expectEqual(@as(usize, 3), out.result.records);
            try testing.expectEqualSlices(u8, expected, out.bytes);
        }
        // query: the same trace, written out the same.
        const q = try tools.query.run(ctx, target, &.{name});
        _ = try tools.query.writeArchive(ctx, &q, "q.kwev");
        try testing.expectEqualSlices(u8, q_ref_bytes, try tmp.dir.readFileAlloc(testing.io, "q.kwev", a, .unlimited));
    }
    const names = try chunkNames(a, c_ref[0]);
    for (names) |n| {
        for ([_][]const u8{ "EVNT", "EMTA", "EDAT", "EMT2", "EDA2", "SEVT" }) |other| {
            try testing.expect(!std.mem.eql(u8, n, other));
        }
    }
}

test "consolidate keeps payload-less EMT2 events as EMT2 and refuses ECPT rather than drop it" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const meta: S.ChunkData = .{ .event_meta = .{ .events = &.{
        .{ .event_id = 0, .properties = try cidProps(a, 0, 1, 0x07CA1195) },
        .{ .event_id = 1, .properties = ".{.a=2}" },
    } } };
    const defs = [_]S.ChunkData{ test_header, test_drivers, test_etyps[0], test_etyps[1] };
    // EMTA (old) with nothing after it: recorded without payloads.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "meta.kwev", .data = try old_format.file(a, &(defs ++ [_]S.ChunkData{meta})) });
    const out = try doRun(run, tmp.dir, a, testing.allocator, "out.kwev", &.{"meta.kwev"}, .{});
    try testing.expectEqual(@as(usize, 2), out.result.records);
    const names = try chunkNames(a, out.bytes);
    var emt2: usize = 0;
    for (names) |n| {
        try testing.expect(!std.mem.eql(u8, n, "EMTA") and !std.mem.eql(u8, n, "EVN2"));
        if (std.mem.eql(u8, n, "EMT2")) emt2 += 1;
    }
    try testing.expectEqual(@as(usize, 1), emt2);

    // EMT2 + ECPT: the tools read the properties; consolidate refuses.
    try writeInput(tmp.dir, a, "ecpt.kwev", &(defs ++ [_]S.ChunkData{
        meta,
        .{ .ecpt = .{ .key_id = @splat(1), .nonce = @splat(2), .encrypted_data = "sealed", .auth_tag = @splat(3) } },
    }));
    var diag = tools.Diagnostics.init(a);
    const ctx = tools.Ctx{ .arena = a, .gpa = testing.allocator, .io = testing.io, .dir = tmp.dir, .diag = &diag };
    var failed: FailedInput = undefined;
    for ([_]?S.CompressionType{ null, .zstd }) |compression| {
        try testing.expectError(error.UnsupportedChunk, run(ctx, "out2.kwev", &.{"ecpt.kwev"}, .{ .compression = compression, .failed_input = &failed }));
        try testing.expectEqualStrings("ecpt.kwev", failed.path);
        try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "out2.kwev", .{}));
    }
    const actx = tools.Ctx{ .arena = a, .gpa = a, .io = testing.io, .dir = tmp.dir, .diag = &diag };
    const insp = try inspection.inspect(actx, "ecpt.kwev");
    var text = std.Io.Writer.Allocating.init(a);
    try tools.render.inspection(&text.writer, &insp, "f");
    try testing.expect(std.mem.find(u8, text.written(), "2 record(s), payloads encrypted") != null);
    // query finds the record but will not write it out without its payload;
    // from the payload-less file it writes an EMT2.
    const target = (try inspection.recordCid(a, meta.event_meta.events[0].properties)).?;
    const q = try tools.query.run(actx, target, &.{"ecpt.kwev"});
    try testing.expectEqual(@as(usize, 1), q.matches.len);
    try testing.expectError(error.UnsupportedChunk, tools.query.writeArchive(actx, &q, "q.kwev"));
    const q_meta = try tools.query.run(actx, target, &.{"meta.kwev"});
    _ = try tools.query.writeArchive(actx, &q_meta, "q-meta.kwev");
    const q_names = try chunkNames(a, try tmp.dir.readFileAlloc(testing.io, "q-meta.kwev", a, .unlimited));
    var q_emt2 = false;
    for (q_names) |n| q_emt2 = q_emt2 or std.mem.eql(u8, n, "EMT2");
    try testing.expect(q_emt2);

    // An EDA2 that follows no EMT2 is an error in every tool.
    try writeInput(tmp.dir, a, "orphan.kwev", &(defs ++ [_]S.ChunkData{
        .{ .event_payloads = .{ .payloads = &.{.{ .data = "x" }} } },
    }));
    try testing.expectError(error.UnpairedPayloads, inspection.inspect(actx, "orphan.kwev"));
    try testing.expectError(error.UnpairedPayloads, run(ctx, "out3.kwev", &.{"orphan.kwev"}, .{}));
}
