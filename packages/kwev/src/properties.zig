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

//! What a recorded event's properties say, read back from their ZON text
//! (`kwev.zig`, `writeRecordProperties`):
//!
//!     .{.correlation_id="<hex-64>",.at=1520,.dur=310,.wait=4100,.err="NotFound",.http_status=404}
//!
//! Everything is optional and unknown fields are skipped, so this reads
//! files of every version.

const std = @import("std");
const CorrelationID = @import("kw-core").correlation.CorrelationID;

/// `HDRA.Version` of files whose events have `at` and `dur`. In older ones a
/// missing `err` says nothing about how the event ended.
pub const format_version: u16 = 2;

/// Shorter waits aren't recorded.
pub const min_wait_us = std.time.us_per_ms;

pub const Properties = struct {
    attempts: u8 = 0,
    correlation_id: CorrelationID = .unset,
    /// When a consumer picked the event up, in microseconds after the
    /// trace's timestamp. Negative when the clock of the machine that began
    /// the trace is ahead. Without a correlation id: since 1970.
    at: ?i64 = null,
    /// Picked up to done, in microseconds.
    dur: ?u64 = null,
    /// Enqueued to picked up, in microseconds. Null below `min_wait_us`, and
    /// for calls that never queued.
    wait: ?u64 = null,
    /// The error the handler ended with, as written: a name with characters
    /// that ZON escapes keeps its escapes.
    err: ?[]const u8 = null,
    /// Served or received by an HTTP driver.
    http_status: ?u16 = null,
    /// The payload has fingerprints in place of secrets.
    redacted: bool = false,

    /// The wall clock at pick-up, in nanoseconds since 1970.
    pub fn pickedUpNs(self: Properties) ?i128 {
        const at = self.at orelse return null;
        return @as(i128, self.correlation_id.timestamp) + @as(i128, at) * std.time.ns_per_us;
    }
};

/// `now_ns` relative to the trace's timestamp, in microseconds.
pub fn sinceTrace(now_ns: i128, correlation_id: CorrelationID) i64 {
    const us = @divFloor(now_ns - @as(i128, correlation_id.timestamp), std.time.ns_per_us);
    return std.math.lossyCast(i64, us);
}

/// Reads `text`, which `err` keeps pointing into. A field whose value isn't
/// what it should be is left at its default. Null when `text` is no ZON
/// struct of named fields.
pub fn parse(text: []const u8) ?Properties {
    var result = Properties{};
    var it = Fields{ .rest = std.mem.trim(u8, text, " \t\r\n") };
    if (!std.mem.startsWith(u8, it.rest, ".{")) return null;
    it.rest = it.rest[2..];
    while (it.next() catch return null) |field| {
        const v = field.value;
        switch (std.meta.stringToEnum(std.meta.FieldEnum(Properties), field.name) orelse continue) {
            .attempts => result.attempts = std.fmt.parseInt(u8, v, 10) catch 0,
            .correlation_id => result.correlation_id = CorrelationID.parse(string(v) orelse continue) orelse .unset,
            .at => result.at = std.fmt.parseInt(i64, v, 10) catch null,
            .dur => result.dur = std.fmt.parseInt(u64, v, 10) catch null,
            .wait => result.wait = std.fmt.parseInt(u64, v, 10) catch null,
            .err => result.err = string(v),
            .http_status => result.http_status = std.fmt.parseInt(u16, v, 10) catch null,
            .redacted => result.redacted = std.mem.eql(u8, v, "true"),
        }
    }
    return result;
}

fn string(value: []const u8) ?[]const u8 {
    if (value.len < 2 or value[0] != '"') return null;
    return value[1 .. value.len - 1];
}

