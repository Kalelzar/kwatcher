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

//! `Tail` follows a KWEV file that another process is still writing (a
//! rolling recorder's SEV2 file, or an old SEVT one) and returns each record
//! as soon as it and its CRC are complete, without waiting for the file to
//! be finished.
//!
//! The recorder (`kwev.append`, KWEV §4.15.5) overwrites the end marker
//! with each new record and writes a fresh marker after it, through a
//! preallocated, zero-filled mapping; a read can see any mix of old and new
//! bytes in the region being written. `Tail` moves past bytes only once
//! they can no longer change:
//! - a framed chunk (LINK, HDRA, DRVS, ...) once its CRC verifies;
//! - a SEV2/SEVT chunk header once a record or end marker after it
//!   verifies with its salt, so a half-written salt is never trusted;
//! - a record once its CRC verifies and the file has room for the end
//!   marker after it. `kwev.append` takes a record back (rewriting the
//!   marker over it) only when that marker does not fit, so a record whose
//!   marker slot lies inside the file is final;
//! - an end marker only once another SEV2/SEVT chunk follows it, and the
//!   marker is still intact when re-read after those bytes.
//! Anything else (a torn or half-written record, a marker being
//! overwritten, the zero-filled tail, a partly written prefix chunk) is
//! "not yet": `next` returns null and the caller asks again later.
//!
//! Waiting is the caller's: `next` never sleeps, blocks or retries until
//! data arrives. Call it again on the caller's own schedule (a timer, a
//! wake-up from elsewhere, a test's sleep); nothing here spins.
//!
//! A live follower cannot tell a stalled writer from a dead one, nor a torn
//! region that will still be completed from one that never will. Once the
//! caller knows the writer is gone (its process exited), `next(..,
//! .final)` reads the rest as a finished file, as `StreamingReader` would
//! (KWEV §4.15.3): the remaining valid records are returned and `end` says
//! whether the last chunk was sealed or torn.
//!
//! Returned slices are allocated with `next`'s allocator; the read window
//! is `init`'s.

const std = @import("std");
const metac = @import("kw-core").meta;
/// CRC-32C; std picks the SSE4.2 instruction when the target has it.
const Crc32c = std.hash.crc.@"CRC-32/ISCSI";
const kwev = @import("structure.zig");
const Reader = @import("reader.zig").Reader;
const StreamingReader = @import("stream_reader.zig").StreamingReader;

