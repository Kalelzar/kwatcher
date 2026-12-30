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
//! taken, and when to stop. For an `:integration` suite there is no search.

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
    /// A line of the report for each channel with an upstream, and for each
    /// fault injected.
    upstreams: []const u8,
    /// A line of the report for each generated argument.
    inputs: []const u8,
    /// Or `run_.harness_error`.
    kind: ?run_.Kind,
    /// The form that failed: its place and text, which the report has, and
    /// the line that tells it from another with the same (`Failure.site`).
    site: []const u8,
    text: []const u8,
    /// The invariant that does not hold, "" for another kind. Two may fail at
    /// one form, of a function both call.
    invariant: []const u8,
    /// What failed in a used spec, and by which `use`s (`Failure.within`).
    within: []const u8,
    /// Whether `site` tells the form from any other (`Failure.placed`).
    placed: bool,

    /// The failure of `run`, null when it has none.
    pub fn of(gpa: std.mem.Allocator, run: *const run_.Run) error{OutOfMemory}!?*Failed {
        const failure = run.failure orelse return null;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        var upstreams: std.ArrayList(u8) = .empty;
        for (run.channels) |c| if (c.upstream.len > 0) try upstreams.print(a, "  passthrough of {s} to {s}\n", .{ c.name, c.upstream });
        // The faults the run injected, each once.
        for (run.proc.forwards.items) |forward| {
            if (forward.delay_ms == 0) continue;
            const line = try a.print("  fault on {s}: delay {d} ms\n", .{ forward.request.channel, forward.delay_ms });
            if (std.mem.find(u8, upstreams.items, line) == null) try upstreams.appendSlice(a, line);
        }
        const f = try a.create(Failed);
        f.* = .{
            .arena = undefined,
            .name = try a.dupe(u8, run.name),
            .doc = try a.dupe(u8, run.doc),
            .defspec = try a.dupe(u8, run.site),
            .seed = run.seed,
            .upstreams = upstreams.items,
            .inputs = try a.dupe(u8, run.inputs),
            .kind = failure.kind,
            .site = try a.dupe(u8, failure.site),
            .text = try a.dupe(u8, failure.text),
            .invariant = try a.dupe(u8, failure.invariant),
            .within = try a.dupe(u8, failure.within),
            .placed = failure.placed,
        };
        f.arena = arena.state;
        return f;
    }

    pub fn destroy(f: *Failed, gpa: std.mem.Allocator) void {
        f.arena.promote(gpa).deinit();
    }

    /// Whether it says anything of the SUT. Else no smaller input is looked
    /// for, and it does not run again.
    pub fn isVerdict(f: *const Failed) bool {
        return run_.isVerdict(f.kind);
    }

    /// The harness's (§5.1).
    pub fn exitStatus(f: *const Failed) u8 {
        return if (f.isVerdict()) 1 else 3;
    }

    /// What the summary of a suite run says of it (§5.1).
    pub fn summary(f: *const Failed) []const u8 {
        return switch (f.kind orelse return "harness error") {
            .environment => "environment",
            inline else => |kind| "failed " ++ @tagName(kind),
        };
    }

    /// Whether `f` and `other` failed the same way: another way is another
    /// fault, whatever else they have in common. Of two errors of one body
    /// nobody can say, when the place of either is not known.
    fn sameWay(f: *const Failed, other: *const Failed) enum { yes, no, unknown } {
        if (f.kind != other.kind or !std.mem.eql(u8, f.invariant, other.invariant) or !std.mem.eql(u8, f.within, other.within)) return .no;
        if (f.placed and other.placed) return if (std.mem.eql(u8, f.site, other.site)) .yes else .no;
        return if (std.mem.eql(u8, f.shown(), other.shown())) .unknown else .no;
    }

    /// Says why the spec has no verdict, for whoever runs the harness.
    fn reportNoVerdict(f: *const Failed, case: []const u8, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{s}: the spec '{s}': {s}", .{ if (f.kind) |kind| @tagName(kind) else "harness error", f.name, std.mem.trimStart(u8, f.text, " ") });
        if (case.len > 0) try w.print("{s}{s}  seed {d}\n", .{ case, f.inputs, f.seed });
        try w.print("at {s}\n", .{f.shown()});
    }

    /// What the report has of `site`.
    fn shown(f: *const Failed) []const u8 {
        return run_.shownSite(f.site);
    }
};

