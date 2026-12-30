//! The values of the `kwspec:live` arguments (KWSPEC design §10.3), which the
//! harness writes nowhere: where one would be, `<redacted NAME>` is.
//!
//! What the harness says passes through `redacted` as it is written (`report`
//! in host.zig, `say` and `tell` in src/kwspec/main.dfl). A text that is cut
//! before that goes through here where it is cut: else a part of a value is
//! left, which nothing knows again.

const std = @import("std");

const Secret = struct { name: []const u8, value: []const u8 };

const gpa = std.heap.smp_allocator;

/// The values of every case so far, the last one last. One is added only while
/// no SUT runs: the tasks that read what a SUT writes look here too.
var secrets: std.ArrayList(Secret) = .empty;

/// Keeps `value`, of the argument `name`, out of what is written from here on.
pub fn add(name: []const u8, value: []const u8) error{OutOfMemory}!void {
    if (value.len == 0) return;
    // Of two names of one value the last is said.
    for (secrets.items, 0..) |secret, i| if (std.mem.eql(u8, secret.value, value) and std.mem.eql(u8, secret.name, name)) {
        secrets.appendAssumeCapacity(secrets.orderedRemove(i));
        return;
    };
    try secrets.append(gpa, .{ .name = try gpa.dupe(u8, name), .value = try gpa.dupe(u8, value) });
}

/// `text` with each value in it as `<redacted NAME>`.
pub fn redacted(allocator: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var pieces: Pieces = .{ .text = text };
    while (pieces.next()) |piece| switch (piece) {
        .text => |t| try out.appendSlice(allocator, t),
        .secret => |secret| try out.print(allocator, marker, .{secret.name}),
    };
    return out.toOwnedSlice(allocator);
}

/// The argument whose value is the first in `text`, null when there is none.
pub fn nameIn(text: []const u8) ?[]const u8 {
    var pieces: Pieces = .{ .text = text };
    while (pieces.next()) |piece| if (piece == .secret) return piece.secret.name;
    return null;
}

const marker = "<redacted {s}>";

/// The first `most` bytes of `text`, or what is before a value that would be
/// cut, printed with `{f}`; `more` after them when there are others.
pub const Start = struct {
    text: []const u8,
    most: usize,
    more: []const u8 = "",

    pub fn format(s: Start, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var left = s.most;
        var pieces: Pieces = .{ .text = s.text };
        while (pieces.next()) |piece| switch (piece) {
            .text => |t| {
                try w.writeAll(t[0..@min(t.len, left)]);
                if (t.len > left) return w.writeAll(s.more);
                left -= t.len;
            },
            .secret => |secret| {
                if (left == 0) return w.writeAll(s.more);
                try w.print(marker, .{secret.name});
                left -|= marker.len - "{s}".len + secret.name.len;
            },
        };
    }
};

/// Where to cut off the start of `text`, of which what is from `at` on is
/// wanted, and which may go on: at `at`, or before a value that is there.
pub fn cutBefore(text: []const u8, at: usize) usize {
    var i: usize = 0;
    while (i < at) switch (find(text[i..])) {
        .none => i += 1,
        .unfinished => return i,
        .found => |f| {
            if (i + f.len > at) return i;
            i += f.len;
        },
    };
    return at;
}

/// `text` in order: what it says, and the values in it.
pub const Pieces = struct {
    text: []const u8,
    at: usize = 0,

    pub fn next(p: *Pieces) ?union(enum) { text: []const u8, secret: Secret } {
        const from = p.at;
        if (secrets.items.len == 0) p.at = p.text.len;
        while (p.at < p.text.len) {
            const rest = p.text[p.at..];
            if (marked(rest)) |len| {
                p.at += len;
                continue;
            }
            switch (find(rest)) {
                .none, .unfinished => p.at += 1,
                .found => |f| {
                    // First what is before it, and then this again.
                    if (p.at > from) break;
                    p.at += f.len;
                    return .{ .secret = f.secret };
                },
            }
        }
        return if (p.at > from) .{ .text = p.text[from..p.at] } else null;
    }
};

/// The length of the `<redacted NAME>` that `text` starts with: what was
/// redacted before is not again, for a value that is in one.
fn marked(text: []const u8) ?usize {
    const start = comptime std.mem.cutSuffix(u8, marker, "{s}>").?;
    const rest = std.mem.cutPrefix(u8, text, start) orelse return null;
    for (secrets.items) |secret| {
        if (std.mem.startsWith(u8, rest, secret.name) and std.mem.startsWith(u8, rest[secret.name.len..], ">")) return start.len + secret.name.len + 1;
    }
    return null;
}