pub const Tail = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    file: std.Io.File,
    /// Offset of the first byte not yet returned (or skipped).
    pos: u64 = 0,
    phase: Phase = .magic,
    /// The streamed chunk being followed (phase `.records`).
    stream: Stream = undefined,
    /// How the file ended, once `next` has returned null for good.
    end: ?End = null,
    /// Bytes read from the file; `window.items[win_start..]` are the bytes
    /// at `pos`.
    window: std.ArrayList(u8) = .empty,
    win_start: usize = 0,
    /// The window's read stopped at the end of the file.
    win_eof: bool = false,
    /// The window was read during this `next` call. An older window can
    /// still yield complete items (their bytes never change again), but
    /// "not yet" or "ended" is only decided on fresh bytes.
    win_fresh: bool = false,
    /// The window was read by a `.final` call. Only such a window holds
    /// the finished file: one read while live may hold a record the writer
    /// then took back, which a `.final` parse would accept.
    win_final: bool = false,

    pub const Mode = enum {
        /// The writer may still be appending: what is incomplete is waited for.
        live,
        /// The writer is gone: the file is read as finished.
        final,
    };

    pub const End = enum {
        /// An EOF! chunk ended the file (no streamed chunk).
        eof,
        /// The last SEV2/SEVT chunk ends in a valid end marker.
        sealed,
        /// The last SEV2/SEVT chunk is torn; bytes after its last valid
        /// record are untrusted (KWEV §4.15.3).
        torn,
    };

    /// A SEV2 (`wide`) or SEVT chunk's header.
    pub const Stream = struct {
        salt: [32]u8,
        wide: bool,
    };

    pub const Item = union(enum) {
        /// A framed chunk before the streamed ones (LINK, HDRA, DRVS, ETYP,
        /// event chunks, ...), CRC-checked and parsed. Unknown chunks are
        /// skipped (KWEV §11.2), never returned.
        chunk: kwev.ChunkData,
        /// A SEV2/SEVT chunk starts; its records follow.
        stream: Stream,
        /// One record of the current streamed chunk.
        record: kwev.Event.EventData,
    };

    pub const Error = StreamingReader.Error ||
        std.Io.File.ReadPositionalError ||
        std.Io.File.LengthError;

    const Phase = enum { magic, chunks, records, done };

    const marker_len = 44;
    /// Bytes read per refresh, more when one item needs it.
    const window_len = 64 << 10;
    /// Largest body a valid SEVT record can have (`StreamingReader`'s bound).
    const max_narrow_record_body = 6 + 2 * @as(u64, std.math.maxInt(u16));

    /// Follow `file` from its start. `gpa` holds the read window.
    pub fn init(gpa: std.mem.Allocator, io: std.Io, file: std.Io.File) Tail {
        return .{ .gpa = gpa, .io = io, .file = file };
    }

    pub fn deinit(self: *Tail) void {
        self.window.deinit(self.gpa);
        self.* = undefined;
    }

    /// The next complete item, or null when there is none yet (`.live`) or
    /// the file has ended (`end` is set; always so after `.final`, and
    /// after an EOF! chunk in either mode). Never waits: in `.live`, call
    /// it again later to see what the writer has added since.
    pub fn next(self: *Tail, allocator: std.mem.Allocator, mode: Mode) Error!?Item {
        defer self.win_fresh = false;
        if (mode == .final and !self.win_final and self.phase != .done) try self.load(0, mode);
        while (self.phase != .done) {
            const v = View{
                .bytes = self.window.items[self.win_start..],
                .eof = self.win_eof,
                .mode = mode,
            };
            const step = self.parse(v, allocator) catch |e| {
                // Decided on bytes that may have changed since: look again.
                if (!self.win_fresh) {
                    try self.load(0, mode);
                    continue;
                }
                return e;
            };
            switch (step) {
                .magic => {
                    self.consume(4);
                    self.phase = .chunks;
                },
                .chunk => |c| {
                    self.consume(c.len);
                    return .{ .chunk = c.chunk };
                },
                .skip => |n| self.consume(n),
                .stream => |s| {
                    self.consume(s.len);
                    self.stream = s.stream;
                    self.phase = .records;
                    return .{ .stream = s.stream };
                },
                .record => |r| {
                    self.consume(r.len);
                    return .{ .record = r.record };
                },
                .next_stream => |s| {
                    // The writer overwrites a marker before it writes past
                    // it, so a marker still intact now was not being
                    // overwritten when the bytes after it were read.
                    var marker: [marker_len]u8 = undefined;
                    const n = try self.readAt(&marker, self.pos);
                    if (n == marker_len and std.mem.eql(u8, &marker, v.bytes[0..marker_len])) {
                        self.consume(s.len);
                        self.stream = s.stream;
                        return .{ .stream = s.stream };
                    }
                    if (self.win_fresh) return null;
                    try self.load(0, mode);
                },
                .short => |n| try self.load(n, mode),
                .wait, .ended => {
                    if (!self.win_fresh) {
                        try self.load(0, mode);
                        continue;
                    }
                    if (step == .ended) {
                        self.end = step.ended;
                        self.phase = .done;
                    }
                    return null;
                },
            }
        }
        return null;
    }

    fn consume(self: *Tail, n: usize) void {
        self.pos += n;
        self.win_start += n;
    }

    /// Read the window afresh from `pos`: at least `n` bytes when the file
    /// has them. Bounded by the file's length, so a torn size field cannot
    /// make it allocate what the file does not hold. On an error the window
    /// is dropped (`pos` stays), so the next call reads it again.
    fn load(self: *Tail, n: usize, mode: Mode) Error!void {
        errdefer {
            self.window.items.len = 0;
            self.win_start = 0;
            self.win_eof = false;
            self.win_final = false;
        }
        const want = @max(n, window_len);
        const avail = (try self.file.length(self.io)) -| self.pos;
        const len: usize = @intCast(@min(avail, want));
        try self.window.resize(self.gpa, len);
        const got = try self.readAt(self.window.items, self.pos);
        self.window.items.len = got;
        self.win_start = 0;
        self.win_eof = got < want;
        self.win_fresh = true;
        self.win_final = mode == .final;
    }

    fn readAt(self: *Tail, buf: []u8, offset: u64) Error!usize {
        return self.file.readPositionalAll(self.io, buf, offset) catch |e| switch (e) {
            // std's file lock on Windows, which the recorder takes, is a
            // byte-range lock on byte 0 alone, and reads overlapping it
            // fail. That byte is the magic's 'K'; read past it.
            error.LockViolation => {
                if (offset != 0 or buf.len == 0) return e;
                const got = try self.file.readPositionalAll(self.io, buf[1..], 1);
                if (got == 0) return 0;
                buf[0] = 'K';
                return got + 1;
            },
            else => e,
        };
    }

    /// What `parse` found at `pos`.
    const Step = union(enum) {
        magic,
        chunk: struct { chunk: kwev.ChunkData, len: usize },
        /// An unknown chunk, skipped by its size.
        skip: usize,
        /// The first streamed chunk's header.
        stream: struct { stream: Stream, len: usize },
        /// A valid end marker, then the next streamed chunk's header; `len`
        /// covers both.
        next_stream: struct { stream: Stream, len: usize },
        record: struct { record: kwev.Event.EventData, len: usize },
        /// The window ends before the item does: read at least this many
        /// bytes.
        short: usize,
        /// Not (yet) a valid item.
        wait,
        ended: End,
    };

    const View = struct {
        bytes: []const u8,
        eof: bool,
        mode: Mode,

        /// The item needs `n` bytes and the window has fewer: read more,
        /// wait for the writer, or (`.final`) `final`.
        fn short(v: View, n: usize, final: Error!Step) Error!Step {
            std.debug.assert(n > v.bytes.len);
            if (!v.eof) return .{ .short = n };
            return if (v.mode == .live) .wait else final;
        }

        /// The bytes are not a valid item: the writer may not have
        /// finished them (`.live`), or `final`.
        fn invalid(v: View, final: Error!Step) Error!Step {
            return if (v.mode == .live) .wait else final;
        }
    };

    fn parse(self: *Tail, v: View, allocator: std.mem.Allocator) Error!Step {
        return switch (self.phase) {
            .magic => parseMagic(v),
            .chunks => self.parseChunk(v, allocator),
            .records => self.parseRecords(v, allocator),
            .done => unreachable,
        };
    }

    fn parseMagic(v: View) Error!Step {
        const b = v.bytes[0..@min(v.bytes.len, 4)];
        for (b, "KWEV"[0..b.len]) |c, m| {
            if (c == m) continue;
            // Zero: not written yet.
            if (c == 0 and v.mode == .live) return .wait;
            std.log.warn("Expected: KWEV, found: {s}", .{b});
            return error.NotKWEV;
        }
        if (b.len < 4) return v.short(4, error.EndOfStream);
        return .magic;
    }

    /// A chunk before any streamed one.
    fn parseChunk(self: *Tail, v: View, allocator: std.mem.Allocator) Error!Step {
        const b = v.bytes;
        if (b.len < 4) return v.short(4, error.EndOfStream);
        const named = kwev.ChunkTypes.get(b[0..4]);
        if (named) |n| switch (n.type) {
            .streamed_event => return switch (try streamHeader(v, 0, n.wide)) {
                .step => |s| s,
                .found => |h| .{ .stream = .{ .stream = h.stream, .len = h.len } },
            },
            .eof => {
                if (b.len < 16) return v.short(16, error.EndOfStream);
                if (std.mem.readInt(u32, b[12..16], .big) != 0xAAAAAAAA)
                    return v.invalid(error.CRCMismatch);
                if (std.mem.readInt(u64, b[4..12], .big) != self.pos + 16)
                    return v.invalid(error.FileCorrupt);
                return .{ .ended = .eof };
            },
            else => {},
        };

        if (b.len < 12) return v.short(12, error.EndOfStream);
        const size = std.mem.readInt(u64, b[4..12], .big);
        const len = std.math.cast(usize, size +| 16) orelse std.math.maxInt(usize);
        if (b.len < len) return v.short(len, error.EndOfStream);
        if (Crc32c.hash(b[0 .. len - 4]) != std.mem.readInt(u32, b[len - 4 ..][0..4], .big))
            return v.invalid(error.CRCMismatch);

        // Complete and checked: parse it as a finished file's chunk.
        var fixed = std.Io.Reader.fixed(b[0..len]);
        var sr = StreamingReader{ .reader = &fixed };
        var chunk: kwev.ChunkData = undefined;
        const known = try sr.readChunk(&chunk, allocator);
        return if (known) .{ .chunk = .{ .chunk = chunk, .len = len } } else .{ .skip = len };
    }

    /// Inside a streamed chunk: a record, or an end marker and what follows.
    fn parseRecords(self: *Tail, v: View, allocator: std.mem.Allocator) Error!Step {
        const b = v.bytes;
        switch (probe(b, self.stream)) {
            .short => |n| return v.short(n, .{ .ended = .torn }),
            .invalid => return v.invalid(.{ .ended = .torn }),
            .record => |len| {
                if (v.mode == .live and b.len < len + marker_len)
                    return v.short(len + marker_len, .wait);
                const body = try allocator.dupe(u8, b[4 .. len - 4]);
                const record = kwev.StreamedEvent.parseRecord(body, self.stream.wide) catch unreachable;
                return .{ .record = .{ .record = record, .len = len } };
            },
            .marker => {
                // Sealed for now. Only another streamed chunk may follow;
                // anything else after the marker ends a finished file.
                const rest = b[marker_len..];
                if (rest.len < 4) return v.short(marker_len + 4, .{ .ended = .sealed });
                const named = kwev.ChunkTypes.get(rest[0..4]) orelse
                    return v.invalid(.{ .ended = .sealed });
                if (named.type != .streamed_event) return v.invalid(error.FileCorrupt);
                return switch (try streamHeader(v, marker_len, named.wide)) {
                    .step => |s| s,
                    .found => |h| .{ .next_stream = .{ .stream = h.stream, .len = marker_len + h.len } },
                };
            },
        }
    }

    const Header = union(enum) {
        found: struct { stream: Stream, len: usize },
        step: Step,
    };

    /// The SEV2 (`wide`) or SEVT chunk header at `at`. While live, it
    /// counts only once a record or end marker after it verifies with its
    /// salt.
    fn streamHeader(v: View, at: usize, wide: bool) Error!Header {
        const header_len: usize = if (wide) 4 + 2 + 32 else 4 + 32;
        const b = v.bytes[at..];
        if (b.len < header_len) return .{ .step = try v.short(at + header_len, error.EndOfStream) };
        if (wide) {
            const version = std.mem.readInt(u16, b[4..6], .big);
            // Zero: not written yet.
            if (version == 0 and v.mode == .live) return .{ .step = .wait };
            try Reader.checkFormatVersion("SEV2", version);
        }
        const s = Stream{ .salt = b[header_len - 32 ..][0..32].*, .wide = wide };
        if (std.mem.allEqual(u8, &s.salt, 0)) {
            if (v.mode == .final) std.log.warn("{s} chunk has an all-zero salt", .{b[0..4]});
            return .{ .step = try v.invalid(error.FileCorrupt) };
        }
        if (v.mode == .live) switch (probe(b[header_len..], s)) {
            .record, .marker => {},
            .short => |n| return .{ .step = try v.short(at + header_len + n, .wait) },
            .invalid => return .{ .step = .wait },
        };
        return .{ .found = .{ .stream = s, .len = header_len } };
    }

    const Probe = union(enum) {
        /// A record whose CRC verifies, this many bytes long.
        record: usize,
        /// A valid end marker.
        marker,
        invalid,
        /// Needs this many bytes.
        short: usize,
    };

    /// What is at the start of `b` inside the streamed chunk `s`.
    fn probe(b: []const u8, s: Stream) Probe {
        if (b.len < 4) return .{ .short = 4 };
        const size = std.mem.readInt(u32, b[0..4], .big);
        if (size == 0) {
            if (b.len < marker_len) return .{ .short = marker_len };
            return if (markerValid(b[0..marker_len], s)) .marker else .invalid;
        }
        // A body that cannot be one event can never parse.
        if (size < kwev.StreamedEvent.recordHeaderLen(s.wide) or
            (!s.wide and size > max_narrow_record_body)) return .invalid;
        const len = std.math.cast(usize, @as(u64, size) + 8) orelse return .invalid;
        if (b.len < len) return .{ .short = len };
        var crc = Crc32c.init();
        crc.update(&s.salt);
        crc.update(b[0 .. len - 4]);
        if (crc.final() != std.mem.readInt(u32, b[len - 4 ..][0..4], .big)) return .invalid;
        _ = kwev.StreamedEvent.parseRecord(b[4 .. len - 4], s.wide) catch return .invalid;
        return .{ .record = len };
    }

    fn markerValid(m: *const [marker_len]u8, s: Stream) bool {
        const name: []const u8 = if (s.wide) "SEV2" else "SEVT";
        return std.mem.allEqual(u8, m[0..4], 0) and
            std.mem.eql(u8, m[4..36], &s.salt) and
            std.mem.eql(u8, m[36..40], name) and
            Crc32c.hash(m[0..40]) == std.mem.readInt(u32, m[40..44], .big);
    }
};

