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

//! Framing: the layer between a byte stream and messages. std only.
//!
//! A `Decoder` is fed the bytes a transport read, in chunks of any size,
//! and hands back whole messages. Malformed framing is a `Fault` item, never
//! an error: the decoder reports it, skips the bad bytes and carries on.
//! `encode` writes one message with its framing.

const std = @import("std");

pub const Framing = enum {
    /// LSP's base protocol: `Content-Length: N\r\n` (and optionally other
    /// `Name: value\r\n` header fields), a blank line `\r\n`, then N bytes.
    content_length,
    /// One message per line. The `\n` (and a `\r` right before it) is not
    /// part of the message, so an outbound message can't hold a `\n` or end
    /// with a `\r`.
    newline,
    /// Every chunk the transport read is one message, as is.
    raw,
};

pub const FaultKind = enum {
    /// A header line without a `:`, or `Content-Length` given twice.
    bad_header,
    /// A header block without `Content-Length`.
    missing_content_length,
    /// A `Content-Length` that is not a decimal byte count.
    bad_content_length,
    /// No blank line within `max_header_len` bytes.
    header_too_long,
    /// A message over the mount's `max_message_len`: it is skipped.
    message_too_large,
    /// The input ended inside a message.
    truncated,
    /// The transport failed: a read error, or (test client) a corrupt
    /// record stream. Reading stops.
    transport,
};

/// A framing error: what went wrong, and the offset in the inbound byte
/// stream of the bytes it concerns (where the bad frame starts; for a
/// truncated Content-Length body, where the body starts).
pub const Fault = struct {
    kind: FaultKind,
    offset: u64,
};

/// The longest `Content-Length` header block accepted.
pub const max_header_len = 8 * 1024;

const content_length_name = "Content-Length";

pub const Item = union(enum) {
    /// The message's bytes, borrowed from the decoder until the next `feed`.
    message: []const u8,
    fault: Fault,
};