const Found = union(enum) { none, unfinished, found: struct { len: usize, secret: Secret } };

/// The longest value that `text` starts with. `unfinished`: it may start with
/// one that goes on after its end.
fn find(text: []const u8) Found {
    var best: Found = .none;
    var i = secrets.items.len;
    while (i > 0) {
        i -= 1;
        const secret = secrets.items[i];
        switch (match(text, secret.value)) {
            .none => {},
            .unfinished => if (best == .none) {
                best = .unfinished;
            },
            .len => |len| if (best != .found or best.found.len < len) {
                best = .{ .found = .{ .len = len, .secret = secret } };
            },
        }
    }
    return best;
}

const Match = union(enum) { none, unfinished, len: usize };

/// The most encodings one in another that a value is found in: a URL in JSON
/// in the string that a log line is, printed by a `check`.
const max_layers = 4;

/// Whether `text` starts with `value`: as it is, or as a DFL or a JSON string
/// or a URL has it, or one of these in another, `max_layers` deep. The longest
/// that it is.
///
/// Each way to read `text` is tried from its start to its end. To choose at
/// each `\` or `%` whether it is one that `value` has or an escape loses a
/// value that has what looks like one.
fn match(text: []const u8, value: []const u8) Match {
    // Up to the first escape all of them read the same.
    const same = for (value, 0..) |v, i| {
        if (i == text.len) return .unfinished;
        if (text[i] == '\\' or text[i] == '%') break i;
        if (!is(text[i], v)) return .none;
    } else return .{ .len = value.len };

    var best: Match = .none;
    longest(&best, .{ .text = text, .at = same }, value[same..]);
    return best;
}

/// Makes `best` what `value` is at the start of `start`, or of that with more
/// layers, when that is longer.
fn longest(best: *Match, start: Reader, value: []const u8) void {
    var r = start;
    var escapes = false;
    for (value) |v| {
        const c = r.next(r.layers) catch {
            if (best.* == .none) best.* = .unfinished;
            break;
        };
        escapes = escapes or c == '\\' or c == '%';
        if (!is(c, v)) break;
    } else if (best.* != .len or best.len < r.at) best.* = .{ .len = r.at };
    // One more reads something else only where there are escapes, and with a
    // layer that has read none it is as without that one.
    if (r.layers == max_layers or !escapes or !r.decoded) return;
    for ([_]bool{ false, true }) |url| {
        var inner = start;
        inner.urls[inner.layers] = url;
        inner.layers += 1;
        inner.decoded = false;
        longest(best, inner, value);
    }
}

/// Whether `c` stands for `v`: a URL may have a `+` for a space.
fn is(c: u8, v: u8) bool {
    return c == v or (v == ' ' and c == '+');
}