comptime {
    metac.refAllDeclsRecursive(@This());
}

// Tests. The byte-state tests write each state a recorder file passes
// through (and torn mixes of two of them) into a real file and follow it;
// the thread test runs a real `Recorder` next to a `Tail`.

const builtin = @import("builtin");
const testing = std.testing;
const correlation = @import("kw-core").correlation;
const root = @import("kwev.zig");
const Recorder = @import("recorder.zig").Recorder;
const Writer = @import("writer.zig").Writer;
const old_format = @import("old_format.zig");

/// Event data written raw (`append` calls `write`), with a length and
/// contents derived from its index.
const Blob = struct {
    index: u32,

    fn len(index: u32) u32 {
        return (index *% 7919) % 3000;
    }

    fn byte(index: u32, j: usize) u8 {
        return @truncate(index *% 31 +% @as(u32, @intCast(j)));
    }

    pub fn write(self: Blob, w: *std.Io.Writer) !void {
        for (0..len(self.index)) |j| try w.writeByte(byte(self.index, j));
    }
};

const TestEvent = struct {
    event_type: enum(u16) { blob = 7 },
    event_data: union(enum) { fake: union(enum) { blob: Blob } },
    properties: struct {
        attempts: u8 = 0,
        correlation_id: correlation.CorrelationID = .unset,
    },
};