pub const Decoder = struct {
    allocator: std.mem.Allocator,
    framing: Framing,
    max_message_len: usize,
    /// Bytes fed but not consumed are `buffer.items[start..]`.
    buffer: std.ArrayList(u8) = .empty,
    start: usize = 0,
    /// The stream offset of `buffer.items[0]`.
    base: u64 = 0,
    state: State = .frame,

    const State = union(enum) {
        /// Expecting the start of a frame (a header block, a line, a chunk).
        frame,
        /// Content-Length: the body of this many bytes follows.
        body: usize,
        /// Dropping this many more bytes (an oversized body).
        discard: u64,
        /// Content-Length: after a bad header, dropping bytes up to the next
        /// `Content-Length` field name.
        resync,
        /// Newline: dropping the rest of an oversized line.
        skip_line,
    };

    pub fn init(allocator: std.mem.Allocator, framing: Framing, max_message_len: usize) Decoder {
        return .{ .allocator = allocator, .framing = framing, .max_message_len = max_message_len };
    }

    pub fn deinit(self: *Decoder) void {
        self.buffer.deinit(self.allocator);
    }

    /// Adds bytes the transport read. Invalidates every message slice handed
    /// out before.
    pub fn feed(self: *Decoder, bytes: []const u8) std.mem.Allocator.Error!void {
        if (self.start > 0) {
            const rest = self.buffer.items.len - self.start;
            std.mem.copyForwards(u8, self.buffer.items[0..rest], self.buffer.items[self.start..]);
            self.buffer.shrinkRetainingCapacity(rest);
            self.base += self.start;
            self.start = 0;
        }
        try self.buffer.appendSlice(self.allocator, bytes);
    }

    fn pending(self: *const Decoder) []const u8 {
        return self.buffer.items[self.start..];
    }

    fn offset(self: *const Decoder) u64 {
        return self.base + self.start;
    }

    /// The bytes fed in all.
    pub fn fed(self: *const Decoder) u64 {
        return self.base + self.buffer.items.len;
    }

    fn consume(self: *Decoder, n: usize) void {
        self.start += n;
    }

    fn fault(self: *const Decoder, kind: FaultKind) Item {
        return .{ .fault = .{ .kind = kind, .offset = self.offset() } };
    }

    /// The next message or fault in the bytes fed so far, or null when more
    /// bytes are needed.
    pub fn next(self: *Decoder) ?Item {
        while (true) {
            switch (self.state) {
                .discard => |left| {
                    const n: usize = @intCast(@min(left, self.pending().len));
                    self.consume(n);
                    if (n == left) {
                        self.state = .frame;
                        continue;
                    }
                    self.state = .{ .discard = left - n };
                    return null;
                },
                .resync => {
                    const rest = self.pending();
                    if (std.ascii.findIgnoreCase(rest, content_length_name ++ ":")) |at| {
                        self.consume(at);
                        self.state = .frame;
                        continue;
                    }
                    // Keep a tail the field name could start in.
                    const keep = @min(rest.len, content_length_name.len);
                    self.consume(rest.len - keep);
                    return null;
                },
                .skip_line => {
                    const rest = self.pending();
                    if (std.mem.findScalar(u8, rest, '\n')) |at| {
                        self.consume(at + 1);
                        self.state = .frame;
                        continue;
                    }
                    self.consume(rest.len);
                    return null;
                },
                .body => |len| {
                    const rest = self.pending();
                    if (rest.len < len) return null;
                    self.consume(len);
                    self.state = .frame;
                    return .{ .message = rest[0..len] };
                },
                .frame => return switch (self.framing) {
                    .raw => self.nextRaw(),
                    .newline => self.nextLine(),
                    .content_length => self.nextHeader(),
                },
            }
        }
    }

    fn nextRaw(self: *Decoder) ?Item {
        const rest = self.pending();
        if (rest.len == 0) return null;
        if (self.max_message_len == 0) {
            // No byte fits a message: skip them all, rather than hand out
            // empty messages that never get past them.
            const f = self.fault(.message_too_large);
            self.consume(rest.len);
            return f;
        }
        const n = @min(rest.len, self.max_message_len);
        self.consume(n);
        return .{ .message = rest[0..n] };
    }

    fn nextLine(self: *Decoder) ?Item {
        const rest = self.pending();
        const at = std.mem.findScalar(u8, rest, '\n') orelse {
            // One byte of slack: a `\r` before the `\n` is not the message's.
            if (rest.len > 0 and rest.len - 1 > self.max_message_len) {
                const f = self.fault(.message_too_large);
                self.consume(rest.len);
                self.state = .skip_line;
                return f;
            }
            return null;
        };
        const line = trimCr(rest[0..at]);
        if (line.len > self.max_message_len) {
            const f = self.fault(.message_too_large);
            self.consume(at + 1);
            return f;
        }
        self.consume(at + 1);
        return .{ .message = line };
    }

    fn nextHeader(self: *Decoder) ?Item {
        // Blank lines between messages are tolerated.
        while (std.mem.startsWith(u8, self.pending(), "\r\n")) self.consume(2);
        const rest = self.pending();
        const found = std.mem.find(u8, rest, "\r\n\r\n");
        // A block of up to `max_header_len` bytes is accepted. Before its
        // end has arrived, it is too long only once no blank line can start
        // within that limit (the last 3 bytes may be the start of one), so
        // the outcome doesn't depend on how the reads were split.
        const too_long = if (found) |end| end > max_header_len else rest.len >= max_header_len + 4;
        if (too_long) {
            const f = self.fault(.header_too_long);
            self.state = .resync;
            // Past the start of this frame, so the resync finds the next one.
            self.consume(1);
            return f;
        }
        const end = found orelse return null;
        const block = rest[0..end];
        const header_len = end + 4;
        const length = parseHeader(block) catch |e| {
            const f = self.fault(switch (e) {
                error.BadHeader => .bad_header,
                error.MissingContentLength => .missing_content_length,
                error.BadContentLength => .bad_content_length,
            });
            self.consume(header_len);
            self.state = .resync;
            return f;
        };
        if (length > self.max_message_len) {
            const f = self.fault(.message_too_large);
            self.consume(header_len);
            self.state = .{ .discard = length };
            return f;
        }
        self.consume(header_len);
        self.state = .{ .body = @intCast(length) };
        return self.next();
    }

    /// The input ended: what is left of a frame, if anything. Newline framing
    /// hands back a last line without its `\n`; Content-Length reports the
    /// unfinished message as `truncated`.
    pub fn finish(self: *Decoder) ?Item {
        const rest = self.pending();
        switch (self.state) {
            .discard, .resync, .skip_line => {
                self.consume(rest.len);
                self.state = .frame;
                return null;
            },
            .body => {
                // The fault names the frame: its header already went.
                const f = self.fault(.truncated);
                self.consume(rest.len);
                self.state = .frame;
                return f;
            },
            .frame => {
                if (rest.len == 0) return null;
                switch (self.framing) {
                    .raw => return self.nextRaw(),
                    .newline => {
                        self.consume(rest.len);
                        const line = trimCr(rest);
                        if (line.len > self.max_message_len) return .{ .fault = .{
                            .kind = .message_too_large,
                            .offset = self.offset() - rest.len,
                        } };
                        return .{ .message = line };
                    },
                    .content_length => {
                        // Stray blank lines at the very end are not a frame.
                        if (isBlankLines(rest)) {
                            self.consume(rest.len);
                            return null;
                        }
                        const f = self.fault(.truncated);
                        self.consume(rest.len);
                        return f;
                    },
                }
            },
        }
    }
};

