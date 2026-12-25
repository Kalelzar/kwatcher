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

//! What follows a case that failed (KWSPEC design §7.3, §7.4): the search for
//! smaller inputs that fail the same way, the re-runs, and the report (§12.1).
//!
//! The harness goes through the candidates and runs them (src/kwspec/main.dfl,
//! `shrunk`), as it has the values and their types; a `Search` says which are
//! taken, and when to stop.

const std = @import("std");
const run_ = @import("run.zig");

/// How a run of a spec failed, and all that the report says of it: it
/// outlives the run.
pub const Failed = struct {
    arena: std.heap.ArenaAllocator.State,
    name: []const u8,
    doc: []const u8,
    /// The `FILE:LINE` of the spec's defspec.
    defspec: []const u8,
    seed: u64,
    /// A line of the report for each generated argument.
    inputs: []const u8,
    kind: run_.Kind,
    /// The form that failed: its place and text, which the report has, and
    /// the line that tells it from another with the same (`Failure.site`).
    site: []const u8,
    text: []const u8,
    /// The invariant that does not hold, "" for another kind. Two may fail at
    /// one form, of a function both call.
    invariant: []const u8,
    /// Whether `site` tells the form from any other (`Failure.placed`).
    placed: bool,

    /// The failure of `run`, null when it has none.
    pub fn of(gpa: std.mem.Allocator, run: *const run_.Run) error{OutOfMemory}!?*Failed {
        const failure = run.failure orelse return null;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const f = try a.create(Failed);
        f.* = .{
            .arena = undefined,
            .name = try a.dupe(u8, run.name),
            .doc = try a.dupe(u8, run.doc),
            .defspec = try a.dupe(u8, run.site),
            .seed = run.seed,
            .inputs = try a.dupe(u8, run.inputs),
            .kind = failure.kind,
            .site = try a.dupe(u8, failure.site),
            .text = try a.dupe(u8, failure.text),
            .invariant = try a.dupe(u8, failure.invariant),
            .placed = failure.placed,
        };
        f.arena = arena.state;
        return f;
    }

    pub fn destroy(f: *Failed, gpa: std.mem.Allocator) void {
        f.arena.promote(gpa).deinit();
    }

    /// Whether `f` and `other` failed the same way: another way is another
    /// fault, whatever else they have in common.
    fn sameWay(f: *const Failed, other: *const Failed) bool {
        return f.kind == other.kind and std.mem.eql(u8, f.site, other.site) and std.mem.eql(u8, f.invariant, other.invariant);
    }
};

pub const Search = struct {
    gpa: std.mem.Allocator,
    /// The case as it was generated.
    first: *Failed,
    /// The smallest inputs so far that fail as `first` does.
    best: *Failed,
    /// How many candidates were run.
    tries: u32 = 0,
    /// Whether a candidate was taken since the last round began: another
    /// round is to show that none of its candidates fails.
    taken: bool = true,
    /// A candidate was left out for want of tries.
    cut_short: bool = false,
    /// Of the re-runs, how many failed as `best` does, how many another way,
    /// and how many there were.
    same: u32 = 0,
    other: u32 = 0,
    runs: u32 = 0,

    /// How many candidates are run at most, as in DFL's own property tests.
    pub const most_tries = 256;

    /// `failed` is the search's from here on.
    pub fn init(gpa: std.mem.Allocator, failed: *Failed) Search {
        return .{ .gpa = gpa, .first = failed, .best = failed };
    }

    pub fn deinit(s: *Search) void {
        if (s.best != s.first) s.best.destroy(s.gpa);
        s.first.destroy(s.gpa);
    }

    /// Whether to go through the candidates once more. After the last round
    /// none of the candidates of `best` fails, unless the search was cut
    /// short. There is no round when no candidate could be told to fail as
    /// the case did.
    pub fn round(s: *Search) bool {
        if (!s.taken or s.cut_short or !s.first.placed) return false;
        s.taken = false;
        return true;
    }

    /// Whether another candidate may be run, asked when there is one.
    pub fn may(s: *Search) bool {
        if (s.tries >= most_tries) s.cut_short = true;
        return !s.cut_short;
    }

    /// What became of a candidate, `got` null when it passed or did not run;
    /// `got` is the search's from here on. Whether it takes the place of
    /// `best`.
    pub fn take(s: *Search, got: ?*Failed) bool {
        s.tries += 1;
        const failed = got orelse return false;
        if (!failed.sameWay(s.first)) {
            failed.destroy(s.gpa);
            return false;
        }
        if (s.best != s.first) s.best.destroy(s.gpa);
        s.best = failed;
        s.taken = true;
        return true;
    }

    /// What became of a re-run of `best`, as `take` is told it.
    pub fn again(s: *Search, got: ?*Failed) void {
        s.runs += 1;
        const failed = got orelse return;
        defer failed.destroy(s.gpa);
        if (failed.sameWay(s.first)) s.same += 1 else s.other += 1;
    }

    /// The report (§12.1). `case` is its line that says which case it is, ""
    /// for a spec without arguments, which has no inputs either.
    pub fn report(s: *const Search, case: []const u8, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const f = s.best;
        try w.print("spec {s}: failed: {t}\n  {s}\n  defspec at {s}\n  seed {d}\n", .{ f.name, f.kind, f.doc, f.defspec, f.seed });
        if (case.len > 0) {
            try w.print("{s}{s}", .{ case, f.inputs });
            // Not told by their text: `kwspec:cut` leaves out some of it.
            if (s.best != s.first) try w.print("  shrunk from\n{s}", .{s.first.inputs});
            if (!s.first.placed)
                try w.writeAll("  not fully minimal: no smaller input was tried, as only a debug build says where an error was raised\n")
            else if (s.cut_short)
                try w.print("  not fully minimal: {d} smaller inputs were tried, and there are more\n", .{s.tries})
            else
                try w.writeAll("  fully minimal\n");
        }
        try s.ratio(w);
        try w.print("at {s}\n{s}", .{ f.site[0 .. std.mem.findScalar(u8, f.site, '\n') orelse f.site.len], f.text });
    }

    /// How often the case failed when it ran again (§7.4).
    fn ratio(s: *const Search, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("  failed {d} of {d} re-runs", .{ s.same, s.runs });
        if (!s.first.placed) try w.writeAll(", by an error raised anywhere");
        if (s.other > 0) try w.print(", and {d} another way", .{s.other});
        try w.writeAll(if (s.same < s.runs) ": likely race\n" else "\n");
    }
};