fn testEvent(index: u32) TestEvent {
    return .{
        .event_type = .blob,
        .event_data = .{ .fake = .{ .blob = .{ .index = index } } },
        .properties = .{},
    };
}

fn expectRecord(index: u32, r: kwev.Event.EventData) !void {
    try testing.expectEqual(7, r.event_id);
    try testing.expectEqual(Blob.len(index), r.data.len);
    for (r.data, 0..) |c, j| try testing.expectEqual(Blob.byte(index, j), c);
    try testing.expectEqualStrings(".{}", r.properties);
}

/// Replace the file's contents with `bytes`.
fn put(file: std.Io.File, bytes: []const u8) !void {
    try file.setLength(testing.io, bytes.len);
    try file.writePositionalAll(testing.io, bytes, 0);
}

/// What a recorder's preallocated file holds after `count` appends:
/// `states[k]` after k appends, `ends[k]` the offset just past its end
/// marker.
const States = struct {
    states: [][]u8,
    ends: []usize,

    fn init(allocator: std.mem.Allocator, file_len: usize, count: u32, salt: [32]u8) !States {
        const buf = try allocator.alloc(u8, file_len);
        @memset(buf, 0);
        var w = std.Io.Writer.fixed(buf);
        const states = try allocator.alloc([]u8, count + 1);
        const ends = try allocator.alloc(usize, count + 1);
        try root.next(&w, "static.kwev", salt);
        states[0] = try allocator.dupe(u8, buf);
        ends[0] = w.end;
        for (0..count) |i| {
            try root.append(&w, salt, testEvent(@intCast(i)));
            states[i + 1] = try allocator.dupe(u8, buf);
            ends[i + 1] = w.end;
        }
        return .{ .states = states, .ends = ends };
    }
};