fn isBlankLines(bytes: []const u8) bool {
    for (bytes) |c| if (c != '\r' and c != '\n') return false;
    return true;
}

fn trimCr(line: []const u8) []const u8 {
    return if (line.len > 0 and line[line.len - 1] == '\r') line[0 .. line.len - 1] else line;
}

const HeaderError = error{ BadHeader, MissingContentLength, BadContentLength };

/// The `Content-Length` of a header block (its lines, without the blank line).
fn parseHeader(block: []const u8) HeaderError!u64 {
    var length: ?u64 = null;
    var lines = std.mem.splitSequence(u8, block, "\r\n");
    while (lines.next()) |line| {
        const colon = std.mem.findScalar(u8, line, ':') orelse return error.BadHeader;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        if (name.len == 0) return error.BadHeader;
        if (!std.ascii.eqlIgnoreCase(name, content_length_name)) continue;
        if (length != null) return error.BadHeader;
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (value.len == 0) return error.BadContentLength;
        for (value) |c| if (!std.ascii.isDigit(c)) return error.BadContentLength;
        length = std.fmt.parseInt(u64, value, 10) catch return error.BadContentLength;
    }
    return length orelse error.MissingContentLength;
}

pub const EncodeError = error{
    /// Newline framing: the message holds a `\n`, which would split it, or
    /// ends with a `\r`, which the reader would take for part of the line
    /// end and drop.
    InvalidMessage,
} || std.Io.Writer.Error;

/// Writes `body` with its framing, or nothing when the framing can't carry
/// it. Does not flush.
pub fn encode(framing: Framing, body: []const u8, w: *std.Io.Writer) EncodeError!void {
    switch (framing) {
        .content_length => {
            try w.print(content_length_name ++ ": {d}\r\n\r\n", .{body.len});
            try w.writeAll(body);
        },
        .newline => {
            if (std.mem.findScalar(u8, body, '\n') != null) return error.InvalidMessage;
            if (std.mem.endsWith(u8, body, "\r")) return error.InvalidMessage;
            try w.writeAll(body);
            try w.writeByte('\n');
        },
        .raw => try w.writeAll(body),
    }
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

/// Feeds `input` in pieces of `step` bytes (0: all at once), collecting every
/// item; messages are copied, faults rendered as `!<kind>@<offset>`.
fn decodeAll(framing: Framing, max: usize, input: []const u8, step: usize) ![]const []const u8 {
    var d = Decoder.init(testing.allocator, framing, max);
    defer d.deinit();
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |s| testing.allocator.free(s);
        out.deinit(testing.allocator);
    }
    var i: usize = 0;
    while (true) {
        const n = if (step == 0) input.len - i else @min(step, input.len - i);
        try d.feed(input[i .. i + n]);
        i += n;
        while (d.next()) |item| try out.append(testing.allocator, try render(item));
        if (i == input.len) break;
    }
    if (d.finish()) |item| try out.append(testing.allocator, try render(item));
    return out.toOwnedSlice(testing.allocator);
}

fn render(item: Item) ![]const u8 {
    return switch (item) {
        .message => |m| testing.allocator.dupe(u8, m),
        .fault => |f| std.fmt.allocPrint(testing.allocator, "!{t}@{d}", .{ f.kind, f.offset }),
    };
}

fn freeAll(items: []const []const u8) void {
    for (items) |s| testing.allocator.free(s);
    testing.allocator.free(items);
}

/// Decodes `input` in one read (every message coalesced into it), byte by
/// byte, and at a few odd steps (messages split across reads): every way
/// must give `expected`.
fn expectDecodes(framing: Framing, max: usize, input: []const u8, expected: []const []const u8) !void {
    for ([_]usize{ 0, 1, 2, 3, 7, 64 }) |step| {
        const got = try decodeAll(framing, max, input, step);
        defer freeAll(got);
        testing.expectEqual(expected.len, got.len) catch |e| {
            std.debug.print("step {d}: {any}\n", .{ step, got });
            return e;
        };
        for (expected, got) |e, g| try testing.expectEqualStrings(e, g);
    }
}