pub const Search = struct {
    gpa: std.mem.Allocator,
    /// The case as it was generated.
    first: *Failed,
    /// The smallest inputs so far that fail as `first` does.
    best: *Failed,
    /// Whether the suite is `:integration`: no smaller input is looked for, to
    /// spare the real providers it reaches (§7.4).
    integration: bool = false,
    /// How many candidates were run.
    tries: u32 = 0,
    /// Of them, how many failed and were not taken only because nobody can
    /// say whether they failed as `first` did.
    unverified: u32 = 0,
    /// Whether a candidate was taken since the last round began: another
    /// round is to show that none of its candidates fails.
    taken: bool = true,
    /// A candidate was left out for want of tries.
    cut_short: bool = false,
    /// Of the re-runs, how many failed as `best` does, how many another way,
    /// of how many nobody can say which, and how many there were.
    same: u32 = 0,
    other: u32 = 0,
    unknown: u32 = 0,
    runs: u32 = 0,
    /// The re-runs that came to no verdict, which `runs` leaves out (`ratio`).
    no_verdict: u32 = 0,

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
    /// none of the candidates of `best` is known to fail as the case did,
    /// unless the search was cut short. There is no round when no candidate
    /// could be told to, nor for a case without a verdict or of an
    /// `:integration` suite.
    pub fn round(s: *Search) bool {
        if (s.integration or !s.first.isVerdict() or !s.taken or s.cut_short or !s.first.placed) return false;
        s.taken = false;
        return true;
    }

    /// Whether another candidate may be run, asked when there is one.
    pub fn may(s: *Search) bool {
        if (s.tries >= most_tries) s.cut_short = true;
        return !s.cut_short;
    }

    /// What became of a candidate, `got` null when it passed or did not run.
    /// One that came to no verdict is not taken, like one that did not run;
    /// `got` is the search's from here on. Whether it takes the place of
    /// `best`.
    pub fn take(s: *Search, got: ?*Failed) bool {
        s.tries += 1;
        const failed = got orelse return false;
        const same = failed.sameWay(s.first);
        if (same != .yes) {
            if (same == .unknown) s.unverified += 1;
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
        const failed = got orelse {
            s.runs += 1;
            return;
        };
        defer failed.destroy(s.gpa);
        if (!failed.isVerdict()) {
            s.no_verdict += 1;
            return;
        }
        s.runs += 1;
        switch (failed.sameWay(s.first)) {
            .yes => s.same += 1,
            .no => s.other += 1,
            .unknown => s.unknown += 1,
        }
    }

    /// The report (§12.1). `case` is its line that says which case it is, ""
    /// for a spec without arguments, which has no inputs either.
    pub fn report(s: *const Search, case: []const u8, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const f = s.best;
        if (!f.isVerdict()) return f.reportNoVerdict(case, w);
        try w.print("spec {s}: failed: {t}\n  {s}\n  defspec at {s}\n  seed {d}\n{s}", .{ f.name, f.kind.?, f.doc, f.defspec, f.seed, f.upstreams });
        if (case.len > 0) {
            try w.print("{s}{s}", .{ case, f.inputs });
            // Not told by their text: `kwspec:cut` leaves out some of it.
            if (s.best != s.first) try w.print("  shrunk from\n{s}", .{s.first.inputs});
            if (s.integration)
                try w.writeAll("  not shrunk (integration suite)\n")
            else if (!s.first.placed)
                try w.writeAll("  not fully minimal: no smaller input was tried, as it is not known where the error was raised\n")
            else if (s.cut_short)
                try w.print("  not fully minimal: {d} smaller inputs were tried, and there are more\n", .{s.tries})
            else if (s.unverified > 0)
                try w.print("  could not be verified as fully minimal: of {d} smaller inputs tried, {d} raised an error through too many calls to tell whether it is the same one\n", .{ s.tries, s.unverified })
            else
                try w.writeAll("  fully minimal\n");
        }
        try s.ratio(w);
        try w.print("at {s}\n{s}", .{ f.shown(), f.text });
    }

    /// How often the case failed when it ran again (§7.4). An error whose
    /// place is not known is said neither to be the case's nor to be another,
    /// and so makes no race. Nor does a re-run without a verdict; of an
    /// `:integration` suite it is still one of those the ratio is over.
    fn ratio(s: *const Search, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const over = if (s.integration) s.runs + s.no_verdict else s.runs;
        if (s.first.placed)
            try w.print("  failed {d} of {d} re-runs", .{ s.same, over })
        else
            try w.print("  raised an error in {d} of {d} re-runs, not known to be the same one", .{ s.unknown, over });
        if (s.other > 0) try w.print(", and {d} another way", .{s.other});
        if (s.first.placed and s.unknown > 0) try w.print(", and {d} by an error not known to be the same one", .{s.unknown});
        if (s.no_verdict > 0) try w.print(", and {d}{s} came to no verdict", .{ s.no_verdict, if (s.integration) "" else " more" });
        try w.writeAll(if (s.same + s.unknown < s.runs) ": likely race\n" else "\n");
        if (!s.first.placed or s.unknown > 0) try w.writeAll("  (a debug build knows where an error was raised, unless it came through thousands of calls)\n");
    }
};

// ---------------------------------------------------------------------------

const testing = std.testing;
const process = @import("process.zig");
const records = @import("records.zig");

/// A process of which `Failed.of` reads the forwards, these, and no more.
fn withForwards(forwards: []*process.Forward) process.Process {
    var proc: process.Process = undefined;
    proc.forwards = .fromOwnedSlice(forwards);
    return proc;
}

/// The failure of a run of a spec with the argument `qty`.
fn failing(qty: []const u8, kind: ?run_.Kind, site: []const u8) !*Failed {
    return breaking(qty, kind, site, "");
}

/// As `failing`, of the invariant `invariant`.
fn breaking(qty: []const u8, kind: ?run_.Kind, site: []const u8, invariant: []const u8) !*Failed {
    var inputs_buf: [64]u8 = undefined;
    const run: run_.Run = .{
        .gpa = testing.allocator,
        .proc = withForwards(&.{}),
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

test "a report names what passes on and to where, and each fault once, after the seed" {
    var requests = [_]records.Record{
        .{ .channel = "idp", .driver = .http_client, .op = "request", .correlation = null },
        .{ .channel = "prices", .driver = .http_client, .op = "request", .correlation = null },
    };
    var forwards: [5]process.Forward = undefined;
    var listed: [5]*process.Forward = undefined;
    for (&forwards, &listed, [_]struct { usize, u64 }{ .{ 0, 300 }, .{ 1, 0 }, .{ 0, 300 }, .{ 1, 300 }, .{ 0, 20 } }) |*f, *l, of| {
        f.* = .{ .request = &requests[of[0]], .upstream = "", .arena = undefined, .since_ms = 0, .delay_ms = of[1] };
        l.* = f;
    }
    const run: run_.Run = .{
        .gpa = testing.allocator,
        .proc = withForwards(&listed),
        .name = "a-spec",
        .doc = "A spec.",
        .site = "specs/x.dfl:9",
        .seed = 7,
        .channels = &.{
            .{ .name = "idp", .driver = .http_client, .mount = "idp", .upstream = "https://auth.example" },
            .{ .name = "amqp", .driver = .amqp, .mount = "amqp" },
            .{ .name = "prices", .driver = .http_client, .mount = "prices", .upstream = "http://127.0.0.1:1" },
        },
        .failure = .{ .kind = .check, .site = "x.dfl:3: (check #f)", .text = "  what\n" },
    };
    var s: Search = .init(testing.allocator, (try Failed.of(testing.allocator, &run)).?);
    defer s.deinit();
    try expectReport(&s, "",
        \\spec a-spec: failed: check
        \\  A spec.
        \\  defspec at specs/x.dfl:9
        \\  seed 7
        \\  passthrough of idp to https://auth.example
        \\  passthrough of prices to http://127.0.0.1:1
        \\  fault on idp: delay 300 ms
        \\  fault on prices: delay 300 ms
        \\  fault on idp: delay 20 ms
        \\  failed 0 of 0 re-runs
        \\at x.dfl:3: (check #f)
        \\  what
        \\
    );
}

test "a summary names the kind of a failure, and what is no verdict" {
    for ([_]struct { ?run_.Kind, []const u8, u8 }{
        .{ .check, "failed check", 1 },
        .{ .@"await-timeout", "failed await-timeout", 1 },
        .{ .environment, "environment", 3 },
        .{ run_.harness_error, "harness error", 3 },
    }) |case| {
        const kind, const says, const status = case;
        const failed = try failing("1", kind, "x.dfl:3: (check #f)");
        defer failed.destroy(testing.allocator);
        try testing.expectEqualStrings(says, failed.summary());
        try testing.expectEqual(status, failed.exitStatus());
    }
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

/// As `failing`, by an error whose place is not known.
fn raising(qty: []const u8) !*Failed {
    const failed = try failing(qty, .@"error", "the body of the spec");
    failed.placed = false;
    return failed;
}

test "of an error whose place is not known no smaller input is looked for, and no re-run is said to fail the same way" {
    var s: Search = .init(testing.allocator, try raising("255"));
    defer s.deinit();
    try testing.expect(!s.round());
    try testing.expect(!s.take(try raising("1")));
    for (0..10) |_| s.again(try raising("255"));
    try testing.expectEqual(0, s.same);
    try expectReport(&s, "  case 2 of 10\n",
        \\spec a-spec: failed: error
        \\  A spec.
        \\  defspec at specs/x.dfl:9
        \\  seed 7
        \\  case 2 of 10
        \\    qty = 255
        \\  not fully minimal: no smaller input was tried, as it is not known where the error was raised
        \\  raised an error in 10 of 10 re-runs, not known to be the same one
        \\  (a debug build knows where an error was raised, unless it came through thousands of calls)
        \\at the body of the spec
        \\  what
        \\
    );
}

test "of an error whose place is not known a re-run that passes or fails another way still makes a likely race" {
    var s: Search = .init(testing.allocator, try raising("255"));
    defer s.deinit();
    for (0..7) |_| s.again(try raising("255"));
    s.again(null);
    s.again(null);
    s.again(try failing("255", .check, "x.dfl:1: (check #f)"));
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try s.ratio(&w);
    try testing.expectStringStartsWith(w.buffered(), "  raised an error in 7 of 10 re-runs, not known to be the same one, and 1 another way: likely race\n");
}

test "a candidate whose error came from a place that is not known is not taken for one that is" {
    var s: Search = .init(testing.allocator, try failing("255", .@"error", "the body of the spec\na b "));
    defer s.deinit();
    try testing.expect(s.round());
    try testing.expect(!s.take(try raising("1")));
    try testing.expect(!s.take(null));
    try testing.expect(s.take(try failing("100", .@"error", "the body of the spec\na b ")));
    try testing.expect(s.round());
    try testing.expect(!s.take(null));
    try testing.expect(!s.round());
    for (0..8) |_| s.again(try failing("100", .@"error", "the body of the spec\na b "));
    for (0..2) |_| s.again(try raising("100"));
    try testing.expectEqual(8, s.same);
    try testing.expectEqual(0, s.other);
    try testing.expectEqual(2, s.unknown);
    try expectReport(&s, "  case 2 of 10\n",
        \\spec a-spec: failed: error
        \\  A spec.
        \\  defspec at specs/x.dfl:9
        \\  seed 7
        \\  case 2 of 10
        \\    qty = 100
        \\  shrunk from
        \\    qty = 255
        \\  could not be verified as fully minimal: of 4 smaller inputs tried, 1 raised an error through too many calls to tell whether it is the same one
        \\  failed 8 of 10 re-runs, and 2 by an error not known to be the same one
        \\  (a debug build knows where an error was raised, unless it came through thousands of calls)
        \\at the body of the spec
        \\  what
        \\
    );
    // A run that passes, or whose error came from elsewhere, makes a race.
    s.again(try failing("100", .@"error", "the body of the spec\na c "));
    s.again(null);
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try s.ratio(&w);
    try testing.expectStringStartsWith(w.buffered(), "  failed 8 of 12 re-runs, and 1 another way, and 2 by an error not known to be the same one: likely race\n");
}

test "a failure that is not an error of the same body is another way, though the place of one is not known" {
    var s: Search = .init(testing.allocator, try failing("255", .@"error", "the body of the spec\na b "));
    defer s.deinit();
    try testing.expect(!s.take(try failing("1", .check, "x.dfl:3: (check #f)\n9 form%0")));
    try testing.expect(!s.take(try failing("1", .@"error", "the body of the spec\na c ")));
    try testing.expectEqual(0, s.unverified);

    // Of an invariant: its body raised, or a form in it failed.
    var i: Search = .init(testing.allocator, try breaking("9", .invariant, "x.dfl:3: (check #f)\n9 form%0", "small"));
    defer i.deinit();
    for ([_][]const u8{ "small", "even" }) |invariant| {
        const failed = try breaking("1", .invariant, "x.dfl:2", invariant);
        failed.placed = false;
        try testing.expect(!i.take(failed));
    }
    try testing.expectEqual(0, i.unverified);
}

test "an error whose place is known is not said to be another than one whose place is not" {
    var s: Search = .init(testing.allocator, try raising("255"));
    defer s.deinit();
    s.again(try failing("255", .@"error", "the body of the spec\na b "));
    try testing.expectEqual(0, s.other);
    try testing.expectEqual(1, s.unknown);
}

test "of an integration suite no smaller input is looked for, and the report says so" {
    // Also of an error whose place is not known: nothing is tried either way.
    for ([_]bool{ true, false }) |placed| {
        const failed = try failing("4000", .@"error", "the body of the spec\na b ");
        failed.placed = placed;
        var s: Search = .init(testing.allocator, failed);
        defer s.deinit();
        s.integration = true;
        try testing.expect(!s.round());
        for (0..2) |_| {
            const again = try failing("4000", .@"error", "the body of the spec\na b ");
            again.placed = placed;
            s.again(again);
        }
        var buf: [1024]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try s.report("  case 2 of 5\n", &w);
        try testing.expectStringStartsWith(w.buffered(),
            \\spec a-spec: failed: error
            \\  A spec.
            \\  defspec at specs/x.dfl:9
            \\  seed 7
            \\  case 2 of 5
            \\    qty = 4000
            \\  not shrunk (integration suite)
            \\
        );
        try testing.expect(std.mem.find(u8, w.buffered(), if (placed)
            "\n  failed 2 of 2 re-runs\n"
        else
            "\n  raised an error in 2 of 2 re-runs, not known to be the same one\n") != null);
    }
}

test "the ratio of an integration suite is over both re-runs, with a verdict or without" {
    // What a re-run came to; null is one that passed.
    for ([_]struct { [2]??run_.Kind, []const u8 }{
        .{ .{ .check, .environment }, "  failed 1 of 2 re-runs, and 1 came to no verdict\n" },
        .{ .{ run_.harness_error, .environment }, "  failed 0 of 2 re-runs, and 2 came to no verdict\n" },
        // One that passed still makes a race.
        .{ .{ null, .environment }, "  failed 0 of 2 re-runs, and 1 came to no verdict: likely race\n" },
    }) |case| {
        const again, const wanted = case;
        var s: Search = .init(testing.allocator, try failing("5", .check, "s"));
        defer s.deinit();
        s.integration = true;
        for (again) |kind| s.again(if (kind) |k| try failing("5", k, "s") else null);
        var buf: [128]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try s.ratio(&w);
        try testing.expectEqualStrings(wanted, w.buffered());
    }

    // The same of an error whose place is not known.
    var s: Search = .init(testing.allocator, try raising("5"));
    defer s.deinit();
    s.integration = true;
    s.again(try raising("5"));
    s.again(try failing("5", .environment, "s"));
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try s.ratio(&w);
    try testing.expectStringStartsWith(w.buffered(), "  raised an error in 1 of 2 re-runs, not known to be the same one, and 1 came to no verdict\n");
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

test "a run without a verdict is not searched, and what is said of it is why" {
    for ([_]struct { ?run_.Kind, []const u8 }{
        .{ .environment, "environment" },
        .{ run_.harness_error, "harness error" },
    }) |case| {
        const kind, const called = case;
        var s: Search = .init(testing.allocator, try failing("5", kind, "x.dfl:3: (send nope m)\n9 form%0"));
        defer s.deinit();
        try testing.expect(!s.round());
        try testing.expectEqual(3, s.first.exitStatus());
        var buf: [256]u8 = undefined;
        try expectReport(&s, "", try std.fmt.bufPrint(&buf, "{s}: the spec 'a-spec': what\nat x.dfl:3: (send nope m)\n", .{called}));
        try expectReport(&s, "  case 2 of 10\n", try std.fmt.bufPrint(&buf, "{s}: the spec 'a-spec': what\n  case 2 of 10\n    qty = 5\n  seed 7\nat x.dfl:3: (send nope m)\n", .{called}));
    }
    // Every other kind is one.
    for (std.enums.values(run_.Kind)) |kind| {
        const failed = try failing("5", kind, "s");
        defer failed.destroy(testing.allocator);
        try testing.expectEqual(@as(u8, if (kind == .environment) 3 else 1), failed.exitStatus());
    }
}

test "a candidate or a re-run without a verdict is neither the case's failure nor another" {
    var s: Search = .init(testing.allocator, try failing("5", .check, "s"));
    defer s.deinit();
    try testing.expect(!s.take(try failing("1", run_.harness_error, "s")));
    try testing.expect(!s.take(try failing("1", .environment, "s")));
    for (0..8) |_| s.again(try failing("5", .check, "s"));
    s.again(try failing("5", .environment, "s"));
    s.again(try failing("5", run_.harness_error, "s"));
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try s.ratio(&w);
    try testing.expectEqualStrings("  failed 8 of 8 re-runs, and 2 more came to no verdict\n", w.buffered());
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