/// Everything a tail returned, checked as it arrives: the recorder's LINK,
/// one SEV2 chunk, and records 0, 1, 2, ... in order.
const Seen = struct {
    link: bool = false,
    streams: u32 = 0,
    records: u32 = 0,

    fn drain(self: *Seen, tail: *Tail, allocator: std.mem.Allocator, mode: Tail.Mode) !void {
        while (try tail.next(allocator, mode)) |item| try self.add(item);
    }

    fn add(self: *Seen, item: Tail.Item) !void {
        switch (item) {
            .chunk => |c| {
                try testing.expect(!self.link and self.streams == 0);
                try testing.expectEqualStrings("static.kwev", c.link.rel);
                self.link = true;
            },
            .stream => |s| {
                try testing.expect(self.link);
                try testing.expect(s.wide);
                self.streams += 1;
            },
            .record => |r| {
                try testing.expectEqual(1, self.streams);
                try expectRecord(self.records, r);
                self.records += 1;
            },
        }
    }
};

test "Tail: follows a recorder file through every append and torn reads between them" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const count = 40;
    const s = try States.init(a, 160 << 10, count, @splat(0x5A));

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(testing.io, "live.kwev", .{ .read = true });
    defer file.close(testing.io);

    var tail = Tail.init(testing.allocator, testing.io, file);
    defer tail.deinit();
    var seen = Seen{};
    var prng = std.Random.DefaultPrng.init(0x7A11);
    const random = prng.random();
    const mixed = try a.alloc(u8, s.states[0].len);

    // Nothing written yet: a zero-filled file.
    try put(file, s.states[count][0..0]);
    try seen.drain(&tail, a, .live);
    @memset(mixed, 0);
    try put(file, mixed);
    try seen.drain(&tail, a, .live);
    try testing.expect(!seen.link);

    for (0..count + 1) |k| {
        if (k > 0) {
            // A read racing the writer sees any mix of the old and the new
            // bytes.
            for (0..4) |_| {
                for (mixed, s.states[k - 1], s.states[k]) |*m, old, new|
                    m.* = if (random.boolean()) old else new;
                try put(file, mixed);
                try seen.drain(&tail, a, .live);
                try testing.expect(seen.records <= k);
            }
        }
        try put(file, s.states[k]);
        try seen.drain(&tail, a, .live);
        // Every appended record is out, without any seal or close.
        try testing.expectEqual(k, seen.records);
        try testing.expectEqual(null, tail.end);
    }

    try seen.drain(&tail, a, .final);
    try testing.expectEqual(count, seen.records);
    try testing.expectEqual(Tail.End.sealed, tail.end.?);
}

test "Tail: a writer killed mid-record leaves only whole records, in either write order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const k = 4;
    const s = try States.init(a, 8 << 10, k + 1, @splat(0xC3));
    // Record k starts where state k's end marker starts.
    const at = s.ends[k] - marker_len_for_tests;
    const end = s.ends[k + 1];
    const record_end = end - marker_len_for_tests;
    const old = s.states[k];
    const new = s.states[k + 1];
    const data_len = Blob.len(k);

    // The orders the new bytes can land in: front to back (a writer
    // streaming the record), and `kwev.append`'s own: event id, data,
    // properties, then the two lengths, the size, the CRC and the marker.
    var sequential = std.ArrayList(usize).empty;
    for (at..end) |i| try sequential.append(a, i);
    var recorder = std.ArrayList(usize).empty;
    for (at + 4..at + 6) |i| try recorder.append(a, i);
    const props_end = record_end - 4;
    for (at + 14..props_end) |i| try recorder.append(a, i);
    for (at + 6..at + 14) |i| try recorder.append(a, i);
    for (at..at + 4) |i| try recorder.append(a, i);
    for (props_end..end) |i| try recorder.append(a, i);
    try testing.expectEqual(sequential.items.len, recorder.items.len);
    try testing.expect(props_end - (at + 14) > data_len);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(testing.io, "killed.kwev", .{ .read = true });
    defer file.close(testing.io);
    const state = try a.alloc(u8, old.len);

    for ([_][]const usize{ sequential.items, recorder.items }) |order| {
        for (0..order.len + 1) |cut| {
            @memcpy(state, old);
            for (order[0..cut]) |i| state[i] = new[i];
            try put(file, state);
            // What the bytes hold: record k once all of it has landed; a
            // seal while the old marker is untouched or the new one whole.
            const whole = std.mem.eql(u8, state[at..record_end], new[at..record_end]);
            const sealed = std.mem.eql(u8, state[at..][0..marker_len_for_tests], old[at..][0..marker_len_for_tests]) or
                std.mem.eql(u8, state[at..end], new[at..end]);
            const records: u32 = if (whole) k + 1 else k;

            var tail = Tail.init(testing.allocator, testing.io, file);
            defer tail.deinit();
            var seen = Seen{};
            try seen.drain(&tail, a, .live);
            try testing.expectEqual(records, seen.records);
            try testing.expectEqual(null, tail.end);

            try seen.drain(&tail, a, .final);
            try testing.expectEqual(records, seen.records);
            try testing.expectEqual(if (sealed) Tail.End.sealed else Tail.End.torn, tail.end.?);
        }
    }
}

const marker_len_for_tests = root.stream_marker_len;