/// What `text` is without the escapes of its `layers` encodings, the outermost
/// first, each one of a URL or else of a string. An escape that is none stands
/// for itself.
const Reader = struct {
    text: []const u8,
    at: usize,
    layers: usize = 0,
    urls: [max_layers]bool = undefined,
    /// Whether the last of them had an escape so far, or there is none.
    decoded: bool = true,
    /// Of a character that an escape is, by layer: the bytes to come.
    held: [max_layers]struct { bytes: [4]u8 = undefined, at: u3 = 0, len: u3 = 0 } = @splat(.{}),

    /// The next byte with the escapes of the first `layers` read.
    fn next(r: *Reader, layers: usize) error{End}!u8 {
        if (layers == 0) {
            if (r.at == r.text.len) return error.End;
            defer r.at += 1;
            return r.text[r.at];
        }
        const held = &r.held[layers - 1];
        if (held.at < held.len) {
            defer held.at += 1;
            return held.bytes[held.at];
        }
        const c = try r.next(layers - 1);
        const url = r.urls[layers - 1];
        if (c != @as(u8, if (url) '%' else '\\')) return c;
        const after = r.*;
        if (if (url) try r.hex(layers - 1, 2) else try r.escape(layers - 1)) |point| {
            // `\xe9` is a byte, and `\u00e9` a character.
            const len = if (url or point >= byte) one: {
                held.bytes[0] = @truncate(point);
                break :one 1;
            } else std.unicode.utf8Encode(point, &held.bytes) catch 0;
            if (len > 0) {
                held.at = 1;
                held.len = len;
                r.decoded = r.decoded or layers == r.layers;
                return held.bytes[0];
            }
        }
        r.* = after;
        return c;
    }

    /// Added to the byte that a `\x` is: past every character, and no part of
    /// the byte.
    const byte = 0x11_0000;

    /// The character that is escaped after a `\`, or the byte and `byte`.
    fn escape(r: *Reader, layers: usize) error{End}!?u21 {
        return switch (try r.next(layers)) {
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            'b' => 8,
            'f' => 12,
            'x' => byte + (try r.hex(layers, 2) orelse return null),
            'u' => {
                const point = try r.unit(layers) orelse return null;
                const high = std.math.cast(u16, point) orelse return point;
                if (!std.unicode.utf16IsHighSurrogate(high)) return point;
                // JSON has a character past U+FFFF in two.
                if (try r.next(layers) != '\\' or try r.next(layers) != 'u') return null;
                const low = std.math.cast(u16, try r.unit(layers) orelse return null) orelse return null;
                return std.unicode.utf16DecodeSurrogatePair(&.{ high, low }) catch null;
            },
            '"', '\\', '/', '\'' => |c| c,
            else => null,
        };
    }

    /// The number after a `\u`: of four digits, or any in braces.
    fn unit(r: *Reader, layers: usize) error{End}!?u21 {
        const after = r.*;
        if (try r.next(layers) != '{') {
            r.* = after;
            return r.hex(layers, 4);
        }
        var n: u21 = 0;
        while (true) {
            const c = try r.next(layers);
            if (c == '}') return if (n < byte) n else null;
            const digit = std.fmt.charToDigit(c, 16) catch return null;
            n = std.math.mul(u21, n, 16) catch return null;
            n += digit;
        }
    }

    /// The number of `digits` hexadecimal digits.
    fn hex(r: *Reader, layers: usize, digits: usize) error{End}!?u21 {
        var n: u21 = 0;
        for (0..digits) |_| n = n * 16 + (std.fmt.charToDigit(try r.next(layers), 16) catch return null);
        return n;
    }
};

// ---------------------------------------------------------------------------

const testing = std.testing;

/// Of a test, at its end.
pub fn forget() void {
    for (secrets.items) |secret| {
        gpa.free(secret.name);
        gpa.free(secret.value);
    }
    secrets.clearAndFree(gpa);
}

fn expectRedacted(text: []const u8, wanted: []const u8) !void {
    const got = try redacted(testing.allocator, text);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(wanted, got);
    // Once more changes nothing.
    const again = try redacted(testing.allocator, got);
    defer testing.allocator.free(again);
    try testing.expectEqualStrings(wanted, again);
}

test "a value is redacted wherever it is, and nothing else is" {
    defer forget();
    try expectRedacted("rt = \"t0k.en\"", "rt = \"t0k.en\"");
    try add("rt", "t0k.en");
    try add("none", "");
    try expectRedacted("", "");
    try expectRedacted("t0k.en", "<redacted rt>");
    try expectRedacted("a t0k.ent0k.en, t0k.e", "a <redacted rt><redacted rt>, t0k.e");
    // One that another starts with, and one of two names: the last.
    try add("long", "t0k.en-2");
    try expectRedacted("t0k.en-2 t0k.en-", "<redacted long> <redacted rt>-");
    try add("S.rt", "t0k.en");
    try expectRedacted("t0k.en", "<redacted S.rt>");
    try add("rt", "t0k.en");
    try expectRedacted("t0k.en", "<redacted rt>");
    // A value that is in what stands for it, or for another.
    try add("rt", "rt");
    try expectRedacted("rt=rt <redacted S.rt>", "<redacted rt>=<redacted rt> <redacted S.rt>");
}