// ---------------------------------------------------------------------------

const testing = std.testing;

/// The failure of a run of a spec with the argument `qty`.
fn failing(qty: []const u8, kind: run_.Kind, site: []const u8) !*Failed {
    return breaking(qty, kind, site, "");
}

/// As `failing`, of the invariant `invariant`.
fn breaking(qty: []const u8, kind: run_.Kind, site: []const u8, invariant: []const u8) !*Failed {
    var inputs_buf: [64]u8 = undefined;
    const run: run_.Run = .{
        .gpa = testing.allocator,
        .proc = undefined,
        .name = "a-spec",
        .doc = "A spec.",
        .site = "specs/x.dfl:9",
        .seed = 7,
        .inputs = try std.mem.print(&inputs_buf, "    qty = {s}\n", .{qty}),
        .failure = .{ .kind = kind, .site = site, .text = "  what\n", .invariant = invariant },
    };
    return (try Failed.of(testing.allocator, &run)).?;
}

fn expectReport(s: *const Search, case: []const u8, wanted: []const u8) !void {
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try s.report(case, &w);
    try testing.expectEqualStrings(wanted, w.buffered());
}

test "a candidate is taken when it fails with the kind and at the site the case did, and in no other way" {
    const here = "x.dfl:3: (check (< qty 100))";
    var s: Search = .init(testing.allocator, try failing("4000", .check, here));
    defer s.deinit();
    try testing.expect(s.round());
    try testing.expect(!s.take(null)); // it passed
    try testing.expect(!s.take(try failing("0", .@"await-timeout", here)));
    try testing.expect(!s.take(try failing("1", .check, "x.dfl:4: (check (< qty 100))")));
    try testing.expectEqualStrings("    qty = 4000\n", s.best.inputs);
    try testing.expect(s.take(try failing("2000", .check, here)));
    try testing.expect(s.take(try failing("100", .check, here)));
    try testing.expect(s.round());
    try testing.expect(!s.take(null));
    try testing.expect(!s.round());
    for (0..10) |_| s.again(try failing("100", .check, here));
    try expectReport(&s, "  case 2 of 10\n",
        \\spec a-spec: failed: check
        \\  A spec.
        \\  defspec at specs/x.dfl:9
        \\  seed 7
        \\  case 2 of 10
        \\    qty = 100
        \\  shrunk from
        \\    qty = 4000
        \\  fully minimal
        \\  failed 10 of 10 re-runs
        \\at x.dfl:3: (check (< qty 100))
        \\  what
        \\
    );
}