test "Tail: a record whose end marker does not fit is held back while live" {
    // `kwev.append` writes the record, fails to fit the marker, and
    // rewrites the old marker over the record (error.Full). Until then the
    // record verifies, but it is not the file's.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const k = 2;
    const s = try States.init(a, 8 << 10, k + 1, @splat(0x77));
    const at = s.ends[k] - marker_len_for_tests;
    const record_end = s.ends[k + 1] - marker_len_for_tests;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(testing.io, "full.kwev", .{ .read = true });
    defer file.close(testing.io);

    // The mapping ends one byte short of the marker's slot.
    const full = s.states[k + 1][0 .. record_end + marker_len_for_tests - 1];
    // Rolled back: the old marker over the record's start.
    const rolled = try a.dupe(u8, full);
    @memcpy(rolled[at..][0..marker_len_for_tests], s.states[k][at..][0..marker_len_for_tests]);
    // Then closed: the recorder trims the file just past that marker.
    const closed = rolled[0..s.ends[k]];

    const Case = struct {
        /// The file once the writer is gone.
        after: []const u8,
        /// The tail looks once more while live before `.final`.
        poll: bool,
        records: u32,
        end: Tail.End,
    };
    for ([_]Case{
        .{ .after = rolled, .poll = true, .records = k, .end = .sealed },
        // `.final` straight after the live look that held the record back
        // reads the file again: the record is gone from it.
        .{ .after = rolled, .poll = false, .records = k, .end = .sealed },
        .{ .after = closed, .poll = false, .records = k, .end = .sealed },
        // Control: the writer died before taking the record back, so the
        // finished file holds it whole (and no marker after it).
        .{ .after = full, .poll = false, .records = k + 1, .end = .torn },
    }) |c| {
        var tail = Tail.init(testing.allocator, testing.io, file);
        defer tail.deinit();
        var seen = Seen{};
        try put(file, full);
        try seen.drain(&tail, a, .live);
        try testing.expectEqual(k, seen.records);

        try put(file, c.after);
        if (c.poll) {
            try seen.drain(&tail, a, .live);
            try testing.expectEqual(k, seen.records);
        }
        try seen.drain(&tail, a, .final);
        try testing.expectEqual(c.records, seen.records);
        try testing.expectEqual(c.end, tail.end.?);

        // A finished-file reader agrees.
        var fr = std.Io.Reader.fixed(c.after);
        var sr = StreamingReader{ .reader = &fr };
        const chunks = try sr.readAll(a);
        const sevt = chunks[chunks.len - 1].streamed_event;
        try testing.expectEqual(c.records, sevt.records.len);
        try testing.expectEqual(c.end == .sealed, sevt.sealed);
    }
}

/// `testing.io` whose next positional file read fails (`fail_next`).
const FlakyIo = struct {
    var vtable: std.Io.VTable = undefined;
    var fail_next: bool = false;

    fn get() std.Io {
        vtable = testing.io.vtable.*;
        vtable.fileReadPositional = readPositional;
        return .{ .userdata = testing.io.userdata, .vtable = &vtable };
    }

    fn readPositional(userdata: ?*anyopaque, file: std.Io.File, data: []const []u8, offset: u64) std.Io.File.ReadPositionalError!usize {
        if (fail_next) {
            fail_next = false;
            return error.InputOutput;
        }
        return testing.io.vtable.fileReadPositional(userdata, file, data, offset);
    }
};

test "Tail: a failed read is retried by the next call" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const k = 3;
    const s = try States.init(a, 8 << 10, k, @splat(0x3C));

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(testing.io, "flaky.kwev", .{ .read = true });
    defer file.close(testing.io);
    var tail = Tail.init(testing.allocator, FlakyIo.get(), file);
    defer tail.deinit();
    var seen = Seen{};

    // All records out, read from far into the window; the marker after
    // them has not been looked at again.
    try put(file, s.states[k]);
    while (seen.records < k) try seen.add((try tail.next(a, .live)).?);

    // The recorder closes the file: trimmed to fewer bytes than the
    // tail's window had before `pos`. The refill fails.
    try put(file, s.states[k][0..s.ends[k]]);
    FlakyIo.fail_next = true;
    try testing.expectError(error.InputOutput, tail.next(a, .live));
    try seen.drain(&tail, a, .live);
    try testing.expectEqual(k, seen.records);
    try testing.expectEqual(null, tail.end);

    // The first read as a finished file fails too.
    FlakyIo.fail_next = true;
    try testing.expectError(error.InputOutput, tail.next(a, .final));
    try seen.drain(&tail, a, .final);
    try testing.expectEqual(k, seen.records);
    try testing.expectEqual(Tail.End.sealed, tail.end.?);
}

const ThreadShared = struct {
    /// Records the tail has returned.
    seen: std.atomic.Value(u32) = .init(0),
    done: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),
};

const thread_count = 400;

fn recorderThread(rec: *Recorder, shared: *ThreadShared) void {
    defer shared.done.store(true, .release);
    for (0..thread_count) |i| {
        rec.append(testEvent(@intCast(i))) catch {
            shared.failed.store(true, .release);
            break;
        };
        // Now and then, hold the file open until the tail has returned
        // what was appended so far: records come out while it is written.
        if (i % 50 == 49) {
            var waited: u32 = 0;
            while (shared.seen.load(.acquire) < i + 1) : (waited += 1) {
                if (waited == 10_000) {
                    shared.failed.store(true, .release);
                    break;
                }
                testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
            }
        }
    }
    rec.deinit();
}