test "content-length: messages whole, split and coalesced" {
    const input = "Content-Length: 5\r\n\r\nhelloContent-Length: 0\r\n\r\nContent-Length: 13\r\nContent-Type: application/vscode-jsonrpc; charset=utf-8\r\n\r\n{\"jsonrpc\":1}";
    try expectDecodes(.content_length, 1024, input, &.{ "hello", "", "{\"jsonrpc\":1}" });
}

test "content-length: header names ignore case, blank lines between messages are fine" {
    try expectDecodes(.content_length, 1024, "content-length:3\r\n\r\nabc\r\n\r\nCONTENT-LENGTH:  2 \r\n\r\nde", &.{ "abc", "de" });
}

test "content-length: a bad header is a fault, and decoding resumes at the next Content-Length" {
    const bad = "Content-Length: 1x\r\n\r\n{}" ++ "Content-Length: 2\r\n\r\nok";
    try expectDecodes(.content_length, 1024, bad, &.{ "!bad_content_length@0", "ok" });
    const no_colon = "Garbage\r\n\r\nContent-Length: 2\r\n\r\nok";
    try expectDecodes(.content_length, 1024, no_colon, &.{ "!bad_header@0", "ok" });
    const missing = "Content-Type: x\r\n\r\nContent-Length: 2\r\n\r\nok";
    try expectDecodes(.content_length, 1024, missing, &.{ "!missing_content_length@0", "ok" });
    const twice = "Content-Length: 2\r\nContent-Length: 2\r\n\r\nxxContent-Length: 2\r\n\r\nok";
    try expectDecodes(.content_length, 1024, twice, &.{ "!bad_header@0", "ok" });
    const empty = "Content-Length:\r\n\r\nContent-Length: 2\r\n\r\nok";
    try expectDecodes(.content_length, 1024, empty, &.{ "!bad_content_length@0", "ok" });
    const overflow = "Content-Length: 99999999999999999999999\r\n\r\nContent-Length: 2\r\n\r\nok";
    try expectDecodes(.content_length, 1024, overflow, &.{ "!bad_content_length@0", "ok" });
}

test "content-length: the fault offset is where the bad frame starts" {
    const input = "Content-Length: 2\r\n\r\nokContent-Length: -1\r\n\r\nContent-Length: 2\r\n\r\nhi";
    try expectDecodes(.content_length, 1024, input, &.{ "ok", "!bad_content_length@23", "hi" });
}

test "content-length: an oversized message is skipped by its length" {
    const input = "Content-Length: 6\r\n\r\ntoobigContent-Length: 2\r\n\r\nok";
    try expectDecodes(.content_length, 5, input, &.{ "!message_too_large@0", "ok" });
}

test "content-length: a header with no end is a fault, then resync" {
    const header = "X: " ++ @as([max_header_len + 1]u8, @splat('a'));
    try expectDecodes(.content_length, 1024, header ++ "\r\nContent-Length: 2\r\n\r\nok", &.{ "!header_too_long@0", "ok" });
}

/// Feeds `input` in two reads, cut at `at`.
fn decodeCut(framing: Framing, max: usize, input: []const u8, at: usize) ![]const []const u8 {
    var d = Decoder.init(testing.allocator, framing, max);
    defer d.deinit();
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |s| testing.allocator.free(s);
        out.deinit(testing.allocator);
    }
    for ([_][]const u8{ input[0..at], input[at..] }) |piece| {
        try d.feed(piece);
        while (d.next()) |item| try out.append(testing.allocator, try render(item));
    }
    if (d.finish()) |item| try out.append(testing.allocator, try render(item));
    return out.toOwnedSlice(testing.allocator);
}

test "content-length: a header block at the size limit is accepted however its end is split" {
    const first = "Content-Length: 2\r\nX: ";
    // Exactly `max_header_len` bytes before the blank line, and one more.
    const at_limit = first ++ @as([max_header_len - first.len]u8, @splat('a'));
    const over = at_limit ++ "a";
    const next_frame = "Content-Length: 2\r\nY: z\r\n\r\nhi";
    const cases = [_]struct { []const u8, []const []const u8 }{
        .{ at_limit ++ "\r\n\r\nok" ++ next_frame, &.{ "ok", "hi" } },
        .{ over ++ "\r\n\r\nok" ++ next_frame, &.{ "!header_too_long@0", "hi" } },
    };
    for (cases) |case| {
        const block_len = std.mem.find(u8, case[0], "\r\n\r\n").?;
        try expectDecodes(.content_length, 1024, case[0], case[1]);
        // Every cut from a few bytes before the blank line to just after it.
        for (block_len - 3..block_len + 6) |at| {
            const got = try decodeCut(.content_length, 1024, case[0], at);
            defer freeAll(got);
            testing.expectEqual(case[1].len, got.len) catch |e| {
                std.debug.print("cut at {d}: {any}\n", .{ at, got });
                return e;
            };
            for (case[1], got) |e, g| try testing.expectEqualStrings(e, g);
        }
    }
}