test "a form is told from another at its place and with its text, and the report has the place and the text alone" {
    const here = "x.dfl:3: (check #f)\n9 form%0";
    const beside = "x.dfl:3: (check #f)\n20 form%0";
    const made_with_it = "x.dfl:3: (check #f)\n9 form%1";
    var s: Search = .init(testing.allocator, try failing("255", .check, here));
    defer s.deinit();
    try testing.expect(!s.take(try failing("1", .check, beside)));
    try testing.expect(!s.take(try failing("1", .check, made_with_it)));
    try testing.expect(s.take(try failing("100", .check, here)));
    for (0..9) |_| s.again(try failing("100", .check, here));
    s.again(try failing("100", .check, beside));
    try expectReport(&s, "",
        \\spec a-spec: failed: check
        \\  A spec.
        \\  defspec at specs/x.dfl:9
        \\  seed 7
        \\  failed 9 of 10 re-runs, and 1 another way: likely race
        \\at x.dfl:3: (check #f)
        \\  what
        \\
    );
}

test "of an error whose place is not known no smaller input is looked for, and the report says so" {
    var s: Search = .init(testing.allocator, try failing("255", .@"error", "the body of the spec"));
    defer s.deinit();
    s.first.placed = false;
    try testing.expect(!s.round());
    for (0..10) |_| s.again(try failing("255", .@"error", "the body of the spec"));
    try expectReport(&s, "  case 2 of 10\n",
        \\spec a-spec: failed: error
        \\  A spec.
        \\  defspec at specs/x.dfl:9
        \\  seed 7
        \\  case 2 of 10
        \\    qty = 255
        \\  not fully minimal: no smaller input was tried, as only a debug build says where an error was raised
        \\  failed 10 of 10 re-runs, by an error raised anywhere
        \\at the body of the spec
        \\  what
        \\
    );
}

test "a candidate that breaks another invariant is not taken" {
    var s: Search = .init(testing.allocator, try breaking("9", .invariant, "s", "small"));
    defer s.deinit();
    try testing.expect(!s.take(try breaking("0", .invariant, "s", "even")));
    try testing.expect(s.take(try breaking("5", .invariant, "s", "small")));
}

test "a case that does not fail each time it runs again is a likely race" {
    for ([_]struct { u32, u32, []const u8 }{
        .{ 10, 0, "  failed 10 of 10 re-runs\n" },
        .{ 9, 0, "  failed 9 of 10 re-runs: likely race\n" },
        .{ 0, 0, "  failed 0 of 10 re-runs: likely race\n" },
        // It fails each time, but not of one fault.
        .{ 7, 3, "  failed 7 of 10 re-runs, and 3 another way: likely race\n" },
    }) |case| {
        const same, const other, const wanted = case;
        var s: Search = .init(testing.allocator, try failing("1", .check, "s"));
        defer s.deinit();
        for (0..same) |_| s.again(try failing("1", .check, "s"));
        for (0..other) |_| s.again(try failing("1", .crash, "s"));
        for (same + other..10) |_| s.again(null);
        var buf: [128]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try s.ratio(&w);
        try testing.expectEqualStrings(wanted, w.buffered());
    }
}

test "a search ends after most_tries candidates, and says that it did not finish only when one was left" {
    for ([_]bool{ true, false }) |one_left| {
        var s: Search = .init(testing.allocator, try failing("5", .check, "s"));
        defer s.deinit();
        try testing.expect(s.round());
        for (0..Search.most_tries) |_| {
            try testing.expect(s.may());
            try testing.expect(!s.take(null));
        }
        if (one_left) try testing.expect(!s.may());
        try testing.expect(!s.round());
        try expectReport(&s, "  case 1 of 1\n", if (one_left)
            \\spec a-spec: failed: check
            \\  A spec.
            \\  defspec at specs/x.dfl:9
            \\  seed 7
            \\  case 1 of 1
            \\    qty = 5
            \\  not fully minimal: 256 smaller inputs were tried, and there are more
            \\  failed 0 of 0 re-runs
            \\at s
            \\  what
            \\
        else
            \\spec a-spec: failed: check
            \\  A spec.
            \\  defspec at specs/x.dfl:9
            \\  seed 7
            \\  case 1 of 1
            \\    qty = 5
            \\  fully minimal
            \\  failed 0 of 0 re-runs
            \\at s
            \\  what
            \\
        );
    }
}

test "the report of a spec without arguments says nothing of inputs" {
    var s: Search = .init(testing.allocator, try failing("", .check, "s"));
    defer s.deinit();
    s.again(try failing("", .check, "s"));
    try expectReport(&s, "",
        \\spec a-spec: failed: check
        \\  A spec.
        \\  defspec at specs/x.dfl:9
        \\  seed 7
        \\  failed 1 of 1 re-runs
        \\at s
        \\  what
        \\
    );
}