test "Tail: follows a recorder appending in another thread" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});

    var rec: Recorder = undefined;
    try rec.initPinned(testing.io, 0, 8 << 20, 1, dir, "static.kwev");
    const file = try tmp.dir.openFile(testing.io, "1-thread-0.0.kwev.part", .{});
    defer file.close(testing.io);
    if (builtin.os.tag == .windows) {
        // The recorder's lock covers byte 0; the tail reads around it.
        var b: [1]u8 = undefined;
        try testing.expectError(error.LockViolation, file.readPositionalAll(testing.io, &b, 0));
    }

    var shared = ThreadShared{};
    const thread = try std.Thread.spawn(.{}, recorderThread, .{ &rec, &shared });
    var tail = Tail.init(testing.allocator, testing.io, file);
    defer tail.deinit();
    var seen = Seen{};
    while (!shared.done.load(.acquire)) {
        try seen.drain(&tail, a, .live);
        shared.seen.store(seen.records, .release);
        try testing.io.sleep(.fromMicroseconds(200), .awake);
    }
    thread.join();
    try testing.expect(!shared.failed.load(.acquire));

    // The recorder has closed the file (trimmed and renamed it).
    try seen.drain(&tail, a, .live);
    try testing.expectEqual(thread_count, seen.records);
    try seen.drain(&tail, a, .final);
    try testing.expectEqual(thread_count, seen.records);
    try testing.expectEqual(Tail.End.sealed, tail.end.?);
}

/// Follows `bytes` as a writer appends them front to back, `step` bytes at
/// a time, then the whole; returns all items.
fn followGrowing(
    a: std.mem.Allocator,
    file: std.Io.File,
    bytes: []const u8,
    step: usize,
) ![]const Tail.Item {
    var items = std.ArrayList(Tail.Item).empty;
    var tail = Tail.init(testing.allocator, testing.io, file);
    defer tail.deinit();
    var n: usize = 0;
    while (true) : (n = @min(n + step, bytes.len)) {
        try put(file, bytes[0..n]);
        while (try tail.next(a, .live)) |item| try items.append(a, item);
        if (n == bytes.len) break;
    }
    while (try tail.next(a, .final)) |item| try items.append(a, item);
    try testing.expectEqual(Tail.End.sealed, tail.end.?);
    return items.items;
}

fn fixture(id: u16, data: []const u8) kwev.Event.EventData {
    return .{ .event_id = id, .data = data, .properties = ".{}" };
}

test "Tail: a HDRA/DRVS/ETYP prefix, an unknown chunk and an event chunk before a live SEV2" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const prefix = [_]kwev.ChunkData{
        .{ .header_a = .{
            .version = 1,
            .min_version = 1,
            .conf_by = "HDRA".*,
            .client_name = "tail-test",
            .client_version = 0,
            .min_client_version = 0,
        } },
        .{ .drivers = .{ .drivers = &.{.{ .name = "fake", .type = "fake" }} } },
        .{ .event_type = .{ .driver_id = 0, .mappings = &.{.{ .identifier = "ping", .value = 7 }} } },
        .{ .event = .{ .events = &.{fixture(7, "before")} } },
    };
    const salt: [32]u8 = @splat(0x11);
    const records = [_]kwev.Event.EventData{ fixture(7, "one"), fixture(7, "two"), fixture(8, "three") };

    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    var writer = Writer{ .writer = &w };
    try writer.writeMagic();
    for (prefix[0..3]) |c| try writer.writeChunk(c);
    // An unknown chunk is skipped by its size (KWEV §11.2).
    {
        const payload = "later";
        var head: [12]u8 = undefined;
        head[0..4].* = "XTRA".*;
        std.mem.writeInt(u64, head[4..12], payload.len, .big);
        var crc = Crc32c.init();
        crc.update(&head);
        crc.update(payload);
        try w.writeAll(&head);
        try w.writeAll(payload);
        try w.writeInt(u32, crc.final(), .big);
    }
    try writer.writeChunk(prefix[3]);
    try writer.writeStreamHeader(salt);
    for (records) |r| try writer.writeStreamRecord(salt, r);
    try writer.writeStreamEndMarker(salt);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(testing.io, "prefix.kwev", .{ .read = true });
    defer file.close(testing.io);

    for ([_]usize{ 1, 13 }) |step| {
        const items = try followGrowing(a, file, w.buffered(), step);
        try testing.expectEqual(prefix.len + 1 + records.len, items.len);
        for (prefix, items[0..prefix.len]) |want, got| try testing.expectEqualDeep(want, got.chunk);
        try testing.expectEqualDeep(Tail.Stream{ .salt = salt, .wide = true }, items[prefix.len].stream);
        for (records, items[prefix.len + 1 ..]) |want, got| try testing.expectEqualDeep(want, got.record);
    }
}

