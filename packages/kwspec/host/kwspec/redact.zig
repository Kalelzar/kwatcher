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
        .secret => |name| try out.print(allocator, marker, .{name}),
    };
    return out.toOwnedSlice(allocator);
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
            .secret => |name| {
                if (left == 0) return w.writeAll(s.more);
                try w.print(marker, .{name});
                left -|= marker.len - "{s}".len + name.len;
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

/// `text` in order: what it says, and the names of the values in it.
const Pieces = struct {
    text: []const u8,
    at: usize = 0,

    fn next(p: *Pieces) ?union(enum) { text: []const u8, secret: []const u8 } {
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
                    return .{ .secret = f.name };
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

const Found = union(enum) { none, unfinished, found: struct { len: usize, name: []const u8 } };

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
                best = .{ .found = .{ .len = len, .name = secret.name } };
            },
        }
    }
    return best;
}

const Match = union(enum) { none, unfinished, len: usize };

/// Whether `text` starts with `value`: as it is, or as a DFL or a JSON string
/// or a URL has it, also a string in a string. So before each byte there may
/// be any number of `\`.
fn match(text: []const u8, value: []const u8) Match {
    var i: usize = 0;
    var j: usize = 0;
    var escaped = false;
    while (j < value.len) {
        const before = i;
        while (i < text.len and text[i] == '\\') i += 1;
        if (value[j] == '\\') {
            while (backslash(text[i..], i > before)) |len| i += len;
            if (i == before) return if (i == text.len) .unfinished else .none;
            while (j < value.len and value[j] == '\\') j += 1;
            escaped = true;
            continue;
        }
        escaped = escaped or i > before;
        if (i == text.len) return .unfinished;
        const rest = text[i..];
        const c = value[j];
        // As it is, `%25` starts with a `%` too.
        if (c == '%' and percent(rest) == '%') switch (match(rest[3..], value[j + 1 ..])) {
            .len => |len| return .{ .len = i + 3 + len },
            .none, .unfinished => {},
        };
        if (rest[0] == c or (c == ' ' and rest[0] == '+')) {
            i += 1;
            j += 1;
        } else if (percent(rest) == c) {
            i += 3;
            j += 1;
        } else if (if (escaped) unescaped(rest) else null) |u| {
            const bytes = u.bytes[0..u.count];
            if (!std.mem.startsWith(u8, value[j..], bytes)) return .none;
            i += u.len;
            j += bytes.len;
        } else {
            // An escape that is cut off: the longest is `\u{10ffff}`.
            return if ((escaped or rest[0] == '%') and rest.len < "u{10ffff}".len) .unfinished else .none;
        }
        escaped = false;
    }
    return .{ .len = i };
}

/// The length of the `\` that `text` starts with. `escaped`: whether one is
/// before it.
fn backslash(text: []const u8, escaped: bool) ?usize {
    if (text.len == 0) return null;
    if (text[0] == '\\') return 1;
    if (percent(text) == '\\') return 3;
    const u = (if (escaped) unescaped(text) else null) orelse return null;
    return if (u.bytes[0] == '\\') u.len else null;
}

/// The byte that the `%XX` at the start of `text` is.
fn percent(text: []const u8) ?u8 {
    if (text.len < 3 or text[0] != '%') return null;
    return std.fmt.parseInt(u8, text[1..3], 16) catch null;
}

/// What the escape is that `text` has after its `\`, and how long it is there.
fn unescaped(text: []const u8) ?struct { len: usize, bytes: [4]u8, count: usize } {
    const c: u8 = switch (text[0]) {
        'n' => '\n',
        'r' => '\r',
        't' => '\t',
        'b' => 8,
        'f' => 12,
        'x' => {
            if (text.len < 3) return null;
            const byte = std.fmt.parseInt(u8, text[1..3], 16) catch return null;
            return .{ .len = 3, .bytes = .{ byte, 0, 0, 0 }, .count = 1 };
        },
        'u' => {
            const digits, const len = if (std.mem.cutPrefix(u8, text, "u{")) |rest| braced: {
                const digits = (std.mem.cutScalar(u8, rest, '}') orelse return null)[0];
                break :braced .{ digits, digits.len + 3 };
            } else if (text.len < 5) return null else .{ text[1..5], 5 };
            const point = std.fmt.parseInt(u21, digits, 16) catch return null;
            var bytes: [4]u8 = undefined;
            const count = std.unicode.utf8Encode(point, &bytes) catch return null;
            return .{ .len = len, .bytes = bytes, .count = count };
        },
        else => return null,
    };
    return .{ .len = 1, .bytes = .{ c, 0, 0, 0 }, .count = 1 };
}

// ---------------------------------------------------------------------------

const testing = std.testing;

fn forget() void {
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