test "content-length: input ending inside a frame is truncated" {
    try expectDecodes(.content_length, 1024, "Content-Length: 5\r\n\r\nhel", &.{"!truncated@21"});
    try expectDecodes(.content_length, 1024, "Content-Len", &.{"!truncated@0"});
    try expectDecodes(.content_length, 1024, "Content-Length: 2\r\n\r\nok\r\n", &.{"ok"});
}

test "newline: lines, CRLF, empty lines and a last line without newline" {
    try expectDecodes(.newline, 1024, "one\ntwo\r\n\nlast", &.{ "one", "two", "", "last" });
    try expectDecodes(.newline, 1024, "a\n", &.{"a"});
}

test "newline: an oversized line is a fault and is skipped" {
    try expectDecodes(.newline, 4, "short\nok\nlonger-than-four\nyes\n", &.{ "!message_too_large@0", "ok", "!message_too_large@9", "yes" });
    try expectDecodes(.newline, 4, "abcdefgh", &.{"!message_too_large@0"});
}

test "raw: every chunk is a message, cut at the maximum" {
    var d = Decoder.init(testing.allocator, .raw, 4);
    defer d.deinit();
    try d.feed("abc");
    try testing.expectEqualStrings("abc", d.next().?.message);
    try testing.expect(d.next() == null);
    try d.feed("defghij");
    try testing.expectEqualStrings("defg", d.next().?.message);
    try testing.expectEqualStrings("hij", d.next().?.message);
    try testing.expect(d.next() == null);
    try testing.expect(d.finish() == null);
}

test "raw: with a maximum of 0, every chunk is a message_too_large fault and is skipped" {
    var d = Decoder.init(testing.allocator, .raw, 0);
    defer d.deinit();
    try d.feed("a");
    try testing.expectEqual(Fault{ .kind = .message_too_large, .offset = 0 }, d.next().?.fault);
    try testing.expect(d.next() == null);
    try d.feed("bc");
    try testing.expectEqual(Fault{ .kind = .message_too_large, .offset = 1 }, d.next().?.fault);
    try testing.expect(d.next() == null);
    try testing.expect(d.finish() == null);
    try testing.expectEqual(@as(u64, 3), d.fed());
}

test "encode frames a message for each framing" {
    var buf: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try encode(.content_length, "{}", &w);
    try encode(.newline, "line", &w);
    try encode(.raw, "raw", &w);
    try testing.expectEqualStrings("Content-Length: 2\r\n\r\n{}line\nraw", w.buffered());
    // What newline framing can't carry is refused, and nothing is written.
    try testing.expectError(error.InvalidMessage, encode(.newline, "a\nb", &w));
    try testing.expectError(error.InvalidMessage, encode(.newline, "ok\r", &w));
    try testing.expectEqualStrings("Content-Length: 2\r\n\r\n{}line\nraw", w.buffered());
    // A `\r` anywhere else is the message's.
    try encode(.newline, "a\rb", &w);
    try testing.expectEqualStrings("Content-Length: 2\r\n\r\n{}line\nrawa\rb\n", w.buffered());
}

test "encode and decode round trip" {
    inline for (.{ Framing.content_length, Framing.newline }) |framing| {
        var aw: std.Io.Writer.Allocating = .init(testing.allocator);
        defer aw.deinit();
        const bodies = [_][]const u8{ "first", "", "third: with\r\n inside", "ends with cr\r", "\r", "mid\rdle" };
        for (bodies) |b| {
            encode(framing, b, &aw.writer) catch |e| switch (e) {
                error.InvalidMessage => if (framing == .newline) continue else return e,
                else => return e,
            };
        }
        const got = try decodeAll(framing, 1024, aw.written(), 3);
        defer freeAll(got);
        var i: usize = 0;
        for (bodies) |b| {
            if (framing == .newline and (std.mem.findScalar(u8, b, '\n') != null or std.mem.endsWith(u8, b, "\r"))) continue;
            try testing.expectEqualStrings(b, got[i]);
            i += 1;
        }
        // Every body Content-Length framing carries; newline framing those
        // without a `\n` or a final `\r`.
        try testing.expectEqual(@as(usize, if (framing == .newline) 3 else bodies.len), i);
        try testing.expectEqual(i, got.len);
    }
}