test "Tail: a LINK, then sealed SEVT and SEV2 chunks, then a live SEV2" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const salts = [_][32]u8{ @splat(0x01), @splat(0x02), @splat(0x03) };
    const old_records = [_]kwev.Event.EventData{ fixture(1, "old-a"), fixture(1, "old-b") };
    const sealed_records = [_]kwev.Event.EventData{ fixture(2, "sealed-a"), fixture(2, "sealed-b") };

    // The recorder's own layout follows the sealed chunks: LINK first,
    // then chunks an older recording left, then the live chunk.
    const buf = try a.alloc(u8, 16 << 10);
    @memset(buf, 0);
    var w = std.Io.Writer.fixed(buf);
    var writer = Writer{ .writer = &w };
    try writer.writeMagic();
    try writer.writeChunk(.{ .link = .{ .rel = "static.kwev" } });
    try old_format.writeSevt(&w, .{ .salt = salts[0], .records = &old_records });
    try writer.writeStreamedEvent(.{ .salt = salts[1], .records = &sealed_records });
    try writer.writeStreamHeader(salts[2]);
    try writer.writeStreamEndMarker(salts[2]);
    // The file as the recorder opened the live chunk; the appends then
    // overwrite its marker.
    const opened = try a.dupe(u8, buf[0..w.end]);
    for (0..5) |i| try root.append(&w, salts[2], testEvent(@intCast(i)));
    const bytes = buf[0..w.end];

    // The reference: a finished-file reader over the same bytes.
    var fr = std.Io.Reader.fixed(bytes);
    var sr = StreamingReader{ .reader = &fr };
    const chunks = try sr.readAll(a);
    try testing.expectEqual(4, chunks.len);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(testing.io, "sealed.kwev", .{ .read = true });
    defer file.close(testing.io);

    // Grown byte by byte, as a preallocated zero-filled file is written, up
    // to the open live chunk; then the appends.
    var tail = Tail.init(testing.allocator, testing.io, file);
    defer tail.deinit();
    var items = std.ArrayList(Tail.Item).empty;
    const state = try a.alloc(u8, buf.len);
    @memset(state, 0);
    for (0..opened.len + 1) |n| {
        if (n > 0) state[n - 1] = opened[n - 1];
        try put(file, state);
        while (try tail.next(a, .live)) |item| try items.append(a, item);
    }
    // The live chunk opens as soon as its marker confirms its salt.
    try testing.expectEqual(1 + 3 + 3 + 1, items.items.len);
    try put(file, buf);
    while (try tail.next(a, .live)) |item| try items.append(a, item);
    while (try tail.next(a, .final)) |item| try items.append(a, item);
    try testing.expectEqual(Tail.End.sealed, tail.end.?);

    const got = items.items;
    try testing.expectEqual(1 + 3 + 3 + 6, got.len);
    try testing.expectEqualDeep(chunks[0], got[0].chunk);
    var i: usize = 1;
    for (chunks[1..], [_]bool{ false, true, true }) |chunk, wide| {
        const sevt = chunk.streamed_event;
        try testing.expect(sevt.sealed);
        try testing.expectEqualDeep(Tail.Stream{ .salt = sevt.salt, .wide = wide }, got[i].stream);
        i += 1;
        for (sevt.records) |r| {
            try testing.expectEqualDeep(r, got[i].record);
            i += 1;
        }
    }
    try testing.expectEqual(got.len, i);
}

test "Tail: an EOF!-terminated file ends while live" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var buf: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    var writer = Writer{ .writer = &w };
    const link = kwev.ChunkData{ .link = .{ .rel = "static.kwev" } };
    const events = kwev.ChunkData{ .event = .{ .events = &.{fixture(7, "x")} } };
    _ = try writer.writeAll(&.{ link, events });

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(testing.io, "eof.kwev", .{ .read = true });
    defer file.close(testing.io);
    try put(file, w.buffered());

    var tail = Tail.init(testing.allocator, testing.io, file);
    defer tail.deinit();
    try testing.expectEqualDeep(link, (try tail.next(a, .live)).?.chunk);
    try testing.expectEqualDeep(events, (try tail.next(a, .live)).?.chunk);
    try testing.expectEqual(null, try tail.next(a, .live));
    try testing.expectEqual(Tail.End.eof, tail.end.?);

    // A file that is not KWEV is refused, while a zero one is waited for.
    try put(file, "KWEX");
    var other = Tail.init(testing.allocator, testing.io, file);
    defer other.deinit();
    try testing.expectError(error.NotKWEV, other.next(a, .live));
    try put(file, "KW\x00\x00");
    var early = Tail.init(testing.allocator, testing.io, file);
    defer early.deinit();
    try testing.expectEqual(null, try early.next(a, .live));
    try testing.expectError(error.NotKWEV, early.next(a, .final));

    // What was half written when last looked at is looked at again: the
    // writer may have finished it since.
    try put(file, w.buffered()[0..10]);
    var late = Tail.init(testing.allocator, testing.io, file);
    defer late.deinit();
    try testing.expectEqual(null, try late.next(a, .live));
    try put(file, w.buffered());
    try testing.expectEqualDeep(link, (try late.next(a, .final)).?.chunk);
    try testing.expectEqualDeep(events, (try late.next(a, .final)).?.chunk);
    try testing.expectEqual(null, try late.next(a, .final));
    try testing.expectEqual(Tail.End.eof, late.end.?);
}
