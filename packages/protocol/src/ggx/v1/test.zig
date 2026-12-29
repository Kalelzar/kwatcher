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

//! Messages as programs built before schema/ggx.dfl write them. messages.jsonl comes from their handwritten structs, a
//! line for each of `messages`. If a line has to change, old and new programs no longer understand each other.
const std = @import("std");
const ggx = @import("ggx.zig");

const testing = std.testing;
const lines = @embedFile("messages.jsonl");

/// Above 2^53, where a float would lose digits.
const big: u64 = 9_007_199_254_740_993;
const text = "\"quoted\" \\ / \n\t\x01 é 日本 🚀";

/// Some of every kind: every enum value, null and not, empty and filled lists. `M` has the types.
pub fn messages(comptime M: type) struct { [2]M.Batch, [6]M.Scores, [2]M.Blob, [2]M.Question, [5]M.Answer, [10]M.Climb, [16]M.Climbed } {
    const raises: []const M.Raise = &.{
        .{ .card = 115302, .what = .skill, .id = 3, .from = 9, .to = 10, .gain = 0.1, .cost = &.{ .{ .item = 0, .amount = 1_500_000 }, .{ .item = 40001, .amount = 7 } } },
        .{ .card = 115302, .what = .module, .id = 88, .tier = 4, .from = 60, .to = 80, .gain = 1e300, .cost = &.{} },
        .{ .card = -1, .what = .gear, .id = std.math.minInt(i64), .gain = 0, .cost = &.{.{ .item = 0, .amount = std.math.maxInt(i64) }}, .locks = &.{ 0, 2 } },
    };
    const fits: []const M.Fit = &.{
        .{ .modules = &.{ .{ .module = 1, .stats = &.{ 11, 12, 13 } }, .{ .module = 2, .stats = &.{} } }, .gain = 0.25, .low = -0.1, .high = 0.30000000000000004, .rolls = 1234.5, .credits = 9_000_000_000, .per = &.{ 0.1, 5e-324, 1.7976931348623157e308 } },
        .{ .modules = &.{}, .gain = 0, .low = 0, .high = 0, .rolls = 0, .credits = 0, .per = &.{} },
    };
    const links: []const M.Link = &.{
        .{ .out = &.{ 1, 2 }, .in = &.{ 3, 4 }, .goals = &.{
            .{ .quest = 300007, .stages = true, .now = 12, .then = 13, .team = &.{ "115302@1.3", text } },
            .{ .quest = 7, .stages = false, .now = 123456789.125, .then = 1e300, .team = &.{} },
        } },
        .{ .out = &.{}, .in = &.{}, .goals = &.{} },
    };
    return .{
        .{
            .{ .id = std.math.maxInt(u64), .gamedata = "00ff", .bundles = &.{ "aa", "bb" }, .body = "R0dYQgEA/w==" },
            .{ .id = 0, .gamedata = "", .bundles = &.{}, .body = "" },
        },
        .{
            .{ .id = big, .worker = text, .status = .done, .took_ns = std.math.maxInt(i64), .body = "R0dYUw==" },
            .{ .id = 1, .worker = "pc", .status = .done },
            .{ .id = 2, .worker = "pc", .status = .ready },
            .{ .id = 3, .worker = "pc", .status = .redelivered },
            .{ .id = 4, .worker = "pc", .status = .missing },
            .{ .id = 5, .worker = "pc", .status = .failed, .took_ns = -1 },
        },
        .{
            .{ .hash = "0123456789abcdef0123456789abcdef", .body = "ZGF0YQ==" },
            .{ .hash = "", .body = "" },
        },
        .{
            .{ .id = big, .snapshot = "{\"units\":[[1,\"é\"]]}", .quest = 300007, .attr = 4, .party = "115302@1.3,115303@2.1", .memories = "21,22", .fights = 20_000 },
            .{ .id = 1, .snapshot = "", .quest = -1, .party = "", .memories = "", .fights = std.math.maxInt(u32) },
        },
        .{
            .{ .id = big, .status = .done, .wins = 19_999, .fights = 20_000, .mean = 0.1, .errors = 1, .missing = &.{ 220111, -5 }, .why = text, .engine = "abc", .gamedata = "def", .took_ns = 12_345_678_901 },
            .{ .id = 2, .status = .done, .mean = 1e300, .engine = "", .gamedata = "" },
            .{ .id = 3, .status = .unknown, .missing = &.{220111}, .engine = "abc", .gamedata = "def" },
            .{ .id = 4, .status = .unfit, .why = "no such unit", .engine = "abc", .gamedata = "def" },
            .{ .id = 5, .status = .failed, .engine = "abc", .gamedata = "def" },
        },
        .{
            .{ .id = big, .snapshot = text, .attr = 2, .stages = &.{ .{ .stage = 149, .quest = 300149 }, .{ .stage = 150, .quest = 300150 } }, .teams = &.{ .{ .party = "115302@1.3|1@1.1", .memories = "21|" }, .{ .party = text, .memories = "" } }, .search = false, .good = 0.1, .least = 1e300, .minutes = 180, .kind = .link, .bests = &.{ 0, std.math.maxInt(i64) }, .tries = 1, .card = 115302, .scored = 2, .attrs = &.{ 0, 3 }, .keep = false, .seats = &.{ 1, 2, 3 } },
            // Stops the one before it.
            .{ .id = 1, .snapshot = "{}", .stages = &.{}, .teams = &.{} },
            .{ .id = 2, .snapshot = "{}", .stages = &.{}, .teams = &.{}, .kind = .climb },
            .{ .id = 3, .snapshot = "{}", .stages = &.{}, .teams = &.{}, .kind = .score },
            .{ .id = 4, .snapshot = "{}", .stages = &.{}, .teams = &.{}, .kind = .worth },
            .{ .id = 5, .snapshot = "{}", .stages = &.{}, .teams = &.{}, .kind = .coop },
            .{ .id = 6, .snapshot = "{}", .stages = &.{}, .teams = &.{}, .kind = .raise },
            .{ .id = 7, .snapshot = "{}", .stages = &.{}, .teams = &.{}, .kind = .gear },
            .{ .id = 8, .snapshot = "{}", .stages = &.{}, .teams = &.{}, .kind = .link },
            .{ .id = 9, .snapshot = "{}", .stages = &.{}, .teams = &.{}, .kind = .maze },
        },
        .{
            .{ .id = big, .n = std.math.maxInt(u32), .news = .stage, .stage = 149, .quest = 300149, .party = "115302@1.3", .memories = "21", .found = true, .wins = 9, .fights = 10, .mean = 0.1, .why = .weak, .missing = &.{ 1, -1 }, .text = text, .values = &.{ 0, 0.5, 1e300 }, .beat = 0.25, .low = -1.5, .mid = 2, .high = 1e21, .raises = raises, .fits = fits, .links = links, .engine = "abc", .gamedata = "def" },
            .{ .id = 1, .n = 1, .news = .search, .engine = "", .gamedata = "" },
            .{ .id = 1, .n = 2, .news = .stage, .engine = "", .gamedata = "" },
            .{ .id = 1, .n = 3, .news = .score, .engine = "", .gamedata = "" },
            .{ .id = 1, .n = 4, .news = .worth, .engine = "", .gamedata = "" },
            .{ .id = 1, .n = 5, .news = .coop, .engine = "", .gamedata = "" },
            .{ .id = 1, .n = 6, .news = .raise, .raises = raises, .engine = "", .gamedata = "" },
            .{ .id = 1, .n = 7, .news = .gear, .fits = fits, .engine = "", .gamedata = "" },
            .{ .id = 1, .n = 8, .news = .link, .links = links, .engine = "", .gamedata = "" },
            .{ .id = 1, .n = 8, .news = .alive, .engine = "", .gamedata = "" },
            .{ .id = 1, .n = 9, .news = .end, .why = .none, .engine = "", .gamedata = "" },
            .{ .id = 1, .n = 9, .news = .end, .why = .all, .engine = "", .gamedata = "" },
            .{ .id = 1, .n = 9, .news = .end, .why = .unknown, .engine = "", .gamedata = "" },
            .{ .id = 1, .n = 9, .news = .end, .why = .weak, .engine = "", .gamedata = "" },
            .{ .id = 1, .n = 9, .news = .end, .why = .time, .engine = "", .gamedata = "" },
            .{ .id = 1, .n = 9, .news = .end, .why = .failed, .engine = "", .gamedata = "" },
        },
    };
}