test "a value is redacted as a string, JSON or a URL has it" {
    defer forget();
    const value = "a\"b\\\n é/+ %";
    try add("rt", value);
    const json = try testing.allocator.print("{f}", .{std.json.fmt(value, .{})});
    defer testing.allocator.free(json);
    try expectRedacted(json, "\"<redacted rt>\"");
    // JSON in a string.
    const twice = try testing.allocator.print("{f}", .{std.json.fmt(json, .{})});
    defer testing.allocator.free(twice);
    const got = try redacted(testing.allocator, twice);
    defer testing.allocator.free(got);
    try testing.expect(std.mem.find(u8, got, "<redacted rt>") != null and std.mem.find(u8, got, "b") == null);
    for ([_][]const u8{
        value,
        "a\\\"b\\\\\\n é/+ %",
        "a\\u0022b\\u005c\\u000a \\u00e9\\/+ %",
        "a\\x22b\\\\\\x0a \\u{e9}/+ %",
        "a%22b%5C%0A%20%C3%A9%2F%2B%20%25",
        "a%22b%5c%0a+%c3%a9/%2b+%25",
    }) |text| try expectRedacted(text, "<redacted rt>");
    // One that is an escape as it is.
    try add("escape", "x%25y\\n");
    for ([_][]const u8{ "x%25y\\n", "x%25y\\\\n", "x%2525y%5Cn" }) |text| try expectRedacted(text, "<redacted escape>");
}

test "a value with what looks like an escape is redacted too" {
    defer forget();
    const arena = std.heap.smp_allocator;
    for ([_][]const u8{
        "\\x5c",           "a\\x5cb",      "\\x5c\\x5c\\u005c\\\\x5c", "\\\\", "a\\",     "\\u{5c}n\\n\n", "%5C%255c%",
        "\\%5cx5c",        "\"\\\"",       "\\ud83d\u{1f600}\\",       "+ +",  "\\u{11005c}", "\\x5",          "\\u12 \\q",
        "a\"b\\\n é/+ %", "end\r\n",
    }) |value| {
        try add("rt", value);
        defer forget();
        try expectRedacted(value, "<redacted rt>");
        // Each encoding of it, and each of that, and so on.
        var texts: []const []const u8 = &.{value};
        for (0..max_layers) |_| {
            var next: std.ArrayList([]const u8) = .empty;
            for (texts) |text| {
                const json = try arena.print("{f}", .{std.json.fmt(text, .{})});
                const ascii = try arena.print("{f}", .{std.json.fmt(text, .{ .escape_unicode = true })});
                var bytes: std.ArrayList(u8) = .empty;
                var points: std.ArrayList(u8) = .empty;
                var url: std.ArrayList(u8) = .empty;
                for (text) |c| {
                    try bytes.print(arena, "\\x{x:0>2}", .{c});
                    if (std.ascii.isAlphanumeric(c)) try url.append(arena, c) else try url.print(arena, "%{X:0>2}", .{c});
                    if (c == '\\' or c < ' ') try points.print(arena, "\\u{x:0>4}", .{c}) else try points.append(arena, c);
                }
                for ([_][]const u8{ json[1 .. json.len - 1], ascii[1 .. ascii.len - 1], bytes.items, points.items, url.items }) |encoded| {
                    try expectRedacted(encoded, "<redacted rt>");
                    try next.append(arena, encoded);
                }
            }
            texts = next.items;
        }
    }
    // What is not the value stays, also where an escape is none or is cut off.
    try add("rt", "a\\x5cb");
    for ([_][]const u8{ "a\\b", "a\\\\b", "a\\x5c", "a\\x5", "a\\\\x5c", "a%5Cx5", "a\\u{110000}", "a\\u{ffffffff}b", "\\", "%", "%5" }) |text| try expectRedacted(text, text);
}

test "a text that is cut has no part of a value" {
    defer forget();
    try add("rt", "0123456789");
    for (0..24) |most| {
        const got = try testing.allocator.print("{f}", .{Start{ .text = "body=0123456789&x", .most = most, .more = "..." }});
        defer testing.allocator.free(got);
        try testing.expect(std.mem.find(u8, got, "0") == null);
        try testing.expectEqual(most < 20, std.mem.endsWith(u8, got, "..."));
    }
    // Without one it is as it was.
    for ([_]struct { usize, []const u8 }{ .{ 3, "abc..." }, .{ 4, "abcd" }, .{ 5, "abcd" } }) |case| {
        const most, const wanted = case;
        try testing.expectFmt(wanted, "{f}", .{Start{ .text = "abcd", .most = most, .more = "..." }});
    }

    // The start is cut off, and more may come.
    const text = "one 0123456789 two 01234";
    for (0..text.len + 1) |at| {
        const wanted: usize = if (at > 4 and at < 14) 4 else if (at > 19) 19 else at;
        try testing.expectEqual(wanted, cutBefore(text, at));
    }
}