/// The `.name = value` pairs of one struct, values unparsed.
const Fields = struct {
    rest: []const u8,

    const Field = struct { name: []const u8, value: []const u8 };

    fn next(self: *Fields) error{Malformed}!?Field {
        self.skip(" \t\r\n,");
        if (self.rest.len == 0) return error.Malformed;
        if (self.rest[0] == '}') return if (self.rest.len == 1) null else error.Malformed;
        if (self.rest[0] != '.') return error.Malformed;
        const eq = std.mem.findScalar(u8, self.rest, '=') orelse return error.Malformed;
        const name = std.mem.trim(u8, self.rest[1..eq], " \t\r\n");
        self.rest = self.rest[eq + 1 ..];
        self.skip(" \t\r\n");
        const end = try self.valueEnd();
        const value = std.mem.trim(u8, self.rest[0..end], " \t\r\n");
        if (name.len == 0 or value.len == 0) return error.Malformed;
        self.rest = self.rest[end..];
        return .{ .name = name, .value = value };
    }

    fn skip(self: *Fields, chars: []const u8) void {
        self.rest = std.mem.trimStart(u8, self.rest, chars);
    }

    /// Up to the comma or brace that ends the value, past nested structs
    /// and strings.
    fn valueEnd(self: *Fields) error{Malformed}!usize {
        var depth: usize = 0;
        var quoted = false;
        var i: usize = 0;
        while (i < self.rest.len) : (i += 1) {
            const c = self.rest[i];
            if (quoted) {
                if (c == '\\') i += 1 else if (c == '"') quoted = false;
                continue;
            }
            switch (c) {
                '"' => quoted = true,
                '{' => depth += 1,
                '}' => {
                    if (depth == 0) return i;
                    depth -= 1;
                },
                ',' => if (depth == 0) return i,
                else => {},
            }
        }
        return error.Malformed;
    }
};

const test_hex = "18cbd2135d8d662d01deed35ec0486915c00cc8ffe30000000deed35ec429238";

test "parse: everything, nothing, and files from before" {
    const all = parse(".{.attempts=2,.correlation_id=\"" ++ test_hex ++
        "\",.at=-15,.dur=310,.wait=4100,.err=\"NotFound\",.http_status=404,.redacted=true}").?;
    try std.testing.expectEqualDeep(Properties{
        .attempts = 2,
        .correlation_id = CorrelationID.parse(test_hex).?,
        .at = -15,
        .dur = 310,
        .wait = 4100,
        .err = "NotFound",
        .http_status = 404,
        .redacted = true,
    }, all);
    try std.testing.expectEqual(@as(i128, 0x18cbd2135d8d662d) - 15_000, all.pickedUpNs().?);

    try std.testing.expectEqualDeep(Properties{}, parse(".{}").?);
    try std.testing.expectEqual(null, parse(".{}").?.pickedUpNs());
    const old = parse(".{ .attempts = 0, .correlation_id = \"" ++ test_hex ++ "\" }").?;
    try std.testing.expectEqual(CorrelationID.parse(test_hex).?, old.correlation_id);
    try std.testing.expectEqual(null, old.dur);
}

test "parse: skips what it doesn't know, whatever is in it" {
    const p = parse(".{.new=.{.dur=1,.s=\"},.dur=2\"},.odd=\"a\\\"},.dur=3\",.dur=7,.later=.x}").?;
    try std.testing.expectEqual(7, p.dur);
    // A value of the wrong kind is no value.
    try std.testing.expectEqualDeep(Properties{}, parse(".{.dur=\"7\",.err=7,.http_status=70000,.correlation_id=\"x\"}").?);
}

test "parse: refuses text that isn't a struct" {
    for ([_][]const u8{ "", "{}", ".{", ".{.a", ".{.a=", ".{.a=1", ".{.a=\"}", ".{.=1}", ".{.a=}", ".{1,2}", ".{} x", "zon" }) |text|
        try std.testing.expectEqual(null, parse(text));
}

test "sinceTrace: rounds down and doesn't overflow" {
    var id = CorrelationID.parse(test_hex).?;
    id.timestamp = 1_000_000;
    try std.testing.expectEqual(1, sinceTrace(1_001_999, id));
    try std.testing.expectEqual(-1, sinceTrace(999_999, id));
    id.timestamp = std.math.maxInt(u64);
    try std.testing.expectEqual(@divFloor(-@as(i128, std.math.maxInt(u64)), 1000), sinceTrace(0, id));
    // No correlation id: since 1970.
    try std.testing.expectEqual(5, sinceTrace(5_000, .unset));
}