test "what older programs send reads as the same message, and is written as the same bytes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var old = std.mem.splitScalar(u8, std.mem.trimEnd(u8, lines, "\r\n"), '\n');
    inline for (messages(ggx)) |kind| for (kind) |message| {
        const line = std.mem.trimEnd(u8, old.next().?, "\r");
        try testing.expectEqualDeep(message, try std.json.parseFromSliceLeaky(@TypeOf(message), a, line, .{}));
        try testing.expectEqualStrings(line, try a.print("{f}", .{std.json.fmt(message, .{})}));
    };
    try testing.expectEqual(null, old.next());
}

test "a roll call and its answer" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const call: ggx.RollCall = .{ .id = big };
    const present: ggx.Present = .{ .id = big, .program = "ggx-worker", .version = "0.2.0", .engine = "abc", .host = "pc", .name = text, .threads = 8, .since = 1, .last = 2, .busy = true, .failing = true, .jobs = 3, .failed = 4, .battles = 5 };
    inline for (.{ call, present }) |m| try testing.expectEqualDeep(m, try std.json.parseFromSliceLeaky(@TypeOf(m), a, try a.print("{f}", .{std.json.fmt(m, .{})}), .{}));
    try testing.expectEqualDeep(
        ggx.Present{ .id = 1, .program = "p", .version = "v", .engine = "e", .host = "h", .name = "n", .threads = 0, .since = 0, .last = 0, .busy = false, .failing = false, .jobs = 0, .failed = 0, .battles = 0 },
        try std.json.parseFromSliceLeaky(ggx.Present, a,
            \\{"id":1,"program":"p","version":"v","engine":"e","host":"h","name":"n"}
        , .{}),
    );
}

test "fields with a default may be missing, and unknown ones ignored" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualDeep(
        ggx.Climb{ .id = 1, .snapshot = "{}", .attr = null, .stages = &.{}, .teams = &.{}, .search = true, .good = 0.98, .least = 0.1, .minutes = 20, .kind = .climb, .bests = &.{}, .tries = 5, .card = 0, .scored = 0, .attrs = &.{}, .keep = true, .seats = &.{} },
        try std.json.parseFromSliceLeaky(ggx.Climb, a,
            \\{"id":1,"snapshot":"{}","stages":[],"teams":[]}
        , .{}),
    );
    try testing.expectEqualDeep(
        ggx.Climbed{ .id = 1, .n = 2, .news = .raise, .stage = 0, .quest = 0, .party = "", .memories = "", .found = false, .wins = 0, .fights = 0, .mean = 0, .why = .none, .missing = &.{}, .text = "", .values = &.{}, .beat = 0, .low = 0, .mid = 0, .high = 0, .raises = &.{.{ .card = 1, .what = .module, .id = 2, .tier = 0, .from = 0, .to = 0, .gain = 3, .cost = &.{}, .locks = &.{} }}, .fits = &.{}, .links = &.{}, .engine = "e", .gamedata = "g" },
        try std.json.parseFromSliceLeaky(ggx.Climbed, a,
            \\{"id":1,"n":2,"news":"raise","raises":[{"card":1,"what":"module","id":2,"gain":3,"cost":[]}],"engine":"e","gamedata":"g"}
        , .{}),
    );
    try testing.expectError(error.MissingField, std.json.parseFromSliceLeaky(ggx.Climbed, a,
        \\{"id":1,"n":2,"news":"end"}
    , .{}));
    const newer =
        \\{"id":1,"worker":"pc","status":"ready","later":[1]}
    ;
    try testing.expectError(error.UnknownField, std.json.parseFromSliceLeaky(ggx.Scores, a, newer, .{}));
    try testing.expectEqualDeep(
        ggx.Scores{ .id = 1, .worker = "pc", .status = .ready, .took_ns = 0, .body = "" },
        try std.json.parseFromSliceLeaky(ggx.Scores, a, newer, .{ .ignore_unknown_fields = true }),
    );
}
