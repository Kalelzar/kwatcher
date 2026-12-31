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

//! What the body forms mean (KWSPEC design §6): the window, handlers,
//! settling, trace scoping, and what a report says of a failure (§12), which
//! `search.zig` prints.
//!
//! A `Run` is used by one thread, the spec's. It takes what the reading
//! tasks put in the inbox (`process.zig`) only while a form waits.
//!
//! The readings of §6 it settles on, each argued in docs/spike-findings.md:
//!
//! - A `send` completes, for the window rule, when its message is out, not
//!   when the response is in: a publish may overtake the response.
//! - An `await` completes at the record that made it hold. The next `await`
//!   sees what came after that record, and the next `on` that record too.
//! - An `await-all` completes at the last record its clauses needed, or, when
//!   one of them settles, at the moment the window settled.
//! - `Inbox.restarts` says what restarts the settle period, and `Run.settle`
//!   goes by it, for `await`, `await-all` and the end of a spec alike. So does
//!   a message of the harness's: its delivery restarts the period, and while it
//!   waits for a consumer nothing settles.
//! - `exactly-once` and `(count N)` settle, as `none` does: until nothing
//!   more comes, one more may.
//! - `await` and `closed` see the records of the spec's traces and those
//!   with no correlation; `on` sees every record.
//! - An invariant sees what `await` does, of the whole run, once the end has
//!   settled. It takes no record and moves no window, and what it matches is
//!   not matched for `closed`, which is checked after it.
//! - A forwarded request (§10.1) is a record from the time the SUT made it, and
//!   a form looks at it once the upstream has responded, and a `delay` on it
//!   has passed (§8.5). Until then nothing
//!   settles, and the response, which the SUT has yet to act on, restarts the
//!   settle period. While a form waits for one, its handlers take what came
//!   after it.

const std = @import("std");
const capturing = @import("capture.zig");
const fixtures = @import("fixtures.zig");
const process = @import("process.zig");
const records = @import("records.zig");
const redact = @import("redact.zig");

const Inbox = process.Inbox;
const Process = process.Process;
const nowMs = process.nowMs;

/// A record as DFL holds it.
pub const Record = struct { r: *const records.Record };

pub const Quantifier = enum { some, exactly_once, count, none };

/// What an `await`'s predicate makes of a record.
pub const Verdict = union(enum) {
    match,
    other,
    /// The body writes none of the `await`'s TYPE, so it is no match, for
    /// the decoder's failure `kind` at `path` (§3.4).
    undecodable: struct { expected: []const u8, kind: []const u8, path: []const u8 },

    /// That of `v`, a `kwspec:host:verdict`, whose type this module cannot name.
    pub fn of(v: anytype) Verdict {
        const failure = v.undecodable orelse return if (v.matches) .match else .other;
        return .{ .undecodable = .{ .expected = v.expected, .kind = @tagName(failure.kind), .path = failure.path } };
    }
};

/// A subexpression of a `check`'s expression, with its value.
pub const Subexpression = struct {
    /// Where it starts in the expression's text, a byte: the report has the
    /// expression on one line, however it is written.
    at: u32,
    /// Where it is written, `FILE:LINE:COLUMN`, and what.
    place: []const u8 = "",
    text: []const u8 = "",
    value: []const u8,

    fn before(_: void, a: Subexpression, b: Subexpression) bool {
        return a.at < b.at;
    }
};

const Undecodable = struct { at: usize, expected: []const u8, why: []const u8 };

/// A clause of an `await-all`.
pub const Clause = struct {
    /// As the spec writes it, for the reports.
    text: []const u8,
    channel: []const u8,
    quantifier: Quantifier,
    n: u32,

    /// How many records it wants: `some` that many or more.
    fn wanted(c: Clause) usize {
        return switch (c.quantifier) {
            .some, .exactly_once => 1,
            .count => c.n,
            .none => 0,
        };
    }

    /// Whether `matches` records are what it wants, as far as is known
    /// before the window settled.
    fn holds(c: Clause, matches: usize) bool {
        return if (c.quantifier == .some) matches > 0 else matches == c.wanted();
    }
};

/// What a predicate made of the records of the window.
const Found = struct {
    matches: std.ArrayList(usize) = .empty,
    undecodable: std.ArrayList(Undecodable) = .empty,

    fn deinit(f: *Found, gpa: std.mem.Allocator) void {
        f.matches.deinit(gpa);
        f.undecodable.deinit(gpa);
    }
};

pub const Kind = enum {
    check,
    @"await-timeout",
    /// More matches than the quantifier allows: `none` with one,
    /// `exactly-once` with two, `(count N)` with more than N.
    @"await-violation",
    @"blocked-send",
    @"closed-violation",
    crash,
    /// The SUT, which still runs, broke what the harness talks to it by: it
    /// refused or reset a connection, tore a record, takes no answer, or
    /// closed the channel it was to answer on.
    transport,
    @"harness-backpressure",
    /// What neither the implementer nor the spec's author can fix: the SUT's
    /// executable is missing or does not start. It is no verdict.
    environment,
    /// An invariant of the suite does not hold (§6.9).
    invariant,
    /// A spec that the one that runs uses failed (§14.3).
    precondition,
    /// The body raised an error that is none of the harness's.
    @"error",
};

/// In place of a kind: a mistake of the spec's or the harness's, which the
/// implementer cannot fix (§12.1). It is no verdict either.
pub const harness_error: ?Kind = null;

/// Whether a run that failed with `kind` says anything of the SUT.
pub fn isVerdict(kind: ?Kind) bool {
    return kind != harness_error and kind != .environment;
}

const Failure = struct {
    /// Or `harness_error`.
    kind: ?Kind,
    /// The form that failed, as `site-of` (src/kwspec.dfl) writes it: its
    /// place and text, then a line that no other form has.
    site: []const u8,
    text: []const u8,
    /// The name of the invariant that does not hold, of the kind `invariant`.
    invariant: []const u8 = "",
    /// Of the kind `precondition`, what failed in the used spec, and the
    /// `use`s it was in: their sites, the outermost first.
    within: []const u8 = "",
    /// Whether `site` tells it from a failure elsewhere: not of an error that
    /// a body raised, when it is not known where (`Run.raised`).
    placed: bool = true,
};

/// What a report has of a site: its place and text.
pub fn shownSite(site: []const u8) []const u8 {
    return site[0 .. std.mem.findScalar(u8, site, '\n') orelse site.len];
}

/// The place of a site without its text, which may have a credential.
fn placeOf(site: []const u8) []const u8 {
    const shown = shownSite(site);
    if (std.mem.find(u8, shown, ": (")) |end| if (shown[0] != '(') return shown[0..end];
    // What is no form has no text of the spec's.
    return if (std.mem.findScalar(u8, shown, '(') == null) shown else "an unknown place";
}

pub const Error = error{ SpecFailed, OutOfMemory };

/// The contract a `verify` holds the SUT to (§13.3).
pub const Contract = struct {
    name: []const u8,
    /// Its `(response ...)`, as written.
    response: []const u8,
};

const Entry = struct {
    record: *records.Record,
    at_ms: i64,
    /// An `await` or an `on` matched it (`closed`).
    matched: bool = false,
    /// A handler took it.
    answered: bool = false,
    /// With `(passthrough)`.
    forward: ?*process.Forward = null,
};

/// A `definvariant` of the suite.
pub const Invariant = struct {
    name: []const u8,
    doc: []const u8,
    /// The `FILE:LINE` of its definvariant.
    site: []const u8,
};

/// A `use` that has begun and not ended (§14).
const Use = struct {
    /// Where it is, as `site-of` writes it.
    site: []const u8,
    /// The spec it names.
    spec: []const u8,
    /// How many bodies the body of that spec is in, itself too, and the number
    /// of the first handler installed there.
    depth: u32,
    first: u32,
};

/// A handler of DFL's that a `use` handed on: in force to the end of the body
/// that is `depth` deep. `function` is an element of a list of functions there,
/// of the type `of` names.
const Handed = struct { depth: u32, of: [*:0]const u8, function: *const anyopaque };

/// A message no consumer of the SUT was bound for when it was sent.
const Waiting = struct { message: *const records.Record, since_ms: i64 };

const Handler = struct {
    /// Its `on`, as `site-of` writes it.
    site: []const u8 = "",
    channel: []const u8,
    /// The first record in its reach.
    from: usize,
    /// How many it has answered.
    used: u32 = 0,
    /// Once a `use` has handed it on.
    handed: ?Handed = null,
};

pub const Run = struct {
    gpa: std.mem.Allocator,
    proc: Process,
    name: []const u8,
    doc: []const u8,
    /// The `FILE:LINE` of the spec's defspec.
    site: []const u8,
    seed: u64,
    /// The lines of the report that give its generated inputs.
    inputs: []const u8 = "",
    channels: []const process.ChannelSpec = &.{},
    quiet_ms: i64 = 500,
    timeout_ms: i64 = 10_000,

    /// Every record so far, in the order they arrived.
    seen: std.ArrayList(Entry) = .empty,
    /// The inbox's `logged` so far.
    logged: std.ArrayList(i64) = .empty,
    /// The `bind` of each of the SUT's consumers.
    consumers: std.ArrayList(*const records.Record) = .empty,
    /// The messages that wait for a consumer, in the order they were sent.
    undelivered: std.ArrayList(Waiting) = .empty,
    /// How many deliveries there were, the last one's tag.
    deliveries: u64 = 0,
    /// When the last was that restarts the settle period.
    delivered_ms: i64 = 0,
    /// The first record the next `await` sees, and the next `on`.
    window: usize = 0,
    reach: usize = 0,
    handlers: std.ArrayList(Handler) = .empty,
    /// The `use`s that the form that runs is in, the outermost first.
    uses: std.ArrayList(Use) = .empty,
    closed_channels: std.ArrayList(struct { site: []const u8, channel: []const u8 }) = .empty,
    failure: ?Failure = null,
    /// The invariant the run is being held to (`judge`): a failure is its.
    invariant: ?Invariant = null,
    /// Where the last error came from that a body raised, null when that is
    /// not known (`raised`).
    raised_at: ?[]const u8 = null,
    /// The `on`s that come after the form that waits, a line `CHANNEL
    /// FILE:LINE` each; its caller's, for as long as it waits.
    later: []const u8 = "",
    /// The contract whose request the form that waits sent; its caller's too.
    contract: ?Contract = null,

    pub fn deinit(run: *Run) void {
        run.seen.deinit(run.gpa);
        run.logged.deinit(run.gpa);
        run.consumers.deinit(run.gpa);
        run.undelivered.deinit(run.gpa);
        run.handlers.deinit(run.gpa);
        run.uses.deinit(run.gpa);
        run.closed_channels.deinit(run.gpa);
        run.proc.deinit();
    }

    // -- Failures ---------------------------------------------------------

    /// The run's failure, unless it has one: what follows a failure is not
    /// its cause. One that is no verdict stays what it is in an invariant and
    /// in a used spec: neither is said to have failed.
    pub fn fail(run: *Run, kind: ?Kind, site: []const u8, comptime fmt: []const u8, args: anytype) Error {
        if (run.failure == null) {
            const arena = run.proc.arena.allocator();
            const text = try arena.print(fmt, args);
            run.failure = .{ .kind = kind, .site = try arena.dupe(u8, site), .text = text };
            if (!isVerdict(kind)) {} else if (run.invariant) |i| {
                run.failure.?.kind = .invariant;
                run.failure.?.invariant = i.name;
                run.failure.?.text = try arena.print("  the invariant {s} does not hold, the definvariant at {s}:\n    {s}\n{s}", .{ i.name, i.site, i.doc, text });
            } else if (run.uses.items.len > 0) try run.inUse(&run.failure.?);
        }
        return error.SpecFailed;
    }

    /// Makes `failure`, of a form of a used spec, that of the `use`: the
    /// outermost, whose spec is what the one that runs wants to hold before
    /// it goes on (§14.3).
    fn inUse(run: *Run, failure: *Failure) error{OutOfMemory}!void {
        const arena = run.proc.arena.allocator();
        const uses = run.uses.items;
        var chain: std.ArrayList(u8) = .empty;
        var within: std.ArrayList(u8) = .empty;
        const kind = failure.kind.?;
        try within.print(arena, "{t}", .{kind});
        for (uses, 0..) |use_, i| {
            if (i > 0) try chain.print(arena, "{s}in `{s}`", .{ if (i == 1) " (" else ", ", use_.spec });
            try within.print(arena, "\n{s}", .{use_.site});
        }
        if (uses.len > 1) try chain.append(arena, ')');
        failure.text = try arena.print("  precondition failed: `{s}`{s}: {t}\n  used at {s}\n{s}", .{ uses[0].spec, chain.items, kind, shownSite(uses[0].site), failure.text });
        failure.kind = .precondition;
        failure.within = within.items;
    }

    /// Notes where the error came from that a body raised, from its `trace`:
    /// the addresses, in this process, of the forms that raised it and passed
    /// it on. Each is there once, so that how deep a function called itself
    /// makes no other place. Without a trace, or with one that had no room
    /// for them all, that is not known: two errors may differ in the rest.
    pub fn raised(run: *Run, trace: ?*const std.builtin.StackTrace) error{OutOfMemory}!void {
        run.raised_at = null;
        const t = trace orelse return;
        // Zig counts those it has no room for, too.
        if (t.index > t.instruction_addresses.len) return;
        const arena = run.proc.arena.allocator();
        const addresses = t.instruction_addresses[0..t.index];
        var out: std.ArrayList(u8) = .empty;
        for (addresses, 0..) |address, i| {
            if (std.mem.findScalar(usize, addresses[0..i], address) == null) try out.print(arena, "{x} ", .{address});
        }
        run.raised_at = out.items;
    }

    /// The run's failure, unless it has one, is the error `raised` was told
    /// of, which is not the harness's. A report has only `site` of its place.
    pub fn failRaised(run: *Run, site: []const u8) void {
        if (run.failure != null) return;
        const place = if (run.raised_at) |at| run.proc.arena.allocator().print("{s}\n{s}", .{ site, at }) catch @panic("OOM") else site;
        run.fail(.@"error", place, "  it raised an error that is not the harness's\n", .{}) catch {};
        if (run.failure) |*failure| failure.placed = run.raised_at != null;
    }

    /// A form starts: not when the run has failed.
    fn begin(run: *const Run) Error!void {
        if (run.failure != null) return error.SpecFailed;
    }

    fn known(run: *Run, site: []const u8, channel: []const u8) Error!process.ChannelSpec {
        for (run.channels) |c| if (std.mem.eql(u8, c.name, channel)) return c;
        return run.fail(harness_error, site, "  the suite has no channel {s}\n", .{channel});
    }

    // -- Taking records ---------------------------------------------------

    const Snapshot = struct {
        version: u64,
        exited: bool,
        overflowed: bool,
        broken: @FieldType(Inbox, "broken"),
        control_ended: bool,
        reply: ?*records.Record,
        request_failed: ?anyerror,
        refused: bool,
    };

    /// Takes what arrived, and fails the run when the SUT or the harness
    /// cannot go on (§6.1, §8.4).
    fn take(run: *Run, site: []const u8) Error!Snapshot {
        var s = try run.snapshot();
        if (s.overflowed) return run.fail(.@"harness-backpressure", site, "  the harness holds more than {d} bytes of the SUT's records\n", .{run.proc.inbox.limit});
        if (!s.exited and (s.broken != null or s.request_failed != null)) s = try run.awaitExit();
        if (s.exited) return run.crashed(site);
        if (s.broken) |b| return run.fail(.transport, site, "  channel {s}: what the SUT wrote cannot be {s}: {t}\n", .{ b.channel, b.cannot_be, b.err });
        var i: usize = 0;
        while (i < run.undelivered.items.len) {
            if (try run.delivered(site, run.undelivered.items[i].message)) _ = run.undelivered.orderedRemove(i) else i += 1;
        }
        try run.passBack(site);
        return s;
    }

    /// Gives the SUT a second to exit: a torn record, a reset connection or a
    /// pipe that takes nothing is often the first thing seen of a crash.
    fn awaitExit(run: *Run) error{OutOfMemory}!Snapshot {
        const until = nowMs(run.proc.io) + 1000;
        while (true) {
            const s = try run.snapshot();
            if (s.exited or nowMs(run.proc.io) >= until) return s;
            run.proc.waitChange(s.version, until);
        }
    }

    /// The SUT does not take what the harness writes to it, or closed what it
    /// was to answer on: it crashed, or broke the transport.
    fn cutOff(run: *Run, site: []const u8, comptime fmt: []const u8, args: anytype) Error {
        if ((try run.awaitExit()).exited) return run.crashed(site);
        return run.fail(.transport, site, fmt, args);
    }

    fn snapshot(run: *Run) error{OutOfMemory}!Snapshot {
        const inbox = &run.proc.inbox;
        inbox.mutex.lockUncancelable(run.proc.io);
        defer inbox.mutex.unlock(run.proc.io);
        for (inbox.arrivals.items[run.seen.items.len..]) |a| {
            try run.seen.append(run.gpa, .{ .record = a.record, .at_ms = a.at_ms });
            try run.noteConsumer(a.record);
        }
        try run.logged.appendSlice(run.gpa, inbox.logged.items[run.logged.items.len..]);
        return .{
            .version = inbox.version,
            .exited = inbox.exited,
            .overflowed = inbox.overflowed,
            .broken = inbox.broken,
            .control_ended = inbox.control_ended,
            .reply = inbox.reply,
            .request_failed = inbox.request_failed,
            .refused = inbox.refused,
        };
    }

    /// The SUT's last record, for a report. AMQP's housekeeping, which its
    /// consumers do whatever the spec is about, is it only when there is no
    /// other.
    fn lastRecord(run: *const Run) ?*const records.Record {
        const seen = run.seen.items;
        var i = seen.len;
        while (i > 0) {
            i -= 1;
            if (!seen[i].record.housekeeping()) return seen[i].record;
        }
        return if (seen.len > 0) seen[seen.len - 1].record else null;
    }

    fn crashed(run: *Run, site: []const u8) Error {
        const term = run.proc.reap();
        const arena = run.proc.arena.allocator();
        const status = switch (term) {
            .exited => |code| try arena.print("exit status {d}", .{code}),
            .signal => |sig| try arena.print("signal {t}", .{sig}),
            else => "unknown status",
        };
        const kwev = if (run.proc.log.last.items.len > 0) run.proc.log.last.items else "none";
        const kwrc = if (run.lastRecord()) |r| try arena.print("{f}", .{r}) else "none";
        // Before the trim, which may take the end of a live argument's value.
        const stderr = try redact.redacted(arena, run.proc.inbox.stderr.items);
        return run.fail(.crash, site,
            \\  the SUT ended while this form ran: {s}
            \\  its last KWEV record: {s}
            \\  its last KWRC record: {s}
            \\  the end of its standard error:
            \\{s}
            \\
        , .{ status, kwev, kwrc, std.mem.trimEnd(u8, stderr, "\r\n") });
    }

    /// Whether `await` and `closed` see `r` on `channel`.
    fn visible(run: *const Run, r: *const records.Record, channel: []const u8) bool {
        return std.mem.eql(u8, r.channel, channel) and run.inScope(r);
    }

    /// Whether `r` is of the spec's traces, or has no correlation (§6.6), and
    /// a record of its channel.
    fn inScope(run: *const Run, r: *const records.Record) bool {
        return !r.housekeeping() and (r.correlation == null or Inbox.inScope(run.proc.inbox.roots.items, r.correlation));
    }

    // -- Handlers (§6.4) --------------------------------------------------

    /// `answers` is how the handler does: with `respond`, `respond-recorded` or
    /// `reply`, or with `passthrough` when one of its responses is one.
    pub fn install(run: *Run, site: []const u8, channel: []const u8, answers: []const u8) Error!u32 {
        try run.begin();
        const c = try run.known(site, channel);
        // The extension refuses this in a defspec; a defun is not checked.
        const passes = std.mem.eql(u8, answers, "passthrough");
        const taken = switch (c.driver) {
            .http_client => if (passes or std.mem.eql(u8, answers, "respond-recorded")) answers else "respond",
            .amqp => "reply",
            .http, .cron, .control => "",
        };
        if (passes and c.driver == .http_client and c.upstream.len == 0) return run.fail(harness_error, site, "  channel {s} has no upstream, and so takes no `passthrough`\n", .{channel});
        if (!std.mem.eql(u8, answers, taken)) return run.fail(harness_error, site, "  channel {s} is {s}, which takes no `{s}`\n", .{ channel, c.driver.wireName(), answers });
        try run.handlers.append(run.gpa, .{ .site = try run.proc.arena.allocator().dupe(u8, site), .channel = c.name, .from = run.reach });
        return @intCast(run.handlers.items.len - 1);
    }

    /// Answers each request that waits, and each publish, of the records at
    /// `from` up to `to`, that a handler of `ids` takes: the first, in
    /// installation order.
    /// `dispatch.call(id, n, record)` is the handler's response to its `n`th
    /// match, null when it is none. One that a contract refuses ends the run.
    fn handle(run: *Run, site: []const u8, from: usize, to: usize, ids: []const u32, dispatch: anytype) !void {
        for (run.seen.items[from..to], from..) |*entry, i| {
            if (entry.answered or !entry.record.answerable()) continue;
            for (ids) |id| {
                const handler = &run.handlers.items[id];
                if (i < handler.from or !std.mem.eql(u8, handler.channel, entry.record.channel)) continue;
                const response = try dispatch.call(id, handler.used, .{ .r = entry.record }) orelse continue;
                handler.used += 1;
                entry.answered = true;
                entry.matched = true;
                if (response.breach != null) return run.breached(handler.site, response);
                if (response.passthrough) {
                    const f = try run.passOn(site, entry.record, response.delay);
                    entry.forward = f;
                    if (capturing.asked and response.capture.len > 0) f.captured_as = try run.wantedOf(response, handler.site);
                } else if (response.recorded.len > 0) {
                    // `main` read each that the program names before any spec ran.
                    const f = fixtures.responseOf(response.recorded) orelse
                        return run.fail(harness_error, handler.site, "  the fixture {s} was not read when the harness started\n", .{response.recorded});
                    try run.respond(site, entry.record, f.status, f.headers, f.body);
                } else try run.answer(site, entry.record, response);
                break;
            }
        }
    }

    /// Fails the run as the handler at `site` has no response of its contract,
    /// but `response` (§13.3), which the SUT is not given: the spec is wrong.
    fn breached(run: *Run, site: []const u8, response: anytype) Error {
        const breach = response.breach.?;
        // A reply has no status.
        const status = if (response.status == 0) "" else try run.proc.arena.allocator().print("{d} ", .{response.status});
        const got = if (breach.verdict) |verdict| try run.proc.arena.allocator().print("  it is\n    {s}{f}\n{s}", .{
            status, redact.Start{ .text = response.body, .most = 512, .more = "..." }, try run.undecoded(.of(verdict)),
        }) else if (run.inputs.len == 0)
            // What was generated is of the seed, which only the inputs name.
            try run.proc.arena.allocator().print("  seed {d}\n", .{run.seed})
        else
            "";
        return run.fail(harness_error, site, "  no answer by the contract `{s}`: {s}:\n    {s}\n{s}", .{ breach.contract, breach.why, breach.response, got });
    }

    fn answer(run: *Run, site: []const u8, r: *const records.Record, response: anytype) Error!void {
        if (r.driver == .amqp) return run.deliver(site, try records.replyTo(run.proc.arena.allocator(), r, response.body));
        const headers = try run.gpa.alloc(records.Pair, response.headers.len);
        defer run.gpa.free(headers);
        for (headers, response.headers) |*to, from| to.* = .{ .name = from.name, .value = from.value };
        return run.respond(site, r, response.status, headers, response.body);
    }

    fn respond(run: *Run, site: []const u8, r: *const records.Record, status: u16, headers: []const records.Pair, body: []const u8) Error!void {
        const channel = run.proc.channel(r.driver, r.channel).?;
        records.respond(&channel.out.upstream, r, status, headers, body) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return run.cutOff(site, "  {f} cannot be answered: {t}\n", .{ r, err }),
        };
    }

    // -- Passthrough (§10) ------------------------------------------------

    /// Forwards the request `r` to the upstream of its channel. `passBack`
    /// answers it, `delay_ms` after the upstream did.
    fn passOn(run: *Run, site: []const u8, r: *records.Record, delay_ms: u64) Error!*process.Forward {
        const channel = try run.known(site, r.channel);
        return run.proc.forward(r, channel.upstream, delay_ms) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            // What the SUT asks for is no request.
            error.UnknownMethod, error.InvalidHeader => return run.fail(.transport, site, "  {f} cannot be forwarded: {t}\n", .{ r, err }),
            else => return run.fail(harness_error, site, "  {f} cannot be forwarded to {s}: {t}\n", .{ r, channel.upstream, err }),
        };
    }

    /// What the `response` of the handler at `site` says of the exchange that
    /// it names. The strings are the handler's: copy them.
    fn wantedOf(run: *Run, response: anytype, site: []const u8) error{OutOfMemory}!capturing.Wanted {
        const arena = run.proc.arena.allocator();
        const fields = try arena.alloc([]const u8, response.redact.len);
        for (fields, response.redact) |*to, from| to.* = try arena.dupe(u8, from);
        return .{ .name = try arena.dupe(u8, response.capture), .redact = if (response.redacts) fields else null, .site = site };
    }

    /// Keeps each exchange of the run that is named, for `--capture`, whatever
    /// became of the run. One that is refused makes it a harness error, also
    /// when it has failed: that is the spec's mistake, and the failure may show
    /// what the exchange may not. So may the text of a form, which can compare
    /// with a credential, and the inputs: the report has neither.
    pub fn capture(run: *Run) error{OutOfMemory}!void {
        const arena = run.proc.arena.allocator();
        var refused: std.ArrayList(u8) = .empty;
        var site: []const u8 = "";
        for (run.proc.forwards.items) |f| {
            const wanted = f.captured_as orelse continue;
            const response = f.request.response orelse continue;
            switch (try capturing.fileOf(arena, run.proc.io, wanted, f.request, response)) {
                .file => |bytes| try capturing.keep(wanted.name, bytes),
                .refused => |why| {
                    if (refused.items.len == 0) site = wanted.site;
                    const line = try arena.print("  the exchange '{s}' is not captured: {s}\n", .{ wanted.name, why });
                    if (std.mem.find(u8, refused.items, line) == null) try refused.appendSlice(arena, line);
                },
            }
        }
        if (refused.items.len == 0) return;
        if (run.failure) |f| try refused.print(arena, "  the spec failed too: {s}, at {s}\n", .{ if (f.kind) |kind| @tagName(kind) else "harness error", placeOf(f.site) });
        run.failure = .{ .kind = harness_error, .site = placeOf(site), .text = refused.items };
        run.inputs = "";
    }

    /// Answers the SUT's requests with what their upstreams have responded. The
    /// SUT gets a response whole or not at all, so it has acted on nothing of
    /// one that failed, and neither who writes it nor who writes the spec can
    /// mend that.
    fn passBack(run: *Run, site: []const u8) Error!void {
        for (run.proc.forwards.items) |f| {
            if (f.done) continue;
            const response = switch (run.proc.outcomeOf(f) orelse continue) {
                .response => |response| response,
                .failed => |err| return run.fail(.environment, site, "  the upstream {s} cannot be reached, or failed: {t}\n  {f} was forwarded to it\n", .{ f.upstream, err, f.request }),
            };
            f.done = true;
            f.request.response = response;
            try run.respond(site, f.request, response.status, response.headers, response.body);
            if (run.restarts(f.request)) run.delivered_ms = nowMs(run.proc.io);
        }
    }

    /// Whether an upstream has yet to respond to a request that nothing
    /// settles without.
    fn awaitsUpstream(run: *const Run) bool {
        return for (run.proc.forwards.items) |f| {
            if (!f.done and run.restarts(f.request)) break true;
        } else false;
    }

    /// How long an upstream may take to be connected, in ms. A system gives up
    /// on one that does not answer only after 20 s or more, longer than a form
    /// waits.
    const reach_ms = 5000;

    /// Fails the run of a form that gives up when an upstream it waited for
    /// cannot be reached. That one has yet to respond is no failure of its: how
    /// long a form waits is the spec's to say.
    fn upstreamsReached(run: *Run, site: []const u8) Error!void {
        for (run.proc.forwards.items) |f| {
            const waited = nowMs(run.proc.io) - f.since_ms;
            if (f.done or f.reached.load(.acquire) or waited < reach_ms or !run.restarts(f.request)) continue;
            return run.fail(.environment, site, "  the upstream {s} cannot be reached: it is not connected after {d} ms\n  {f} was forwarded to it\n", .{ f.upstream, waited, f.request });
        }
    }

    // -- The SUT's consumers (§9.1) ---------------------------------------

    /// Notes what `r` says of the SUT's consumers. One that is bound again, as
    /// after a lost connection, has the same tag, and so have those of several
    /// jobs of one route.
    fn noteConsumer(run: *Run, r: *const records.Record) error{OutOfMemory}!void {
        const binds = std.mem.eql(u8, r.op, "bind");
        if (r.driver != .amqp or !(binds or std.mem.eql(u8, r.op, "unbind"))) return;
        for (run.consumers.items, 0..) |c, i| {
            if (!std.mem.eql(u8, c.channel, r.channel) or !std.mem.eql(u8, c.field("consumer-tag").?, r.field("consumer-tag").?)) continue;
            _ = run.consumers.orderedRemove(i);
            break;
        }
        if (binds) try run.consumers.append(run.gpa, r);
    }

    /// Delivers the message `m`, now or once the SUT binds a consumer for it.
    fn deliver(run: *Run, site: []const u8, m: *const records.Record) Error!void {
        if (!try run.delivered(site, m)) try run.undelivered.append(run.gpa, .{ .message = m, .since_ms = nowMs(run.proc.io) });
    }

    /// Delivers `m` to each consumer that is bound for it; whether one is. To
    /// none while of one it is not known: what a spec then saw might be other
    /// than with a broker.
    fn delivered(run: *Run, site: []const u8, m: *const records.Record) Error!bool {
        if (run.inDoubt(m) != null) return false;
        const tag = run.deliveries;
        for (run.consumers.items) |consumer| {
            if (records.takes(consumer, m) != .yes) continue;
            run.deliveries += 1;
            records.deliver(&run.proc.channel(.amqp, m.channel).?.out.broker, m, consumer, run.deliveries) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return run.cutOff(site, "  {f} cannot be delivered: {t}\n", .{ m, err }),
            };
        }
        if (run.deliveries == tag) return false;
        if (run.restarts(m)) run.delivered_ms = nowMs(run.proc.io);
        return true;
    }

    /// The first consumer of which it is not known whether it gets `m`.
    fn inDoubt(run: *const Run, m: *const records.Record) ?*const records.Record {
        return for (run.consumers.items) |consumer| {
            if (records.takes(consumer, m) == .unknown) break consumer;
        } else null;
    }

    /// Whether the message `m` restarts the settle period, as an event of its
    /// trace does.
    fn restarts(run: *const Run, m: *const records.Record) bool {
        return Inbox.restarts(run.proc.inbox.roots.items, .{ .event = m.correlation });
    }

    /// Whether a message waits for a consumer, or a request for its upstream,
    /// that nothing settles without.
    fn holdsOpen(run: *const Run) bool {
        if (run.awaitsUpstream()) return true;
        return for (run.undelivered.items) |w| {
            if (run.restarts(w.message)) break true;
        } else false;
    }

    /// What the window waited for that did not settle, for a report; `more`
    /// when it was for the records to end.
    fn heldOpenBy(run: *const Run, more: []const u8) []const u8 {
        if (run.awaitsUpstream()) return "a request waited for its upstream";
        return if (run.holdsOpen()) "a message waited for a consumer" else more;
    }

    /// The requests that wait for their upstream, and the messages that wait
    /// for a consumer, for a report.
    fn listedOpen(run: *Run) error{OutOfMemory}![]const u8 {
        var out: std.Io.Writer.Allocating = .init(run.proc.arena.allocator());
        for (run.proc.forwards.items) |f| {
            if (!f.done) out.writer.print("  {f} waited {d} ms for the upstream {s}\n", .{ f.request, nowMs(run.proc.io) - f.since_ms, f.upstream }) catch return error.OutOfMemory;
        }
        for (run.undelivered.items) |w| {
            out.writer.print("  {f} waited {d} ms with ", .{ w.message, nowMs(run.proc.io) - w.since_ms }) catch return error.OutOfMemory;
            (if (run.inDoubt(w.message)) |consumer|
                out.writer.print("the binding {s}, which may take it too: the type of the exchange {s} is not known\n", .{ consumer.field("routing-key").?, w.message.field("exchange").? })
            else if (w.message.field("routing-key") == null)
                out.writer.writeAll("no reply-to in the publish it answers\n")
            else
                out.writer.writeAll("no consumer bound for it\n")) catch return error.OutOfMemory;
        }
        return out.written();
    }

    // -- use (§14) ----------------------------------------------------------

    /// Begins the `use` at `site` of the spec `spec`, whose body runs next, in
    /// a body that is `depth` deep. How many it is in, for `used`.
    pub fn use(run: *Run, site: []const u8, spec: []const u8, depth: u32) error{OutOfMemory}!u32 {
        const arena = run.proc.arena.allocator();
        try run.uses.append(run.gpa, .{
            .site = try arena.dupe(u8, site),
            .spec = try arena.dupe(u8, spec),
            .depth = depth +| 1,
            .first = @intCast(run.handlers.items.len),
        });
        return @intCast(run.uses.items.len - 1);
    }

    /// The end of a body that is `depth` deep and in another, at whose top the
    /// handlers `ids` were in force: `functions` in DFL. When it is that of a
    /// used spec, those installed there and those handed on to it are the
    /// caller's from now on; else, of a spec that is called as a function, the
    /// latter end.
    ///
    /// This is the one place where the host keeps a closure of DFL's after the
    /// call that gave it, to the end of the run. It calls none. They are
    /// elements of a list of an `executor`, so DFL made them, and the list, in
    /// the harness's arena, which lasts as long as it.
    pub fn leave(run: *Run, ids: []const u32, functions: anytype, depth: u32) void {
        const last: ?Use = run.uses.getLastOrNull();
        const by: ?Use = if (last != null and last.?.depth == depth) last else null;
        for (run.handlers.items) |*handler| if (handler.handed) |*handed| if (handed.depth == depth) {
            if (by == null) handler.handed = null else handed.depth -= 1;
        };
        if (by) |b| for (ids, functions) |id, *function| if (id >= b.first) {
            run.handlers.items[id].handed = .{ .depth = depth - 1, .of = @typeName(std.meta.Elem(@TypeOf(functions))), .function = @ptrCast(function) };
        };
    }

    /// Whether a handler is in force that a `use` handed on.
    fn anyHanded(run: *const Run) bool {
        return for (run.handlers.items) |handler| {
            if (handler.handed != null) break true;
        } else false;
    }

    /// The numbers of the handlers in force where those of the body are `own`:
    /// these and what each `use` before has handed on, as they were installed.
    pub fn inForce(run: *Run, own: []const u32) error{OutOfMemory}![]const u32 {
        if (!run.anyHanded()) return own;
        var out: std.ArrayList(u32) = .empty;
        for (run.handlers.items, 0..) |handler, i| {
            const id: u32 = @intCast(i);
            if (handler.handed != null or std.mem.findScalar(u32, own, id) != null) try out.append(run.proc.arena.allocator(), id);
        }
        return out.items;
    }

    /// The functions of the handlers `ids`, which `inForce` gave for `own`,
    /// those of the body, whose functions are `functions`.
    pub fn functionsOf(run: *Run, ids: []const u32, own: []const u32, functions: anytype) error{OutOfMemory}!@TypeOf(functions) {
        if (ids.ptr == own.ptr) return functions;
        const Function = std.meta.Elem(@TypeOf(functions));
        const out = try run.proc.arena.allocator().alloc(Function, ids.len);
        for (out, ids) |*to, id| {
            if (std.mem.findScalar(u32, own, id)) |i| {
                to.* = functions[i];
                continue;
            }
            const handed = run.handlers.items[id].handed.?;
            std.debug.assert(handed.of == @as([*:0]const u8, @typeName(Function)));
            to.* = @as(*const Function, @ptrCast(@alignCast(handed.function))).*;
        }
        return out;
    }

    /// The end of the `use` that is in `outer` others.
    pub fn used(run: *Run, outer: u32) void {
        run.uses.shrinkRetainingCapacity(outer);
    }

    // -- send -------------------------------------------------------------

    pub const Message = struct {
        kind: enum { http_request, cron_tick, amqp_message },
        method: []const u8,
        /// Of an AMQP message, its routing key.
        target: []const u8,
        headers: []const records.Pair,
        body: ?[]const u8,
        /// Of an AMQP message.
        exchange: []const u8 = "",
        reply_to: ?[]const u8 = null,
    };

    pub fn send(run: *Run, site: []const u8, channel: []const u8, m: Message, ids: []const u32, dispatch: anytype) !Record {
        try run.begin();
        const spec = try run.known(site, channel);
        const wanted: records.Driver = switch (m.kind) {
            .http_request => .http,
            .cron_tick => .cron,
            .amqp_message => .amqp,
        };
        if (spec.driver != wanted) return run.fail(harness_error, site, "  channel {s} is {s}, which takes no such message\n", .{ channel, spec.driver.wireName() });
        _ = try run.take(site);
        run.window = run.seen.items.len;
        run.reach = run.window;
        const start = nowMs(run.proc.io);
        const root = try run.proc.newRoot(run.name);
        return switch (m.kind) {
            .http_request => run.request(site, spec, m, root, start, ids, dispatch),
            .cron_tick => run.tick(site, spec, m, root, start, ids, dispatch),
            .amqp_message => run.message(site, spec, m, root, start, ids, dispatch),
        };
    }

    /// The response to it that a contract has; without one nothing answers it,
    /// and it is the message itself, as a record.
    fn message(run: *Run, site: []const u8, spec: process.ChannelSpec, m: Message, root: anytype, start: i64, ids: []const u32, dispatch: anytype) !Record {
        var id: [128]u8 = undefined;
        const out = try records.messageOf(run.proc.arena.allocator(), .{
            .channel = spec.name,
            .correlation = root,
            .correlation_bytes = &root.toBytes(),
            .exchange = m.exchange,
            .routing_key = m.target,
            .reply_to = m.reply_to,
            // As kw-amqp's own publishes have it.
            .correlation_id = std.fmt.bufPrint(&id, "{f}", .{root}) catch unreachable,
            .body = m.body orelse "",
        });
        try run.deliver(site, out);
        return if (run.contract == null) .{ .r = out } else run.responseTo(site, out, start, ids, dispatch);
    }

    fn request(run: *Run, site: []const u8, spec: process.ChannelSpec, m: Message, root: anytype, start: i64, ids: []const u32, dispatch: anytype) !Record {
        // Nothing has reached the SUT yet: the request is no request, or the
        // harness has no thread for it.
        run.proc.sendRequest(.{
            .channel = spec.name,
            .method = m.method,
            .target = m.target,
            .headers = m.headers,
            .body = m.body,
            .correlation = root,
        }) catch |err| return run.fail(harness_error, site, "  the request cannot be sent: {t}\n", .{err});
        defer run.proc.endRequest();
        return run.responseTo(site, null, start, ids, dispatch);
    }

    /// Waits for the response to the AMQP message `sent`, or without one to the
    /// HTTP request that is out.
    fn responseTo(run: *Run, site: []const u8, sent: ?*const records.Record, start: i64, ids: []const u32, dispatch: anytype) !Record {
        var at = run.window;
        while (true) {
            const s = try run.take(site);
            try run.handle(site, 0, run.seen.items.len, ids, dispatch);
            while (at < run.seen.items.len) : (at += 1) {
                const entry = &run.seen.items[at];
                if (if (sent) |m| !records.responds(entry.record, m) else entry.record.driver != .http) continue;
                entry.matched = true;
                return .{ .r = entry.record };
            }
            if (s.request_failed) |err| return run.fail(.transport, site, "  the request failed: {t}\n", .{err});
            if (nowMs(run.proc.io) >= start + run.timeout_ms) {
                if (sent == null and s.refused) return run.fail(.transport, site, "  the SUT refused the connection for {d} ms: it does not listen on 127.0.0.1:{d}\n", .{ run.timeout_ms, run.proc.port });
                try run.upstreamsReached(site);
                if (run.contract) |c| return run.fail(.@"await-timeout", site, "  no response in {d} ms, and the contract `{s}` has one:\n    {s}\n{s}{s}{s}", .{ run.timeout_ms, c.name, c.response, if (sent) |m| try run.notPublished(m) else "", try run.waiting(run.seen.items.len), try run.comesLater(run.seen.items.len) });
                return run.fail(.@"blocked-send", site, "  no response in {d} ms\n{s}{s}", .{ run.timeout_ms, try run.waiting(run.seen.items.len), try run.comesLater(run.seen.items.len) });
            }
            run.proc.waitChange(s.version, start + run.timeout_ms);
        }
    }

    /// Where the response to `sent` was to be published, and what the SUT did
    /// publish, for a report.
    fn notPublished(run: *Run, sent: *const records.Record) error{OutOfMemory}![]const u8 {
        var others: std.ArrayList(usize) = .empty;
        defer others.deinit(run.gpa);
        for (run.seen.items[run.window..], run.window..) |entry, i| {
            if (run.visible(entry.record, sent.channel)) try others.append(run.gpa, i);
        }
        return run.proc.arena.allocator().print("  it is a publish to {s}/{s} in the message's trace\n  {d} other records on {s} in the window{s}\n{s}", .{
            sent.field("exchange").?, sent.field("reply-to").?, others.items.len, sent.channel, if (others.items.len > 0) ":" else "", try run.listed(others.items),
        });
    }

    fn tick(run: *Run, site: []const u8, spec: process.ChannelSpec, m: Message, root: anytype, start: i64, ids: []const u32, dispatch: anytype) !Record {
        const inbox = &run.proc.inbox;
        inbox.mutex.lockUncancelable(run.proc.io);
        inbox.reply = null;
        inbox.mutex.unlock(run.proc.io);
        const event = try run.proc.arena.allocator().print("tick:{s}", .{m.target});
        records.inject(&run.proc.channel(.control, "").?.out.control, root, spec.mount, event) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return run.cutOff(site, "  the tick cannot be injected: {t}\n", .{err}),
        };
        while (true) {
            const s = try run.take(site);
            try run.handle(site, 0, run.seen.items.len, ids, dispatch);
            if (s.reply) |reply| {
                const outcome = reply.field("outcome") orelse "";
                if (std.mem.eql(u8, outcome, "ok")) return .{ .r = reply };
                const kind: Kind = if (std.mem.eql(u8, outcome, "backpressure")) .@"harness-backpressure" else .transport;
                return run.fail(kind, site, "  the SUT did not take {s} of {s}: {f}\n", .{ event, spec.mount, reply });
            }
            if (s.control_ended) return run.cutOff(site, "  the SUT closed the control channel and did not answer {s} of {s}\n", .{ event, spec.mount });
            if (nowMs(run.proc.io) >= start + run.timeout_ms) return run.fail(.@"blocked-send", site, "  the SUT did not answer the control channel in {d} ms\n{s}", .{ run.timeout_ms, try run.comesLater(run.seen.items.len) });
            run.proc.waitChange(s.version, start + run.timeout_ms);
        }
    }

    // -- await ------------------------------------------------------------

    /// How `settle` ended.
    const Ended = union(enum) {
        held,
        /// The clause of this number has one match more than it may have.
        exceeded: usize,
        timed_out,
    };

    /// Waits, `limit` ms at most, until each of `clauses` holds in the window
    /// and, unless all are `some`, it settled (§6.3): nothing restarted the
    /// settle period for as long as that is. No clauses are the end of a spec,
    /// which only settles. `predicate.call(i, record)` is the verdict of the
    /// clause `i`, noted in `found`.
    ///
    /// It looks at the records and at the KWEV log's events one by one, each
    /// at the time it came, so that where it ends does not depend on how many
    /// had come when it looked. `at` is then the first record it did not take,
    /// or the one that exceeded its clause. The handlers `ids` answer the
    /// requests it took and those before them: a later one is the next form's,
    /// where other handlers may be in force.
    fn settle(run: *Run, site: []const u8, clauses: []const Clause, limit: i64, found: []Found, at: *usize, predicate: anytype, ids: []const u32, dispatch: anytype) !Ended {
        const start = nowMs(run.proc.io);
        const deadline = start + limit;
        // With only `some`, no later record can change the outcome.
        const settles = for (clauses) |c| {
            if (c.quantifier != .some) break true;
        } else clauses.len == 0;
        // The next of `logged`. What came before `start` changes nothing.
        var log: usize = 0;
        // When the settle period last restarted.
        var last = start;
        while (true) {
            // Before `take`, which then has every record that came by `now`.
            const now = nowMs(run.proc.io);
            const s = try run.take(site);
            try run.handle(site, 0, at.*, ids, dispatch);
            while (true) {
                const next: ?Entry = if (at.* < run.seen.items.len) run.seen.items[at.*] else null;
                const event: ?i64 = if (log < run.logged.items.len and (next == null or run.logged.items[log] <= next.?.at_ms)) run.logged.items[log] else null;
                const time = event orelse if (next) |e| e.at_ms else now;
                // A timeout shorter than the settle period shortens it.
                const settled = @max(last, run.delivered_ms) + @min(run.quiet_ms, limit);
                const open = run.holdsOpen();
                const all = for (clauses, found) |c, f| {
                    if (!c.holds(f.matches.items.len)) break false;
                } else true;
                if (all and (!settles or (!open and time > settled and settled <= deadline))) return .held;
                if (time > deadline) return .timed_out;
                if (event != null) {
                    last = @max(last, time);
                    log += 1;
                    continue;
                }
                const entry = next orelse {
                    run.proc.waitChange(s.version, 1 + if (all and !open) @min(settled, deadline) else deadline);
                    break;
                };
                try run.handle(site, at.*, at.* + 1, ids, dispatch);
                const looked_at = for (clauses) |c| {
                    if (run.visible(entry.record, c.channel)) break true;
                } else false;
                if (looked_at) if (run.seen.items[at.*].forward) |f| if (!f.done) {
                    try run.handle(site, at.* + 1, run.seen.items.len, ids, dispatch);
                    if (now > deadline) return .timed_out;
                    run.proc.waitChange(s.version, 1 + deadline);
                    break;
                };
                if (Inbox.restarts(run.proc.inbox.roots.items, .{ .record = entry.record })) last = @max(last, time);
                for (clauses, found, 0..) |c, *f, i| {
                    if (!run.visible(entry.record, c.channel)) continue;
                    try run.note(f, at.*, try predicate.call(@intCast(i), .{ .r = entry.record }));
                    if (c.quantifier != .some and f.matches.items.len > c.wanted()) return .{ .exceeded = i };
                }
                at.* += 1;
            }
        }
    }

    /// How long a form waits, in ms.
    fn limitOf(run: *const Run, timeout: ?u64) i64 {
        return if (timeout) |ms| std.math.cast(i64, ms) orelse std.math.maxInt(i32) else run.timeout_ms;
    }

    /// Waits until as many records of `channel` in the window as `quantifier`
    /// wants are a `match` to `predicate.call(record)`. The first of them, or
    /// for `none` an empty record.
    pub fn awaitRecords(run: *Run, site: []const u8, channel: []const u8, quantifier: Quantifier, n: u32, timeout: ?u64, predicate: anytype, ids: []const u32, dispatch: anytype) !Record {
        try run.begin();
        _ = try run.known(site, channel);
        const limit = run.limitOf(timeout);
        const clause: Clause = .{ .text = site, .channel = channel, .quantifier = quantifier, .n = n };
        const from = run.window;
        var at = from;
        var found: [1]Found = .{.{}};
        defer found[0].deinit(run.gpa);
        const matches = &found[0].matches;
        const Only = struct {
            of: @TypeOf(predicate),
            fn call(p: @This(), _: u32, r: Record) !Verdict {
                return p.of.call(r);
            }
        };
        switch (try run.settle(site, &.{clause}, limit, &found, &at, Only{ .of = predicate }, ids, dispatch)) {
            .held => {},
            .exceeded => {
                // The report has all that are here.
                for (run.seen.items[at + 1 ..], at + 1..) |entry, i| {
                    if (run.visible(entry.record, channel)) try run.note(&found[0], i, try predicate.call(.{ .r = entry.record }));
                }
                return run.fail(.@"await-violation", site, "  {d} records match, and {d} may:\n{s}{s}", .{
                    matches.items.len, clause.wanted(), try run.listed(matches.items), try run.waiting(at + 1),
                });
            },
            .timed_out => {
                try run.upstreamsReached(site);
                return run.timedOut(site, clause, from, at, limit, &found[0]);
            },
        }
        // `some` holds at its first match: what matched after it is the
        // next `await`'s.
        const held = matches.items[0..if (quantifier == .some) 1 else matches.items.len];
        for (held) |i| run.seen.items[i].matched = true;
        if (held.len == 0) {
            run.window = at;
            run.reach = at;
            return .{ .r = &nothing };
        }
        run.window = held[held.len - 1] + 1;
        run.reach = held[0];
        return .{ .r = run.seen.items[held[0]].record };
    }

    /// Adds what a predicate made of the record at `at` to `found`.
    fn note(run: *Run, found: *Found, at: usize, verdict: Verdict) error{OutOfMemory}!void {
        switch (verdict) {
            .match => try found.matches.append(run.gpa, at),
            .other => {},
            .undecodable => |u| {
                // The strings are the predicate's: copy them.
                try found.undecodable.append(run.gpa, .{ .at = at, .expected = try run.proc.arena.allocator().dupe(u8, u.expected), .why = try run.reason(u) });
            },
        }
    }

    /// "missing-slot at $.total".
    fn reason(run: *Run, u: @FieldType(Verdict, "undecodable")) error{OutOfMemory}![]const u8 {
        const why = try run.proc.arena.allocator().print("{s} at {s}", .{ u.kind, u.path });
        // DFL names the kind `missing-slot`.
        std.mem.replaceScalar(u8, why[0..u.kind.len], '_', '-');
        return why;
    }

    /// Waits until each of `clauses` holds in the window, whatever the order
    /// of their records; one may match several. `predicate.call(i, record)`
    /// is the verdict of the clause `i`. `held[i]` is the first record that
    /// matched it, or an empty one.
    pub fn awaitAll(run: *Run, site: []const u8, clauses: []const Clause, timeout: ?u64, predicate: anytype, ids: []const u32, dispatch: anytype, held: []Record) !void {
        try run.begin();
        for (clauses) |c| _ = try run.known(site, c.channel);
        const limit = run.limitOf(timeout);
        const found = try run.gpa.alloc(Found, clauses.len);
        defer run.gpa.free(found);
        @memset(found, .{});
        defer for (found) |*f| f.deinit(run.gpa);

        const from = run.window;
        var at = from;
        switch (try run.settle(site, clauses, limit, found, &at, predicate, ids, dispatch)) {
            .held => {},
            .exceeded => |i| {
                const matches = found[i].matches.items;
                return run.fail(.@"await-violation", site, "  {s}: {d} records match, and {d} may:\n{s}{s}", .{
                    clauses[i].text, matches.len, clauses[i].wanted(), try run.listed(matches), try run.waiting(at + 1),
                });
            },
            .timed_out => {
                try run.upstreamsReached(site);
                return run.allTimedOut(site, clauses, from, at, limit, found);
            },
        }
        run.window = at;
        run.reach = at;
        for (clauses, found, held) |c, f, *h| {
            const matches = f.matches.items;
            for (matches[0..if (c.quantifier == .some) 1 else matches.len]) |i| run.seen.items[i].matched = true;
            h.* = .{ .r = if (matches.len > 0) run.seen.items[matches[0]].record else &nothing };
            if (matches.len > 0) run.reach = @min(run.reach, matches[0]);
        }
    }

    pub const nothing: records.Record = .{ .channel = "", .driver = .control, .op = "", .correlation = null };

    fn timedOut(run: *Run, site: []const u8, clause: Clause, from: usize, to: usize, limit: i64, found: *const Found) Error {
        if (found.matches.items.len == clause.wanted()) return run.fail(.@"await-timeout", site, "  {d} records match, as many as wanted, but {s} for {d} ms: the window did not settle\n{s}{s}", .{
            clause.wanted(), run.heldOpenBy("more kept coming"), limit, try run.listedOpen(), try run.comesLater(to),
        });
        return run.fail(.@"await-timeout", site, "  after {d} ms {s}{s}{s}", .{ limit, try run.counted(clause, from, to, found), try run.waiting(to), try run.comesLater(to) });
    }

    fn allTimedOut(run: *Run, site: []const u8, clauses: []const Clause, from: usize, to: usize, limit: i64, found: []const Found) Error {
        var met: usize = 0;
        var each: std.Io.Writer.Allocating = .init(run.proc.arena.allocator());
        for (clauses, found) |c, *f| {
            const holds = c.holds(f.matches.items.len);
            met += @intFromBool(holds);
            each.writer.print("  {s}: {s}: {s}", .{ if (holds) "met" else "unmet", c.text, try run.counted(c, from, to, f) }) catch return error.OutOfMemory;
        }
        return run.fail(.@"await-timeout", site, "  after {d} ms {d} of {d} clauses are met{s}{s}{s}\n{s}{s}{s}", .{
            limit, met, clauses.len, if (met != clauses.len) "" else ", but ", if (met != clauses.len) "" else run.heldOpenBy("more records kept coming"), if (met != clauses.len) "" else ": the window did not settle", each.written(), try run.waiting(to), try run.comesLater(to),
        });
    }

    /// How many records of the window, those at `from` up to `to`, `clause` has
    /// of those it wants, and which they and the others of its channel are.
    fn counted(run: *Run, clause: Clause, from: usize, to: usize, found: *const Found) error{OutOfMemory}![]const u8 {
        const channel = clause.channel;
        const matches = found.matches.items;
        const undecodable = found.undecodable.items;
        var others: std.ArrayList(usize) = .empty;
        defer others.deinit(run.gpa);
        // `undecodable` is in the order of the records.
        var next: usize = 0;
        for (run.seen.items[from..to], from..) |entry, i| {
            if (next < undecodable.len and undecodable[next].at == i) {
                next += 1;
                continue;
            }
            if (run.visible(entry.record, channel) and std.mem.findScalar(usize, matches, i) == null) try others.append(run.gpa, i);
        }
        return run.proc.arena.allocator().print("{d} of {s}{d} records match on {s}\n{s}{s}  {d} other records on {s} in the window{s}\n{s}", .{
            // More than it wants is a violation for all but `some`.
            matches.len,                           if (matches.len > clause.wanted()) "at least " else "", clause.wanted(),  channel,
            try run.listed(matches),               try run.listedUndecodable(channel, undecodable),        others.items.len, channel,
            if (others.items.len > 0) ":" else "", try run.listed(others.items),
        });
    }

    /// The records that are none of an `await`'s TYPE, with why, for a
    /// report; "" when there is none.
    fn listedUndecodable(run: *Run, channel: []const u8, undecodable: []const Undecodable) error{OutOfMemory}![]const u8 {
        if (undecodable.len == 0) return "";
        const most = 10;
        var out: std.Io.Writer.Allocating = .init(run.proc.arena.allocator());
        out.writer.print("  {d} record{s} on {s} did not decode as {s}:\n", .{
            undecodable.len, if (undecodable.len == 1) "" else "s", channel, undecodable[0].expected,
        }) catch return error.OutOfMemory;
        for (undecodable[0..@min(undecodable.len, most)]) |u| out.writer.print("    {f}\n      {s}\n", .{ run.seen.items[u.at].record, u.why }) catch return error.OutOfMemory;
        if (undecodable.len > most) out.writer.print("    and {d} more\n", .{undecodable.len - most}) catch return error.OutOfMemory;
        return out.written();
    }

    /// The records at `indices`, a line each, for a report.
    fn listed(run: *Run, indices: []const usize) error{OutOfMemory}![]const u8 {
        const most = 10;
        var out: std.Io.Writer.Allocating = .init(run.proc.arena.allocator());
        for (indices[0..@min(indices.len, most)]) |i| out.writer.print("    {f}\n", .{run.seen.items[i].record}) catch return error.OutOfMemory;
        if (indices.len > most) out.writer.print("    and {d} more\n", .{indices.len - most}) catch return error.OutOfMemory;
        return out.written();
    }

    /// The SUT's requests no handler has answered (§6.5), of the records up to
    /// `to`, those whose upstream has not responded, and the messages no
    /// consumer has taken, for a report.
    fn waiting(run: *Run, to: usize) error{OutOfMemory}![]const u8 {
        const now = nowMs(run.proc.io);
        var out: std.Io.Writer.Allocating = .init(run.proc.arena.allocator());
        for (run.seen.items[0..to]) |entry| {
            if (entry.answered or !entry.record.synchronous()) continue;
            out.writer.print("  {f} waited {d} ms with no handler\n", .{ entry.record, now - entry.at_ms }) catch return error.OutOfMemory;
        }
        out.writer.writeAll(try run.listedOpen()) catch return error.OutOfMemory;
        return out.written();
    }

    /// The `on`s of `later` whose channel has a request no handler has
    /// answered, of the records up to `to`, for the report of a form that
    /// timed out (§6.5).
    fn comesLater(run: *Run, to: usize) error{OutOfMemory}![]const u8 {
        var out: std.Io.Writer.Allocating = .init(run.proc.arena.allocator());
        var lines = std.mem.tokenizeScalar(u8, run.later, '\n');
        while (lines.next()) |line| {
            const channel, const place = std.mem.cutScalar(u8, line, ' ') orelse continue;
            for (run.seen.items[0..to]) |entry| {
                if (entry.answered or !entry.record.synchronous() or !std.mem.eql(u8, entry.record.channel, channel)) continue;
                out.writer.print("  an `on` for {s} comes after this form, at {s}\n", .{ channel, place }) catch return error.OutOfMemory;
                break;
            }
        }
        return out.written();
    }

    // -- check ------------------------------------------------------------

    /// The failure of the check of `expression` (§12.2). `values` is put in
    /// order.
    pub fn checkFailed(run: *Run, about: ?Record, site: []const u8, expression: []const u8, values: []Subexpression, differences: []const []const u8) Error!void {
        try run.begin();
        // Not `take`: the check is false, whatever became of the SUT. What
        // comes now is not of the run an invariant looks at.
        if (run.invariant == null) _ = try run.snapshot();
        var out: std.Io.Writer.Allocating = .init(run.proc.arena.allocator());
        drawValues(&out.writer, expression, values) catch return error.OutOfMemory;
        if (differences.len > 0) out.writer.writeAll("  the two differ:\n") catch return error.OutOfMemory;
        for (differences) |line| out.writer.print("    {s}\n", .{line}) catch return error.OutOfMemory;
        if (about) |r| out.writer.print("  of the record\n    {f}\n", .{r.r}) catch return error.OutOfMemory;
        return run.fail(.check, site, "{s}{s}", .{ out.written(), if (run.invariant == null) try run.waiting(run.seen.items.len) else "" });
    }

    /// Fails the run when `verdict`, what `run.contract` makes of the response
    /// `got`, is no match.
    pub fn checkContract(run: *Run, site: []const u8, got: Record, verdict: Verdict) Error!void {
        if (verdict == .match) return;
        const c = run.contract.?;
        const why = try run.undecoded(verdict);
        return run.fail(.check, site, "  the response is not that of the contract `{s}`:\n    {s}\n  it is\n    {f}\n{s}{s}", .{ c.name, c.response, got.r, why, try run.waiting(run.seen.items.len) });
    }

    /// Why a response is not a contract's that `verdict` is of: nothing when it
    /// is for its status or the PREDICATE, which are both in the report.
    fn undecoded(run: *Run, verdict: Verdict) error{OutOfMemory}![]const u8 {
        return switch (verdict) {
            .match, .other => "",
            .undecodable => |u| run.proc.arena.allocator().print("      it did not decode as {s}: {s}\n", .{ u.expected, try run.reason(u) }),
        };
    }

    /// `expression`, and under it each of `values` where it starts:
    ///
    ///     (= (.total it) 9999)
    ///        |       |
    ///        |       #S(order :total 3750)
    ///        3750
    fn drawValues(w: *std.Io.Writer, expression: []const u8, values: []Subexpression) std.Io.Writer.Error!void {
        std.mem.sortUnstable(Subexpression, values, {}, Subexpression.before);
        try w.print("  {s}\n", .{expression});
        if (values.len == 0) return;
        try drawBars(w, expression, values);
        try w.writeByte('\n');
        var left = values.len;
        while (left > 0) {
            left -= 1;
            try drawBars(w, expression, values[0..left]);
            const from = if (left > 0) values[left - 1].at + 1 else 0;
            try indent(w, expression[from..values[left].at], left == 0);
            try w.print("{s}\n", .{values[left].value});
        }
    }

    /// A line up to the last of `values`, a bar where each starts.
    fn drawBars(w: *std.Io.Writer, expression: []const u8, values: []const Subexpression) std.Io.Writer.Error!void {
        var from: usize = 0;
        for (values, 0..) |v, i| {
            try indent(w, expression[from..v.at], i == 0);
            try w.writeByte('|');
            from = v.at + 1;
        }
    }

    /// As many spaces as `text` has characters, after the report's own when
    /// it is the start of a line.
    fn indent(w: *std.Io.Writer, text: []const u8, starts: bool) std.Io.Writer.Error!void {
        if (starts) try w.writeAll("  ");
        for (text) |c| if (c & 0xc0 != 0x80) try w.writeByte(' ');
    }

    // -- The end ----------------------------------------------------------

    pub fn closed(run: *Run, site: []const u8, channel: []const u8) Error!void {
        try run.begin();
        const c = try run.known(site, channel);
        try run.closed_channels.append(run.gpa, .{ .site = try run.proc.arena.allocator().dupe(u8, site), .channel = c.name });
    }

    /// The end of a spec that has not failed (§6.1): waits until nothing more
    /// comes (§6.3), handlers still answering. The invariants and
    /// `checkClosed` follow, and see what came until then.
    pub fn end(run: *Run, ids: []const u32, dispatch: anytype) !void {
        try run.begin();
        const site = "the end of the spec";
        const Nothing = struct {
            fn call(_: @This(), _: u32, _: Record) error{}!Verdict {
                unreachable; // there is no clause
            }
        };
        var at = run.window;
        switch (try run.settle(site, &.{}, run.timeout_ms, &.{}, &at, Nothing{}, ids, dispatch)) {
            .held => run.seen.shrinkRetainingCapacity(at),
            .exceeded => unreachable,
            .timed_out => {
                try run.upstreamsReached(site);
                return run.fail(.@"await-timeout", site, "  {s} for {d} ms: the spec did not settle\n{s}", .{
                    run.heldOpenBy("records kept coming"), run.timeout_ms, try run.listedOpen(),
                });
            },
        }
    }

    /// Holds the run to `invariant` until `judged`; false, and not, when it
    /// has failed.
    pub fn judge(run: *Run, invariant: Invariant) error{OutOfMemory}!bool {
        if (run.failure != null) return false;
        const arena = run.proc.arena.allocator();
        run.invariant = .{ .name = try arena.dupe(u8, invariant.name), .doc = try arena.dupe(u8, invariant.doc), .site = try arena.dupe(u8, invariant.site) };
        return true;
    }

    /// The end of what `judge` began. `ended` is whether the invariant raised
    /// nothing.
    pub fn judged(run: *Run, ended: bool) void {
        const invariant = run.invariant.?;
        if (!ended) run.failRaised(invariant.site);
        run.invariant = null;
    }

    /// An invariant's `await`: the records of `channel` of the whole run that
    /// are a `match` to `predicate.call(record)`, in `allocator`. They must be
    /// as many as `quantifier` wants, where `some` wants no more than there
    /// are.
    pub fn matching(run: *Run, allocator: std.mem.Allocator, site: []const u8, channel: []const u8, quantifier: Quantifier, n: u32, predicate: anytype) ![]const Record {
        try run.begin();
        _ = try run.known(site, channel);
        const clause: Clause = .{ .text = site, .channel = channel, .quantifier = quantifier, .n = n };
        const wanted = clause.wanted();
        var found: Found = .{};
        defer found.deinit(run.gpa);
        for (run.seen.items, 0..) |entry, i| {
            if (run.visible(entry.record, channel)) try run.note(&found, i, try predicate.call(.{ .r = entry.record }));
        }
        const matches = found.matches.items;
        if (quantifier != .some) {
            if (matches.len > wanted) return run.fail(.@"await-violation", site, "  {d} records of the run match, and {d} may:\n{s}", .{ matches.len, wanted, try run.listed(matches) });
            if (matches.len < wanted) return run.fail(.@"await-violation", site, "  in the whole run {s}", .{try run.counted(clause, 0, run.seen.items.len, &found)});
        }
        const out = try allocator.alloc(Record, matches.len);
        for (out, matches) |*to, i| to.* = .{ .r = run.seen.items[i].record };
        return out;
    }

    /// Checks the closed channels, once the end of the spec has settled.
    pub fn checkClosed(run: *Run) Error!void {
        try run.begin();
        for (run.closed_channels.items) |c| {
            var left: std.ArrayList(usize) = .empty;
            defer left.deinit(run.gpa);
            for (run.seen.items, 0..) |entry, i| {
                if (!entry.matched and run.visible(entry.record, c.channel)) try left.append(run.gpa, i);
            }
            if (left.items.len > 0) return run.fail(.@"closed-violation", c.site, "  {d} records on {s} were matched by no on and no await:\n{s}", .{ left.items.len, c.channel, try run.listed(left.items) });
        }
    }
};

// ---------------------------------------------------------------------------

const testing = std.testing;
const core = @import("kw-core");
const forward = @import("forward.zig");
const CorrelationID = core.correlation.CorrelationID;

/// A run with no SUT, whose records the test puts in the inbox itself.
const Fixture = struct {
    run: Run,
    arena: std.heap.ArenaAllocator,

    fn init(f: *Fixture) void {
        f.arena = .init(testing.allocator);
        f.run = .{
            .gpa = testing.allocator,
            .proc = .{
                .gpa = testing.allocator,
                .io = testing.io,
                .threaded = undefined,
                .arena = .init(testing.allocator),
                .inbox = .{ .limit = 1 << 20 },
                .log = .{},
                .http_arena = .init(testing.allocator),
            },
            .name = "a-spec",
            .doc = "A spec.",
            .site = "specs/x.dfl:9",
            .seed = 0,
            .channels = &.{
                .{ .name = "amqp", .driver = .amqp, .mount = "amqp" },
                .{ .name = "http-client", .driver = .http_client, .mount = "upstream" },
            },
            .quiet_ms = 40,
            .timeout_ms = 120,
        };
        f.run.proc.log.gpa = testing.allocator;
    }

    fn deinit(f: *Fixture) void {
        f.run.deinit();
        f.arena.deinit();
    }

    fn put(f: *Fixture, driver: records.Driver, op: []const u8, body: []const u8, id: ?CorrelationID) !void {
        const record = try f.arena.allocator().create(records.Record);
        const bytes: []const u8 = if (id) |i| try f.arena.allocator().dupe(u8, &i.toBytes()) else "";
        record.* = .{ .channel = driver.wireName(), .driver = driver, .op = op, .correlation = id, .correlation_bytes = bytes, .body = body };
        try f.run.proc.inbox.arrivals.append(testing.allocator, .{ .record = record, .at_ms = nowMs(testing.io) });
        f.run.proc.inbox.version += 1;
    }

    fn publish(f: *Fixture, body: []const u8) !void {
        try f.put(.amqp, "publish", body, null);
    }

    /// `publish`, of a record that arrives `after_ms` after `since`, the last
    /// event of the spec's traces before it being logged at `logged_ms`. What
    /// has yet to come is there as it is for a harness that looks late.
    fn publishAt(f: *Fixture, body: []const u8, since: i64, after_ms: i64, logged_ms: i64) !void {
        try f.publish(body);
        const inbox = &f.run.proc.inbox;
        inbox.arrivals.items[inbox.arrivals.items.len - 1].at_ms = since + after_ms;
        try inbox.logged.append(testing.allocator, since + logged_ms);
    }

    /// `put`, of a record that arrives at `at_ms`, after those before it.
    fn putAt(f: *Fixture, at_ms: i64, driver: records.Driver, op: []const u8, body: []const u8, id: ?CorrelationID) !void {
        try f.put(driver, op, body, id);
        const arrivals = f.run.proc.inbox.arrivals.items;
        arrivals[arrivals.len - 1].at_ms = at_ms;
    }

    /// An `await-all` of `clauses` on amqp. The predicate of each matches the
    /// records whose body is its text.
    fn waitAll(f: *Fixture, clauses: []const Clause, timeout: ?u64) !void {
        var held: [4]Record = undefined;
        try f.run.awaitAll("s", clauses, timeout, Each{ .clauses = clauses }, &.{}, None{}, held[0..clauses.len]);
        for (clauses, held[0..clauses.len]) |c, h| try testing.expectEqualStrings(if (c.wanted() == 0) "" else c.text, h.r.body);
    }

    fn wait(f: *Fixture, quantifier: Quantifier, n: u32, body: []const u8) !Record {
        return f.run.awaitRecords("s", "amqp", quantifier, n, null, Is{ .body = body }, &.{}, None{});
    }

    fn expectFailure(f: *Fixture, kind: ?Kind, says: []const u8) !void {
        try testing.expectEqual(kind, f.run.failure.?.kind);
        if (std.mem.find(u8, f.run.failure.?.text, says) == null) {
            std.debug.print("the report has no \"{s}\":\n{s}\n", .{ says, f.run.failure.?.text });
            return error.TestUnexpectedResult;
        }
    }
};

/// Matches the records whose body is `body`. It cannot read a body "bad".
const Is = struct {
    body: []const u8,
    fn call(p: Is, r: Record) error{}!Verdict {
        if (std.mem.eql(u8, r.r.body, "bad")) return .{ .undecodable = .{ .expected = "order", .kind = "missing_slot", .path = "$.qty" } };
        return if (std.mem.eql(u8, r.r.body, p.body)) .match else .other;
    }
};

/// `Is` of the text of each clause.
const Each = struct {
    clauses: []const Clause,
    fn call(p: Each, i: u32, r: Record) error{}!Verdict {
        return (Is{ .body = p.clauses[i].text }).call(r);
    }
};

fn onAmqp(quantifier: Quantifier, n: u32, body: []const u8) Clause {
    return .{ .text = body, .channel = "amqp", .quantifier = quantifier, .n = n };
}

const Response = struct { status: u16, headers: []const records.Pair, body: []const u8, passthrough: bool = false, delay: u64 = 0, capture: []const u8 = "", redacts: bool = false, redact: []const []const u8 = &.{}, recorded: []const u8 = "", breach: ?Breach = null };
/// As kwspec:host's.
const Breach = struct {
    contract: []const u8,
    response: []const u8,
    why: []const u8,
    verdict: ?struct { matches: bool, expected: []const u8, undecodable: ?struct { kind: enum { missing_slot }, path: []const u8 } } = null,
};

const None = struct {
    fn call(_: None, _: u32, _: u32, _: Record) error{}!?Response {
        return null;
    }
};

test "an await sees what came after the record the one before it matched, not before" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    for ([_][]const u8{ "a", "b", "b", "c" }) |body| try f.publish(body);
    _ = try f.wait(.some, 0, "b");
    _ = try f.wait(.some, 0, "b"); // the second one
    _ = try f.wait(.some, 0, "c");
    try testing.expectError(error.SpecFailed, f.wait(.some, 0, "a"));
    try f.expectFailure(.@"await-timeout", "0 of 1 records match");
}

test "exactly-once and count refuse one more, and one that comes before the window settles" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try f.publish("a");
    try f.publish("a");
    try f.publish("b");
    _ = try f.wait(.count, 2, "a");
    // The window opened after the second a, though b was there as it settled.
    _ = try f.wait(.exactly_once, 0, "b");
    try f.publish("c");
    // The late one ends the wait, so a long quiet period costs nothing.
    f.run.quiet_ms = 20_000;
    f.run.timeout_ms = 40_000;
    var late = try testing.io.concurrent(struct {
        fn put(g: *Fixture) void {
            testing.io.sleep(.fromMilliseconds(15), .awake) catch {};
            const inbox = &g.run.proc.inbox;
            const record = inbox.arrivals.items[inbox.arrivals.items.len - 1].record;
            inbox.mutex.lockUncancelable(testing.io);
            defer inbox.mutex.unlock(testing.io);
            inbox.arrivals.append(testing.allocator, .{ .record = record, .at_ms = nowMs(testing.io) }) catch {};
            inbox.version += 1;
            inbox.changed.broadcast(testing.io);
        }
    }.put, .{&f});
    defer late.await(testing.io);
    try testing.expectError(error.SpecFailed, f.wait(.exactly_once, 0, "c"));
    try f.expectFailure(.@"await-violation", "2 records match, and 1 may");
}

test "none holds once nothing comes, and what it passed over is out of reach" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try f.publish("a");
    const start = nowMs(testing.io);
    _ = try f.wait(.none, 0, "b");
    try testing.expect(nowMs(testing.io) - start >= 40);
    try testing.expectError(error.SpecFailed, f.wait(.some, 0, "a"));
}

test "an await-all takes its records in any order, where two awaits do not" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    for (0..2) |_| for ([_][]const u8{ "b", "a" }) |body| try f.publish(body);
    f.run.quiet_ms = 20_000;
    const start = nowMs(testing.io);
    try f.waitAll(&.{ onAmqp(.some, 0, "a"), onAmqp(.some, 0, "b") }, null);
    try testing.expect(nowMs(testing.io) - start < 10_000); // it does not settle
    _ = try f.wait(.some, 0, "a");
    try testing.expectError(error.SpecFailed, f.wait(.some, 0, "b"));
}

test "one record counts for each clause of an await-all it matches, and closed has it matched" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try f.publish("a");
    try f.waitAll(&.{ onAmqp(.some, 0, "a"), onAmqp(.exactly_once, 0, "a"), onAmqp(.count, 1, "a") }, null);
    try f.publish("b");
    try f.publish("b");
    try f.waitAll(&.{onAmqp(.count, 2, "b")}, null);
    try f.run.closed("the closed", "amqp");
    try f.run.end(&.{}, None{});
    try f.run.checkClosed();
}

test "an await-all of some completes at the last record it needed" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    for ([_][]const u8{ "x", "b", "c", "a", "a", "d" }) |body| try f.publish(body);
    try f.waitAll(&.{ onAmqp(.some, 0, "a"), onAmqp(.some, 0, "b") }, null);
    // The next on reaches the records it matched, from the first.
    const id = try f.run.install("s", "http-client", "respond");
    try testing.expectEqual(1, f.run.handlers.items[id].from);
    // The second a is after it, c before.
    try testing.expectEqual(4, f.run.window);
    _ = try f.wait(.some, 0, "a");
    _ = try f.wait(.some, 0, "d");
    f.run.window = 4;
    try testing.expectError(error.SpecFailed, f.wait(.some, 0, "c"));
}

test "an await-all with a clause that settles completes at the moment the window settled" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    // Late enough that a slow start of the test changes nothing.
    f.run.quiet_ms = 10_000;
    f.run.timeout_ms = 60_000;
    const now = nowMs(testing.io);
    try f.publish("a");
    try f.publishAt("b", now, 5_000, 0);
    // In the window for the event logged at 12000, else it settled at 15000.
    try f.publishAt("c", now, 18_000, 12_000);
    // It settled at 28000: the next one's, though it is here already.
    try f.publishAt("d", now, 28_500, 12_000);
    try f.publishAt("a", now, 28_501, 12_000);
    try f.waitAll(&.{ onAmqp(.some, 0, "b"), onAmqp(.exactly_once, 0, "a"), onAmqp(.none, 0, "x") }, null);
    try testing.expectEqual(3, f.run.window);
    try testing.expectEqual(0, f.run.reach);
    _ = try f.wait(.some, 0, "d");
    _ = try f.wait(.some, 0, "a");
}

test "an event of the KWEV log keeps an await-all's window open, but does not open it again" {
    const Case = struct { logged: []const i64, again_ms: i64, violates: bool };
    for ([_]Case{
        .{ .logged = &.{9_000}, .again_ms = 12_000, .violates = true },
        // Quiet from 0 to 10000, whatever was logged by the time it looks.
        .{ .logged = &.{21_000}, .again_ms = 22_000, .violates = false },
        // Open to 26000, and each event counts, not only the last.
        .{ .logged = &.{ 8_000, 16_000 }, .again_ms = 25_000, .violates = true },
        .{ .logged = &.{ 8_000, 16_000, 27_000 }, .again_ms = 28_000, .violates = false },
    }) |case| {
        var f: Fixture = undefined;
        f.init();
        defer f.deinit();
        f.run.quiet_ms = 10_000;
        f.run.timeout_ms = 60_000;
        const now = nowMs(testing.io);
        try f.publish("a");
        for (case.logged) |ms| try f.run.proc.inbox.logged.append(testing.allocator, now + ms);
        try f.publishAt("a", now, case.again_ms, case.logged[case.logged.len - 1]);
        const got = f.waitAll(&.{onAmqp(.exactly_once, 0, "a")}, null);
        if (case.violates) {
            try testing.expectError(error.SpecFailed, got);
            try f.expectFailure(.@"await-violation", "a: 2 records match, and 1 may");
        } else {
            try got;
            try testing.expectEqual(1, f.run.window);
            _ = try f.wait(.some, 0, "a"); // the next one's
        }
    }
}

/// Whose a scripted record is.
const Of = enum {
    own,
    uncorrelated,
    other,

    fn id(of: Of, root: ?CorrelationID) ?CorrelationID {
        return switch (of) {
            .own => root.?.hop(testing.io, 2),
            .uncorrelated => null,
            .other => .newRoot(testing.io, 0, 1),
        };
    }
};

test "await, await-all and the end of a spec settle at the same instant, by one rule" {
    const Step = struct { ms: i64, driver: records.Driver = .amqp, op: []const u8 = "publish", of: Of = .own, logged: bool = false };
    for ([_]struct { sent: bool = true, steps: []const Step, settled: i64 }{
        .{ .steps = &.{}, .settled = 10_000 },
        // The spec's traces: of AMQP's calls only a publish.
        .{ .steps = &.{.{ .ms = 6_000 }}, .settled = 16_000 },
        .{ .steps = &.{.{ .ms = 6_000, .driver = .http_client, .op = "request" }}, .settled = 16_000 },
        .{ .steps = &.{.{ .ms = 6_000, .logged = true }}, .settled = 16_000 },
        .{ .steps = &.{.{ .ms = 6_000, .op = "open_channel" }}, .settled = 10_000 },
        .{ .steps = &.{.{ .ms = 6_000, .op = "close_channel" }}, .settled = 10_000 },
        .{ .steps = &.{.{ .ms = 6_000, .op = "declare_ephemeral_queue" }}, .settled = 10_000 },
        .{ .steps = &.{.{ .ms = 6_000, .op = "declare_durable_queue" }}, .settled = 10_000 },
        .{ .steps = &.{.{ .ms = 6_000, .op = "bind" }}, .settled = 10_000 },
        .{ .steps = &.{.{ .ms = 6_000, .op = "unbind" }}, .settled = 10_000 },
        .{ .steps = &.{.{ .ms = 6_000, .op = "ack" }}, .settled = 10_000 },
        .{ .steps = &.{.{ .ms = 6_000, .op = "nack" }}, .settled = 10_000 },
        // Nothing else, once the spec has sent something.
        .{ .steps = &.{.{ .ms = 6_000, .of = .uncorrelated }}, .settled = 10_000 },
        .{ .steps = &.{.{ .ms = 6_000, .of = .other }}, .settled = 10_000 },
        .{ .steps = &.{.{ .ms = 6_000, .driver = .http_client, .op = "request", .of = .uncorrelated }}, .settled = 10_000 },
        // Before that everything but AMQP's housekeeping.
        .{ .sent = false, .steps = &.{.{ .ms = 6_000, .of = .uncorrelated }}, .settled = 16_000 },
        .{ .sent = false, .steps = &.{.{ .ms = 6_000, .of = .other }}, .settled = 16_000 },
        .{ .sent = false, .steps = &.{.{ .ms = 6_000, .driver = .cron, .op = "scheduled", .of = .uncorrelated }}, .settled = 16_000 },
        .{ .sent = false, .steps = &.{.{ .ms = 6_000, .logged = true }}, .settled = 16_000 },
        .{ .sent = false, .steps = &.{.{ .ms = 6_000, .op = "bind", .of = .uncorrelated }}, .settled = 10_000 },
        .{ .sent = false, .steps = &.{.{ .ms = 6_000, .op = "ack", .of = .other }}, .settled = 10_000 },
        // Quiet from 14000 to 24000: what comes after that opens it no more.
        .{ .steps = &.{ .{ .ms = 6_000 }, .{ .ms = 12_000, .of = .uncorrelated }, .{ .ms = 14_000, .logged = true }, .{ .ms = 22_000, .op = "ack" }, .{ .ms = 26_000 }, .{ .ms = 28_000, .logged = true } }, .settled = 24_000 },
    }, 0..) |case, n| for ([_]enum { await_none, await_all_none, end }{ .await_none, .await_all_none, .end }) |form| {
        errdefer std.debug.print("case {d}, {t}\n", .{ n, form });
        var f: Fixture = undefined;
        f.init();
        defer f.deinit();
        const root: ?CorrelationID = if (case.sent) try f.run.proc.newRoot("a-spec") else null;
        f.run.quiet_ms = 10_000;
        f.run.timeout_ms = 60_000;
        const now = nowMs(testing.io);
        // A record that restarts nothing every 2 s, to tell when it settled.
        var steps = case.steps;
        var ms: i64 = 1_000;
        while (ms < 40_000) : (ms += 2_000) {
            while (steps.len > 0 and steps[0].ms < ms) : (steps = steps[1..]) {
                const step = steps[0];
                if (step.logged)
                    try f.run.proc.inbox.logged.append(testing.allocator, now + step.ms)
                else
                    try f.putAt(now + step.ms, step.driver, step.op, "", step.of.id(root));
            }
            try f.putAt(now + ms, .amqp, "open_channel", "", null);
        }
        switch (form) {
            .await_none => _ = try f.wait(.none, 0, "x"),
            .await_all_none => try f.waitAll(&.{onAmqp(.none, 0, "x")}, null),
            .end => try f.run.end(&.{}, None{}),
        }
        const taken = if (form == .end) f.run.seen.items.len else f.run.window;
        const arrivals = f.run.proc.inbox.arrivals.items;
        try testing.expect(arrivals[taken - 1].at_ms <= now + case.settled);
        try testing.expect(arrivals[taken].at_ms > now + case.settled);
    };
}

test "a publish of the spec's traces keeps the window of an exactly-once open for one more match, which is a violation" {
    for ([_]struct { []const u8, Of, bool }{
        .{ "publish", .own, true },
        .{ "publish", .uncorrelated, false },
        .{ "publish", .other, false },
        .{ "bind", .own, false },
        .{ "ack", .own, false },
    }) |case| for ([_]bool{ false, true }) |all| {
        const op, const of, const keeps_open = case;
        var f: Fixture = undefined;
        f.init();
        defer f.deinit();
        const root = try f.run.proc.newRoot("a-spec");
        f.run.quiet_ms = 10_000;
        f.run.timeout_ms = 40_000;
        const now = nowMs(testing.io);
        try f.put(.amqp, "publish", "a", root);
        try f.putAt(now + 6_000, .amqp, op, "b", of.id(root));
        try f.putAt(now + 12_000, .amqp, "publish", "a", root);
        const got = if (all) f.waitAll(&.{onAmqp(.exactly_once, 0, "a")}, null) else if (f.wait(.exactly_once, 0, "a")) |_| {} else |err| err;
        if (keeps_open) {
            try testing.expectError(error.SpecFailed, got);
            try f.expectFailure(.@"await-violation", "2 records match, and 1 may");
        } else {
            try got;
            _ = try f.wait(.some, 0, "a"); // the next one's
        }
    };
}

test "an await that has more matches than it may lists all that are here" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    for ([_][]const u8{ "a", "a", "b", "a" }) |body| try f.publish(body);
    try testing.expectError(error.SpecFailed, f.wait(.exactly_once, 0, "a"));
    try testing.expectEqualStrings(
        \\  3 records match, and 1 may:
        \\    amqp publish a
        \\    amqp publish a
        \\    amqp publish a
        \\
    , f.run.failure.?.text);
}

test "what comes once the end has settled is in no invariant and no closed, though it is here already" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const root = try f.run.proc.newRoot("a-spec");
    f.run.quiet_ms = 10_000;
    f.run.timeout_ms = 60_000;
    const now = nowMs(testing.io);
    try f.put(.amqp, "publish", "a", root);
    try f.putAt(now + 12_000, .amqp, "publish", "late", root);
    _ = try f.wait(.some, 0, "a");
    try f.run.closed("the closed", "amqp");
    try f.run.end(&.{}, None{});
    try testing.expectEqualStrings("a ", try matched(&f, .some, 0, Any{}));
    try f.run.checkClosed();
}

/// Answers every request, and counts them.
const Counted = struct {
    calls: usize = 0,
    fn call(c: *Counted, _: u32, _: u32, _: Record) error{}!?Response {
        c.calls += 1;
        return .{ .status = 200, .headers = &.{}, .body = "" };
    }
};

test "a form's handlers answer the requests that came until it completed, and leave a later one to the next form's" {
    const Form = enum { await_none, await_exactly_once, await_some, await_all_none, await_all_some, end };
    // One with no correlation cannot be answered (`records.respond`).
    for (std.enums.values(Form)) |form| for ([_]bool{ true, false }) |sent| for ([_]Of{ .own, .other }) |of| for ([_]bool{ false, true }) |late| {
        if (of == .own and !sent) continue;
        errdefer std.debug.print("{t}, sent {}, {t}, late {}\n", .{ form, sent, of, late });
        var f: Fixture = undefined;
        f.init();
        defer f.deinit();
        var w: Wire = undefined;
        try w.init(&f, .http_client);
        defer w.deinit();
        defer w.ch.sut_input.close(testing.io);
        defer w.ch.sut_output.close(testing.io);
        const root: ?CorrelationID = if (sent) try f.run.proc.newRoot("a-spec") else null;
        f.run.quiet_ms = 10_000;
        f.run.timeout_ms = 60_000;
        const first = try f.run.install("s", "http-client", "respond");
        const now = nowMs(testing.io);
        // `some` completes at a, those that settle at 12000. All is here when
        // they look.
        if (!late) try f.putAt(now + 1_000, .http_client, "request", "r", of.id(root));
        try f.putAt(now + 2_000, .amqp, "publish", "a", root);
        if (late) try f.putAt(now + 13_000, .http_client, "request", "r", of.id(root));
        try f.putAt(now + 40_000, .amqp, "ack", "", null);

        var old: Counted = .{};
        const ids = [_]u32{first};
        var held: [1]Record = undefined;
        const none = [_]Clause{onAmqp(.none, 0, "x")};
        const some = [_]Clause{onAmqp(.some, 0, "a")};
        switch (form) {
            .await_none => _ = try f.run.awaitRecords("s", "amqp", .none, 0, null, Is{ .body = "x" }, &ids, &old),
            .await_exactly_once => _ = try f.run.awaitRecords("s", "amqp", .exactly_once, 0, null, Is{ .body = "a" }, &ids, &old),
            .await_some => _ = try f.run.awaitRecords("s", "amqp", .some, 0, null, Is{ .body = "a" }, &ids, &old),
            .await_all_none => try f.run.awaitAll("s", &none, null, Each{ .clauses = &none }, &ids, &old, &held),
            .await_all_some => try f.run.awaitAll("s", &some, null, Each{ .clauses = &some }, &ids, &old, &held),
            .end => try f.run.end(&ids, &old),
        }
        try testing.expectEqual(@intFromBool(!late), old.calls);
        if (form == .end) {
            try testing.expectEqual(@as(usize, if (late) 1 else 2), f.run.seen.items.len);
            continue;
        }

        // The first handler has ended: the request is one for the next `on`.
        // This form starts at 0 too, and is to see 13000.
        f.run.quiet_ms = 20_000;
        const next = try f.run.install("s", "http-client", "respond");
        var new: Counted = .{};
        _ = try f.run.awaitRecords("s", "amqp", .none, 0, null, Is{ .body = "x" }, &.{next}, &new);
        try testing.expectEqual(@intFromBool(late), new.calls);
    };
}

test "each form that settles answers a request from before its window that an `on` still reaches" {
    for ([_]enum { await_none, await_all_none, end }{ .await_none, .await_all_none, .end }) |form| {
        errdefer std.debug.print("{t}\n", .{form});
        var f: Fixture = undefined;
        f.init();
        defer f.deinit();
        var w: Wire = undefined;
        try w.init(&f, .http_client);
        defer w.deinit();
        defer w.ch.sut_input.close(testing.io);
        defer w.ch.sut_output.close(testing.io);
        try f.put(.http_client, "request", "r", try f.run.proc.newRoot("a-spec"));
        _ = try f.run.awaitRecords("s", "http-client", .some, 0, null, Is{ .body = "r" }, &.{}, None{});
        try testing.expectEqual(1, f.run.window);
        const ids = [_]u32{try f.run.install("s", "http-client", "respond")};
        var counted: Counted = .{};
        const none = [_]Clause{onAmqp(.none, 0, "x")};
        var held: [1]Record = undefined;
        switch (form) {
            .await_none => _ = try f.run.awaitRecords("s", "amqp", .none, 0, null, Is{ .body = "x" }, &ids, &counted),
            .await_all_none => try f.run.awaitAll("s", &none, null, Each{ .clauses = &none }, &ids, &counted, &held),
            .end => try f.run.end(&ids, &counted),
        }
        try testing.expectEqual(1, counted.calls);
    }
}

test "a form that fails neither answers nor names a request that came after its failure" {
    for ([_]Quantifier{ .some, .none }) |quantifier| for ([_]bool{ false, true }) |all| for ([_]bool{ false, true }) |late| {
        var f: Fixture = undefined;
        f.init();
        defer f.deinit();
        f.run.later = "http-client x.dfl:4\n";
        f.run.timeout_ms = 50;
        const now = nowMs(testing.io);
        // `none` is violated by b, `some` times out.
        if (!late) try f.put(.http_client, "request", "r", null);
        try f.publish("b");
        if (late) try f.putAt(now + 20_000, .http_client, "request", "r", null);
        const id = try f.run.install("s", "http-client", "respond");
        // Takes only what is late, which it must not be asked for.
        const Late = struct {
            late: bool,
            calls: usize = 0,
            fn call(l: *@This(), _: u32, _: u32, _: Record) error{}!?Response {
                l.calls += @intFromBool(l.late);
                return null;
            }
        };
        var asked: Late = .{ .late = late };
        const body = if (quantifier == .none) "b" else "a";
        const clauses = [_]Clause{onAmqp(quantifier, 0, body)};
        var held: [1]Record = undefined;
        const got = if (all)
            f.run.awaitAll("s", &clauses, null, Each{ .clauses = &clauses }, &.{id}, &asked, &held)
        else if (f.run.awaitRecords("s", "amqp", quantifier, 0, null, Is{ .body = body }, &.{id}, &asked)) |_| {} else |err| err;
        try testing.expectError(error.SpecFailed, got);
        try f.expectFailure(if (quantifier == .none) .@"await-violation" else .@"await-timeout", "");
        const text = f.run.failure.?.text;
        try testing.expectEqual(!late, std.mem.find(u8, text, "with no handler") != null);
        try testing.expectEqual(!late and quantifier == .some, std.mem.find(u8, text, "comes after this form") != null);
        try testing.expectEqual(0, asked.calls);
    };
}

test "an await-all that settles waits for it, and a shorter timeout shortens it" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try f.publish("a");
    try f.publish("b");
    var start = nowMs(testing.io);
    try f.waitAll(&.{ onAmqp(.some, 0, "a"), onAmqp(.none, 0, "x") }, null);
    try testing.expect(nowMs(testing.io) - start >= 40);
    try testing.expectEqual(2, f.run.window);
    f.run.quiet_ms = 20_000;
    try f.publish("a");
    start = nowMs(testing.io);
    try f.waitAll(&.{ onAmqp(.exactly_once, 0, "a"), onAmqp(.none, 0, "x") }, 30);
    const took = nowMs(testing.io) - start;
    try testing.expect(took >= 30 and took < 10_000);
}

test "a match a clause of an await-all may not have is a violation that names the clause" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try f.publish("b");
    // Before the other clause holds.
    try testing.expectError(error.SpecFailed, f.waitAll(&.{ onAmqp(.some, 0, "a"), onAmqp(.none, 0, "b") }, null));
    try testing.expectEqual(.@"await-violation", f.run.failure.?.kind);
    try testing.expectEqualStrings(
        \\  b: 1 records match, and 0 may:
        \\    amqp publish b
        \\
    , f.run.failure.?.text);
    f.run.failure = null;
    try f.publish("b");
    try testing.expectError(error.SpecFailed, f.waitAll(&.{ onAmqp(.some, 0, "b"), onAmqp(.exactly_once, 0, "b") }, null));
    try f.expectFailure(.@"await-violation", "  b: 2 records match, and 1 may:\n");
}

test "a timed out await-all lists each clause, met or not, with its records" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    for ([_][]const u8{ "b", "b", "bad" }) |body| try f.publish(body);
    try testing.expectError(error.SpecFailed, f.waitAll(&.{ onAmqp(.some, 0, "b"), onAmqp(.exactly_once, 0, "a"), onAmqp(.none, 0, "x") }, null));
    try testing.expectEqual(.@"await-timeout", f.run.failure.?.kind);
    try testing.expectEqualStrings(
        \\  after 120 ms 2 of 3 clauses are met
        \\  met: b: 2 of at least 1 records match on amqp
        \\    amqp publish b
        \\    amqp publish b
        \\  1 record on amqp did not decode as order:
        \\    amqp publish bad
        \\      missing-slot at $.qty
        \\  0 other records on amqp in the window
        \\  unmet: a: 0 of 1 records match on amqp
        \\  1 record on amqp did not decode as order:
        \\    amqp publish bad
        \\      missing-slot at $.qty
        \\  2 other records on amqp in the window:
        \\    amqp publish b
        \\    amqp publish b
        \\  met: x: 0 of 0 records match on amqp
        \\  1 record on amqp did not decode as order:
        \\    amqp publish bad
        \\      missing-slot at $.qty
        \\  2 other records on amqp in the window:
        \\    amqp publish b
        \\    amqp publish b
        \\
    , f.run.failure.?.text);
}

test "a timed out await-all does not count what came after its timeout" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const now = nowMs(testing.io);
    try f.publish("b");
    try f.publishAt("a", now, 20_000, 0);
    try testing.expectError(error.SpecFailed, f.waitAll(&.{onAmqp(.some, 0, "a")}, null));
    try testing.expectEqualStrings(
        \\  after 120 ms 0 of 1 clauses are met
        \\  unmet: a: 0 of 1 records match on amqp
        \\  1 other records on amqp in the window:
        \\    amqp publish b
        \\
    , f.run.failure.?.text);
}

test "a timed out await does not count what came after its timeout" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const now = nowMs(testing.io);
    try f.publish("b");
    try f.putAt(now + 20_000, .amqp, "publish", "a", null);
    try testing.expectError(error.SpecFailed, f.wait(.some, 0, "a"));
    try testing.expectEqualStrings(
        \\  after 120 ms 0 of 1 records match on amqp
        \\  1 other records on amqp in the window:
        \\    amqp publish b
        \\
    , f.run.failure.?.text);
}

test "an await-all whose window does not settle in time says so" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    f.run.quiet_ms = 10_000;
    f.run.timeout_ms = 20_000;
    const now = nowMs(testing.io);
    for ([_]i64{ 0, 8_000, 16_000, 24_000 }) |after_ms| try f.publishAt("b", now, after_ms, 0);
    try testing.expectError(error.SpecFailed, f.waitAll(&.{onAmqp(.none, 0, "a")}, null));
    try f.expectFailure(.@"await-timeout", "after 20000 ms 1 of 1 clauses are met, but more records kept coming: the window did not settle\n  met: a: 0 of 0 records match on amqp\n");
}

test "a record that does not decode counts toward no quantifier" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    // `none` and `exactly-once` hold with one beside them.
    try f.publish("bad");
    _ = try f.wait(.none, 0, "bad");
    try f.publish("bad");
    try f.publish("a");
    try f.publish("bad");
    _ = try f.wait(.exactly_once, 0, "a");
    // `(count 2)` and `some` do not.
    try f.publish("a");
    try f.publish("bad");
    try testing.expectError(error.SpecFailed, f.wait(.count, 2, "a"));
    try f.expectFailure(.@"await-timeout", "1 of 2 records match");
    f.run.failure = null;
    try testing.expectError(error.SpecFailed, f.wait(.some, 0, "bad"));
    try f.expectFailure(.@"await-timeout", "0 of 1 records match");
}

test "a timed out await lists the records it could not decode apart from the other ones" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try f.publish("b");
    try f.publish("bad");
    try testing.expectError(error.SpecFailed, f.wait(.some, 0, "a"));
    try testing.expectEqualStrings(
        \\  after 120 ms 0 of 1 records match on amqp
        \\  1 record on amqp did not decode as order:
        \\    amqp publish bad
        \\      missing-slot at $.qty
        \\  1 other records on amqp in the window:
        \\    amqp publish b
        \\
    , f.run.failure.?.text);
}

test "once the spec has a trace, await and closed see its records and the uncorrelated; AMQP's own calls never" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const other: CorrelationID = .newRoot(testing.io, 0, 1);
    try f.put(.amqp, "publish", "startup", other);
    _ = try f.wait(.some, 0, "startup"); // no trace yet: all is the spec's
    const root = try f.run.proc.newRoot("a-spec");
    try f.put(.amqp, "open_channel", "", root);
    try f.put(.amqp, "publish", "other", other);
    try f.put(.amqp, "publish", "own", root.hop(testing.io, 2));
    try f.publish("loose");
    _ = try f.wait(.some, 0, "own");
    _ = try f.wait(.some, 0, "loose");
    try f.run.closed("the closed", "amqp");
    try f.run.end(&.{}, None{});
    try f.run.checkClosed();

    try f.put(.amqp, "publish", "left", root);
    try f.run.end(&.{}, None{});
    try testing.expectError(error.SpecFailed, f.run.checkClosed());
    try f.expectFailure(.@"closed-violation", "1 records on amqp were matched by no on and no await:\n    amqp publish left");
    try testing.expectEqualStrings("the closed", f.run.failure.?.site);
}

test "handlers: the first installed that takes a request answers it, in sequence; one no handler takes is reported" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const Log = struct {
        calls: std.ArrayList([2]u32) = .empty,
        fn call(l: *@This(), id: u32, n: u32, r: Record) error{OutOfMemory}!?Response {
            if (id == 0 and !std.mem.eql(u8, r.r.body, "zero")) return null;
            if (std.mem.eql(u8, r.r.body, "nobody")) return null;
            try l.calls.append(testing.allocator, .{ id, n });
            return .{ .status = 200, .headers = &.{}, .body = "" };
        }
    };
    var log: Log = .{};
    defer log.calls.deinit(testing.allocator);

    const pipe = try core.test_client.testPipe();
    defer for (pipe) |end| end.close(testing.io);
    var channel: process.Channel = .{
        .spec = f.run.channels[1],
        .input = pipe[0],
        .output = pipe[1],
        .sut_input = undefined,
        .sut_output = undefined,
        .out = .{ .upstream = undefined },
        .arena = undefined,
    };
    try channel.out.upstream.init(testing.io, testing.allocator, pipe[1], .http_client);
    defer channel.out.upstream.deinit();
    var channels = [_]*process.Channel{&channel};
    f.run.proc.channels = &channels;
    defer f.run.proc.channels = &.{};

    const id: CorrelationID = .newRoot(testing.io, 0, 1);
    try f.put(.http_client, "request", "before", id); // buffered, and in the first window
    const a = try f.run.install("s", "http-client", "respond");
    const b = try f.run.install("s", "http-client", "respond");
    try f.put(.http_client, "request", "zero", id);
    try f.put(.http_client, "request", "one", id);
    try f.put(.http_client, "request", "nobody", id);
    try f.publish("x");
    _ = try f.run.awaitRecords("s", "amqp", .some, 0, null, Is{ .body = "x" }, &.{ a, b }, &log);
    try testing.expectEqualSlices([2]u32, &.{ .{ 1, 0 }, .{ 0, 0 }, .{ 1, 1 } }, log.calls.items);

    // An await-all runs them too, for a request a clause of it waits for.
    try f.put(.http_client, "request", "two", id);
    try f.publish("z");
    const clauses = [_]Clause{ onAmqp(.some, 0, "z"), .{ .text = "two", .channel = "http-client", .quantifier = .some, .n = 0 } };
    var held: [2]Record = undefined;
    try f.run.awaitAll("s", &clauses, null, Each{ .clauses = &clauses }, &.{ a, b }, &log, &held);
    try testing.expectEqualStrings("two", held[1].r.body);
    try testing.expectEqualSlices([2]u32, &.{.{ 1, 2 }}, log.calls.items[3..]);

    try testing.expectError(error.SpecFailed, f.run.awaitRecords("s", "amqp", .some, 0, 30, Is{ .body = "y" }, &.{ a, b }, &log));
    try f.expectFailure(.@"await-timeout", "http-client request nobody waited");
}

test "an on reaches the record the await before it matched, and none before that" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try f.publish("a");
    try f.publish("b");
    _ = try f.wait(.some, 0, "b");
    const id = try f.run.install("s", "http-client", "respond");
    try testing.expectEqual(1, f.run.handlers.items[id].from);
}

test "a form after a failure fails with it, and the first is the one reported" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try testing.expectError(error.SpecFailed, f.run.install("specs/x.dfl:1: (on nope)", "nope", "respond"));
    try testing.expectError(error.SpecFailed, f.wait(.some, 0, "a"));
    try testing.expectEqual(harness_error, f.run.failure.?.kind);
    try testing.expectEqualStrings("specs/x.dfl:1: (on nope)", f.run.failure.?.site);
    try testing.expectEqualStrings("  the suite has no channel nope\n", f.run.failure.?.text);
}

test "a failure in a `use` is a precondition that names the outermost used spec, those it is in and what failed" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try testing.expectEqual(0, try f.run.use("specs/x.dfl:9: (use a)\n3", "a", 1));
    try testing.expectEqual(1, try f.run.use("specs/x.dfl:5: (use b)\n3", "b", 2));
    f.run.used(1);
    try testing.expectEqual(1, try f.run.use("specs/x.dfl:6: (use c)\n3", "c", 2));
    try testing.expectError(error.SpecFailed, f.run.checkFailed(null, "specs/x.dfl:1: (check #f)", "#f", &.{}, &.{}));
    try f.expectFailure(.precondition, "  precondition failed: `a` (in `c`): check\n  used at specs/x.dfl:9: (use a)\n  #f\n");
    try testing.expectEqualStrings("specs/x.dfl:1: (check #f)", f.run.failure.?.site);
    try testing.expectEqualStrings("check\nspecs/x.dfl:9: (use a)\n3\nspecs/x.dfl:6: (use c)\n3", f.run.failure.?.within);
}

test "a failure once a `use` has ended is no precondition" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    f.run.used(try f.run.use("s", "a", 1));
    try testing.expectError(error.SpecFailed, f.run.checkFailed(null, "s", "#f", &.{}, &.{}));
    try f.expectFailure(.check, "  #f\n");
}

/// Checks which handlers are in force in a body whose own are `own`, as what
/// `functions` has at the number of each.
fn expectInForce(run: *Run, want: []const u32, own: []const u32, functions: []const *const u8) !void {
    const of_own = try testing.allocator.alloc(*const u8, own.len);
    defer testing.allocator.free(of_own);
    for (of_own, own) |*to, id| to.* = functions[id];
    const ids = try run.inForce(own);
    try testing.expectEqualSlices(u32, want, ids);
    const got = try run.functionsOf(ids, own, @as([]const *const u8, of_own));
    for (ids, got) |id, function| try testing.expectEqual(functions[id], function);
}

fn installSome(run: *Run, n: usize) !void {
    for (0..n) |_| try run.handlers.append(testing.allocator, .{ .site = "s", .channel = "http-client", .from = 0 });
}

test "a `use` hands on what is installed at the top of the used spec, to the end of the caller's body" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const all: []const *const u8 = &.{ &@as(u8, 0), &@as(u8, 1), &@as(u8, 2), &@as(u8, 3), &@as(u8, 4), &@as(u8, 5) };
    // Handler 0 is the caller's, 1 of a form in it, which the `use` is in.
    try installSome(&f.run, 2);
    try expectInForce(&f.run, &.{0}, &.{0}, all);
    const outer = try f.run.use("s", "a", 1);
    // The used spec installs 2, uses one that installs 3, and installs 4 in a
    // form of its own and 5 at its top.
    try installSome(&f.run, 1);
    const inner = try f.run.use("s", "b", 2);
    try installSome(&f.run, 1);
    f.run.handlers.items[3].used = 7;
    f.run.leave(&.{ 0, 1, 2, 3 }, all[0..4], 3);
    f.run.used(inner);
    try installSome(&f.run, 1);
    try expectInForce(&f.run, &.{ 0, 1, 2, 3, 4 }, &.{ 0, 1, 2, 4 }, all);
    try installSome(&f.run, 1);
    f.run.leave(&.{ 0, 1, 2, 5 }, @as([]const *const u8, &.{ all[0], all[1], all[2], all[5] }), 2);
    f.run.used(outer);

    // In the form of 1, after it, and in the end.
    try expectInForce(&f.run, &.{ 0, 1, 2, 3, 5 }, &.{ 0, 1 }, all);
    try expectInForce(&f.run, &.{ 0, 2, 3, 5 }, &.{0}, all);
    try expectInForce(&f.run, &.{ 2, 3, 5 }, &.{}, all);
    try testing.expectEqual(7, f.run.handlers.items[3].used);
}

test "what a `use` hands to a spec that is called as a function ends with that" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const all: []const *const u8 = &.{ &@as(u8, 0), &@as(u8, 1), &@as(u8, 2) };
    // The caller uses one that installs 0, and calls one that installs 1 and
    // uses one that installs 2.
    const outer = try f.run.use("s", "a", 1);
    try installSome(&f.run, 1);
    f.run.leave(&.{0}, all[0..1], 2);
    f.run.used(outer);
    try installSome(&f.run, 1);
    const inner = try f.run.use("s", "b", 2);
    try installSome(&f.run, 1);
    f.run.leave(&.{ 1, 2 }, all[1..3], 3);
    f.run.used(inner);
    try expectInForce(&f.run, &.{ 0, 1, 2 }, &.{1}, all);
    f.run.leave(&.{1}, all[1..2], 2);
    try expectInForce(&f.run, &.{0}, &.{}, all);
}

test "a form that times out names the later `on`s of the channels a request waits on" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    f.run.later = "idp x.dfl:3\nhttp-client x.dfl:4\n";
    // No request waits: nothing to name.
    try testing.expectError(error.SpecFailed, f.wait(.some, 0, "y"));
    try testing.expect(std.mem.find(u8, f.run.failure.?.text, "comes after") == null);
    f.run.failure = null;
    try f.put(.http_client, "request", "r", .newRoot(testing.io, 0, 1));
    const line = "  an `on` for http-client comes after this form, at x.dfl:4\n";
    for ([_]?[]const Clause{ null, &.{onAmqp(.some, 0, "y")} }) |clauses| {
        const got = if (clauses) |c| f.waitAll(c, null) else if (f.wait(.some, 0, "y")) |_| {} else |err| err;
        try testing.expectError(error.SpecFailed, got);
        try f.expectFailure(.@"await-timeout", "with no handler\n" ++ line);
        // Not that of a channel nothing waits on.
        try testing.expect(std.mem.find(u8, f.run.failure.?.text, "for idp") == null);
        f.run.failure = null;
    }
    // A violation is no timeout.
    try f.publish("y");
    try testing.expectError(error.SpecFailed, f.wait(.none, 0, "y"));
    try testing.expectEqual(.@"await-violation", f.run.failure.?.kind);
    try testing.expect(std.mem.find(u8, f.run.failure.?.text, "comes after") == null);
}

test "a form a spec gets wrong at run time is a harness error, in a `use` and in an invariant too" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    f.run.channels = &.{
        .{ .name = "amqp", .driver = .amqp, .mount = "amqp" },
        .{ .name = "public", .driver = .http, .mount = "public" },
    };
    const none = "  the suite has no channel nope\n";
    const get: Run.Message = .{ .kind = .http_request, .method = "GET", .target = "/", .headers = &.{}, .body = null };
    var bad_method = get;
    bad_method.method = "FETCH";
    var bad_target = get;
    bad_target.target = "orders";
    for ([_][]const u8{ "", "use", "invariant" }) |in| {
        for (0..10) |form| {
            f.run.failure = null;
            const outer: ?u32 = if (std.mem.eql(u8, in, "use")) try f.run.use("u", "a-used-spec", 1) else null;
            defer if (outer) |n| f.run.used(n);
            if (std.mem.eql(u8, in, "invariant")) try testing.expect(try f.run.judge(.{ .name = "i", .doc = "I.", .site = "x.dfl:1" }));
            defer if (f.run.invariant != null) f.run.judged(true);
            var held: [1]Record = undefined;
            const got: anyerror!void, const says: []const u8 = switch (form) {
                0 => .{ if (f.run.install("s", "nope", "respond")) |_| {} else |err| err, none },
                1 => .{ if (f.run.send("s", "nope", get, &.{}, None{})) |_| {} else |err| err, none },
                2 => .{ if (f.run.awaitRecords("s", "nope", .some, 0, null, Any{}, &.{}, None{})) |_| {} else |err| err, none },
                3 => .{ f.run.awaitAll("s", &.{.{ .text = "a", .channel = "nope", .quantifier = .some, .n = 0 }}, null, Each{ .clauses = &.{} }, &.{}, None{}, &held), none },
                4 => .{ f.run.closed("s", "nope"), none },
                5 => .{ if (f.run.matching(f.arena.allocator(), "s", "nope", .some, 0, Any{})) |_| {} else |err| err, none },
                6 => .{ if (f.run.install("s", "amqp", "respond")) |_| {} else |err| err, "  channel amqp is amqp, which takes no `respond`\n" },
                7 => .{ if (f.run.send("s", "amqp", get, &.{}, None{})) |_| {} else |err| err, "  channel amqp is amqp, which takes no such message\n" },
                // Nothing of these reaches the SUT.
                8 => .{ if (f.run.send("s", "public", bad_method, &.{}, None{})) |_| {} else |err| err, "  the request cannot be sent: UnknownMethod\n" },
                9 => .{ if (f.run.send("s", "public", bad_target, &.{}, None{})) |_| {} else |err| err, "  the request cannot be sent: " },
                else => unreachable,
            };
            try testing.expectError(error.SpecFailed, got);
            const failure = f.run.failure.?;
            try testing.expectEqual(harness_error, failure.kind);
            try testing.expect(!isVerdict(failure.kind));
            try testing.expectStringStartsWith(failure.text, says);
            try testing.expectEqualStrings("", failure.invariant);
            try testing.expectEqualStrings("", failure.within);
        }
    }
}

test "a request that a contract has no answer for ends the run at its `on`, in whatever form it is handled, and the SUT has none" {
    const verdicts = [_]@FieldType(Breach, "verdict"){
        null,
        .{ .matches = false, .expected = "price", .undecodable = null },
        .{ .matches = false, .expected = "price", .undecodable = .{ .kind = .missing_slot, .path = "price" } },
    };
    const Breaks = struct {
        breach: Breach,
        fn call(b: @This(), _: u32, _: u32, _: Record) error{}!?Response {
            return .{ .status = 200, .headers = &.{}, .body = "{}", .breach = b.breach };
        }
    };
    for (verdicts, [_][]const u8{ "  seed 0\n", "  it is\n    200 {}\n", "  it is\n    200 {}\n      it did not decode as price: " }) |verdict, ends| {
        for (0..3) |form| {
            var f: Fixture = undefined;
            f.init();
            defer f.deinit();
            const on = try f.run.install("x.dfl:3: (on http-client (contract c))", "http-client", "respond");
            try f.put(.http_client, "request", "r", .newRoot(testing.io, 0, 1));
            const breaks: Breaks = .{ .breach = .{ .contract = "c", .response = "(response http (http:status 200) price)", .why = "why", .verdict = verdict } };
            const got: anyerror!void = switch (form) {
                0 => if (f.run.awaitRecords("s", "amqp", .some, 0, null, Any{}, &.{on}, breaks)) |_| {} else |err| err,
                1 => if (f.run.awaitRecords("s", "amqp", .none, 0, null, Any{}, &.{on}, breaks)) |_| {} else |err| err,
                else => f.run.end(&.{on}, breaks),
            };
            if (form < 2) try testing.expectError(error.SpecFailed, got);
            const failure = f.run.failure.?;
            try testing.expectEqual(harness_error, failure.kind);
            try testing.expectEqualStrings("x.dfl:3: (on http-client (contract c))", failure.site);
            try testing.expectStringStartsWith(failure.text, "  no answer by the contract `c`: why:\n    (response http (http:status 200) price)\n");
            try testing.expect(std.mem.find(u8, failure.text, ends) != null);
        }
    }
}

/// A channel of `f` between the harness and a SUT whose part the test takes.
/// The harness's recording has begun.
const Wire = struct {
    ch: process.Channel,

    fn init(w: *Wire, f: *Fixture, driver: records.Driver) !void {
        const to_sut = try core.test_client.testPipe();
        const from_sut = try core.test_client.testPipe();
        w.ch = .{
            .spec = .{ .name = driver.wireName(), .driver = driver, .mount = driver.wireName() },
            .input = from_sut[0],
            .output = to_sut[1],
            .sut_input = to_sut[0],
            .sut_output = from_sut[1],
            .arena = .init(testing.allocator),
        };
        switch (driver) {
            .http_client => {
                w.ch.out = .{ .upstream = undefined };
                try w.ch.out.upstream.init(testing.io, testing.allocator, w.ch.output, driver);
            },
            .amqp => {
                w.ch.out = .{ .broker = undefined };
                try w.ch.out.broker.init(testing.io, testing.allocator, w.ch.output, driver);
            },
            .control => {
                w.ch.out = .{ .control = undefined };
                try w.ch.out.control.init(testing.io, testing.allocator, w.ch.output, driver);
            },
            .http, .cron => unreachable,
        }
        const channels = try f.arena.allocator().alloc(*process.Channel, 1);
        channels[0] = &w.ch;
        f.run.proc.channels = channels;
    }

    /// The SUT's ends are the test's to close. `Process.deinit` frees `arena`.
    fn deinit(w: *Wire) void {
        switch (w.ch.out) {
            .none => {},
            inline else => |*out| out.deinit(),
        }
        w.ch.input.close(testing.io);
        w.ch.output.close(testing.io);
    }

    /// Writes the start of the SUT's recording, then `bytes`, and ends it.
    fn sutWrites(w: *Wire, header: []const u8, bytes: []const u8) !void {
        defer w.ch.sut_output.close(testing.io);
        try w.ch.sut_output.writeStreamingAll(testing.io, header);
        try w.ch.sut_output.writeStreamingAll(testing.io, bytes);
    }
};

/// The start of a recording of `driver`.
fn recordingHeader(arena: std.mem.Allocator, driver: []const u8) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    var rec = try core.recorder.Recorder(enum(u16) { unknown }).init(testing.io, arena, &aw.writer, driver);
    defer rec.deinit();
    return aw.written();
}

test "a record cut short, or none of the channel's, is the SUT's fault while it runs, and a crash once it has exited" {
    for ([_]struct { driver: []const u8, of_header: usize = 1000, bytes: []const u8 = "", says: ?[]const u8 }{
        // A length that promises more than follows, and one cut itself.
        .{ .driver = "amqp", .bytes = "\x40\x00\x00\x00short", .says = "  channel amqp: what the SUT wrote cannot be read: TruncatedRecording\n" },
        .{ .driver = "amqp", .bytes = "\x40\x00", .says = "  channel amqp: what the SUT wrote cannot be read: TruncatedRecording\n" },
        .{ .driver = "amqp", .of_header = 5, .says = "  channel amqp: what the SUT wrote cannot be read: TruncatedRecording\n" },
        .{ .driver = "cron", .says = "  channel amqp: what the SUT wrote cannot be read: UnexpectedDriver\n" },
        // Negative: one that ends between two records, or was never begun.
        .{ .driver = "amqp", .says = null },
        .{ .driver = "amqp", .of_header = 0, .says = null },
    }) |case| for ([_]bool{ false, true }) |exited| {
        var f: Fixture = undefined;
        f.init();
        defer f.deinit();
        var w: Wire = undefined;
        try w.init(&f, .amqp);
        defer w.deinit();
        defer w.ch.sut_input.close(testing.io);
        const header = try recordingHeader(f.arena.allocator(), case.driver);
        try w.sutWrites(header[0..@min(case.of_header, header.len)], case.bytes);
        f.run.proc.readChannel(&w.ch);
        if (exited) {
            f.run.proc.inbox.exited = true;
            f.run.proc.term = .{ .exited = 1 };
        }
        try testing.expectError(error.SpecFailed, f.wait(.some, 0, "a"));
        if (exited)
            try f.expectFailure(.crash, "  the SUT ended while this form ran: exit status 1\n")
        else if (case.says) |says|
            try f.expectFailure(.transport, says)
        else
            try f.expectFailure(.@"await-timeout", "0 of 1 records match");
    };
}

test "the end of the standard error in a crash has no value, also one that ends with it" {
    for ([_]struct { value: []const u8 = "", stderr: []const u8, says: []const u8 }{
        .{ .value = "t0k.en\r\n", .stderr = "no price for t0k.en\r\n", .says = "no price for <redacted rt>\n" },
        .{ .value = "t0k.en\n\n", .stderr = "no price for\nt0k.en\n\n\r\n", .says = "no price for\n<redacted rt>\n" },
        // Without the value, and without any.
        .{ .value = "t0k.en\r\n", .stderr = "no price for t0k.em\r\n\r\n", .says = "no price for t0k.em\n" },
        .{ .stderr = "no price for t0k.en\r\n", .says = "no price for t0k.en\n" },
    }) |case| {
        defer redact.forget();
        try redact.add("rt", case.value);
        var f: Fixture = undefined;
        f.init();
        defer f.deinit();
        try f.run.proc.inbox.stderr.appendSlice(testing.allocator, case.stderr);
        f.run.proc.inbox.exited = true;
        f.run.proc.term = .{ .exited = 1 };
        try testing.expectError(error.SpecFailed, f.wait(.some, 0, "a"));
        try testing.expectEqual(.crash, f.run.failure.?.kind);
        const start = "  the end of its standard error:\n";
        const text = f.run.failure.?.text;
        try testing.expectEqualStrings(case.says, text[std.mem.find(u8, text, start).? + start.len ..]);
    }
}

/// Answers every request.
const Always = struct {
    fn call(_: Always, _: u32, _: u32, _: Record) error{}!?Response {
        return .{ .status = 200, .headers = &.{}, .body = "{}" };
    }
};

test "an answer or a tick the SUT does not take is its fault while it runs, and a crash once it has exited" {
    const id: CorrelationID = .newSyntheticRoot(testing.io, 0, 1);
    for ([_]bool{ false, true }) |exited| for ([_]records.Driver{ .http_client, .control }) |driver| {
        var f: Fixture = undefined;
        f.init();
        defer f.deinit();
        f.run.channels = &.{ .{ .name = "http-client", .driver = .http_client, .mount = "upstream" }, .{ .name = "cron", .driver = .cron, .mount = "cron" }, .{ .name = "amqp", .driver = .amqp, .mount = "amqp" } };
        var w: Wire = undefined;
        try w.init(&f, driver);
        defer w.deinit();
        w.ch.sut_input.close(testing.io);
        defer w.ch.sut_output.close(testing.io);
        const Exit = struct {
            /// The exit is seen after the write failed.
            fn soon(run: *Run) void {
                testing.io.sleep(.fromMilliseconds(100), .awake) catch {};
                run.proc.inbox.mutex.lockUncancelable(testing.io);
                defer run.proc.inbox.mutex.unlock(testing.io);
                run.proc.inbox.exited = true;
                run.proc.inbox.version += 1;
                run.proc.inbox.changed.broadcast(testing.io);
            }
        };
        f.run.proc.term = .{ .exited = 1 };
        var exit: ?std.Io.Future(void) = if (exited) try testing.io.concurrent(Exit.soon, .{&f.run}) else null;
        defer if (exit) |*task| task.await(testing.io);
        if (driver == .http_client) {
            try f.put(.http_client, "request", "", id);
            const handler = try f.run.install("s", "http-client", "respond");
            try testing.expectError(error.SpecFailed, f.run.awaitRecords("s", "amqp", .some, 0, null, Any{}, &.{handler}, Always{}));
        } else {
            const tick: Run.Message = .{ .kind = .cron_tick, .method = "", .target = "beat", .headers = &.{}, .body = null };
            try testing.expectError(error.SpecFailed, f.run.send("s", "cron", tick, &.{}, None{}));
        }
        if (exited)
            try f.expectFailure(.crash, "  the SUT ended while this form ran: exit status 1\n")
        else
            try f.expectFailure(.transport, if (driver == .http_client) "  http-client request cannot be answered: WriteFailed\n" else "  the tick cannot be injected: WriteFailed\n");
    };
}

/// Passes on every request but that whose body is `mocked`.
const PassesOn = struct {
    mocked: []const u8 = "-",
    delay: u64 = 0,
    fn call(p: PassesOn, _: u32, _: u32, r: Record) error{}!?Response {
        return .{ .status = 200, .headers = &.{}, .body = "mock", .passthrough = !std.mem.eql(u8, r.r.body, p.mocked), .delay = p.delay };
    }
};

/// Matches a request by the status its upstream responded with.
const Responded = struct {
    status: u16,
    fn call(p: Responded, r: Record) error{}!Verdict {
        const response = r.r.response orelse return error_no_response;
        return if (response.status == p.status) .match else .other;
    }
    const error_no_response: Verdict = .{ .undecodable = .{ .expected = "response", .kind = "none", .path = "$" } };
};

/// A run whose http-client channel has the upstream `up`.
const Passing = struct {
    f: Fixture,
    w: Wire,
    up: forward.TestUpstream,
    channels: [2]process.ChannelSpec,
    handler: u32,

    fn init(p: *Passing, answer: []const u8) !void {
        p.f.init();
        try p.w.init(&p.f, .http_client);
        const origin = try p.up.start(answer);
        p.channels = .{
            .{ .name = "http-client", .driver = .http_client, .mount = "upstream", .upstream = origin },
            .{ .name = "amqp", .driver = .amqp, .mount = "amqp" },
        };
        p.f.run.channels = &p.channels;
        p.f.run.timeout_ms = 5000;
        p.handler = try p.f.run.install("s", "http-client", "passthrough");
    }

    fn deinit(p: *Passing) void {
        p.f.run.proc.inbox.exited = false;
        p.up.stop();
        p.w.ch.sut_input.close(testing.io);
        p.w.ch.sut_output.close(testing.io);
        p.w.deinit();
        p.f.deinit();
    }

    fn request(p: *Passing, body: []const u8) !void {
        try p.f.put(.http_client, "request", body, .newSyntheticRoot(testing.io, 0, 1));
        const seen = p.f.run.proc.inbox.arrivals.items;
        seen[seen.len - 1].record.fields = &.{ .{ .name = "method", .value = "POST" }, .{ .name = "url", .value = "http://idp.test/token?a=1" } };
    }

    fn wait(p: *Passing, quantifier: Quantifier, status: u16, timeout: ?u64) !Record {
        return p.f.run.awaitRecords("s", "http-client", quantifier, 0, timeout, Responded{ .status = status }, &.{p.handler}, PassesOn{ .mocked = "mocked" });
    }
};

/// Sets `event` after `ms`.
fn setAfter(event: *std.Io.Event, ms: i64) void {
    testing.io.sleep(.fromMilliseconds(ms), .awake) catch {};
    event.set(testing.io);
}

/// Passes on every request, as `:capture "idp/token"` with `redact`.
const Captures = struct {
    redact: ?[]const []const u8 = null,
    fn call(p: Captures, _: u32, _: u32, _: Record) error{}!?Response {
        return .{ .status = 0, .headers = &.{}, .body = "", .passthrough = true, .capture = "idp/token", .redacts = p.redact != null, .redact = p.redact orelse &.{} };
    }
};

test "a refused capture is a harness error, whatever became of the run, and the SUT has its response" {
    defer capturing.forget();
    const answer = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 27\r\n\r\n{\"access_token\":\"hunter22\"}";
    const refused = "  the exchange 'idp/token' is not captured: its request carries a credential, the field refresh_token of its body, and the `passthrough` has no `:redact`\n";
    for ([_]struct { asked: bool = true, redact: ?[]const []const u8 = null, fails: bool = false, text: ?[]const u8 }{
        .{ .text = refused },
        .{ .fails = true, .text = refused ++ "  the spec failed too: check, at x.dfl:9\n" },
        .{ .redact = &.{"access_token"}, .text = null },
        .{ .redact = &.{"access_token"}, .fails = true, .text = "  of the token hunter22\n" },
        // Without `--capture` there is none.
        .{ .asked = false, .text = null },
    }) |case| {
        capturing.forget();
        capturing.asked = case.asked;
        var p: Passing = undefined;
        try p.init(answer);
        defer p.deinit();
        p.up.release.set(testing.io);
        // The spec has the token too.
        const site = "x.dfl:3: (on http-client (= (body raw) \"a: (hunter22\") (passthrough))\n3 form%1";
        p.f.run.inputs = "    token = \"hunter22\"\n";
        p.handler = try p.f.run.install(site, "http-client", "passthrough");
        try p.request("refresh_token=hunter22");
        const r = try p.f.run.awaitRecords("s", "http-client", .some, 0, null, Responded{ .status = 200 }, &.{p.handler}, Captures{ .redact = case.redact });
        try testing.expectEqualStrings("{\"access_token\":\"hunter22\"}", r.r.response.?.body);
        if (case.fails) p.f.run.fail(.check, "x.dfl:9: (check (= token \"hunter22\"))\n1", "  of the token hunter22\n", .{}) catch {};
        try p.f.run.capture();
        try testing.expectEqual(case.asked and case.redact != null, capturing.isKept("idp/token"));
        if (case.text) |text| {
            try testing.expectEqualStrings(text, p.f.run.failure.?.text);
            const is_refused = case.redact == null;
            try testing.expectEqual(if (is_refused) harness_error else .check, p.f.run.failure.?.kind);
            if (is_refused) try testing.expectEqualStrings("x.dfl:3", p.f.run.failure.?.site);
            try testing.expectEqualStrings(if (is_refused) "" else "    token = \"hunter22\"\n", p.f.run.inputs);
        } else try testing.expect(p.f.run.failure == null);
    }
}

test "the place of a site has nothing of its form" {
    for ([_][2][]const u8{
        .{ "x.dfl:9: (check (= a \": (b\"))\n1", "x.dfl:9" },
        .{ "C:/a (b)/x.dfl:9: (check #t)", "C:/a (b)/x.dfl:9" },
        .{ "the body of the spec\n7ff6", "the body of the spec" },
        .{ "(on idp (= a \"x:1: (b\") (passthrough))", "an unknown place" },
        .{ "", "" },
    }) |case| try testing.expectEqualStrings(case[1], placeOf(case[0]));
}

test "a request is passed on, and an await sees it with the upstream's response, which the SUT has by then" {
    try passesOn("");
    // The one reply is the final response.
    try passesOn("HTTP/1.1 103 Early Hints\r\nX-A: hint\r\n\r\n");
}

fn passesOn(comptime interim: []const u8) !void {
    var p: Passing = undefined;
    try p.init(interim ++ "HTTP/1.1 503 Busy\r\nX-A: 1\r\nContent-Length: 4\r\n\r\nbusy");
    defer p.deinit();
    try p.request("grant");
    var releasing = try testing.io.concurrent(setAfter, .{ &p.up.release, 200 });
    defer releasing.await(testing.io);
    // It settles 40 ms after the response, and not before it.
    const r = try p.wait(.exactly_once, 503, null);
    try testing.expectEqualStrings("grant", r.r.body);
    try testing.expectEqualStrings("busy", r.r.response.?.body);
    try testing.expectEqualStrings("1", r.r.response.?.header("x-a").?);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stream: core.test_client.FrameStream = undefined;
    stream.init(testing.io, p.w.ch.sut_input);
    try stream.header("http-client");
    const answer = (try stream.next(arena)).?;
    for ([_][]const u8{ "X-A", "busy" }) |text| try testing.expect(std.mem.find(u8, answer, text) != null);
    for ([_][]const u8{ "hint", "HTTP/1.1" }) |text| try testing.expectEqual(null, std.mem.find(u8, answer, text));
    try testing.expect(std.mem.find(u8, answer, &.{ 503 & 0xff, 503 >> 8 }) != null);
}

/// What the SUT reads of its two answers, and when.
const Answers = struct {
    at_ms: [2]i64 = undefined,
    frames: [2][]const u8 = undefined,

    fn read(a: *Answers, arena: std.mem.Allocator, input: std.Io.File) !void {
        var stream: core.test_client.FrameStream = undefined;
        stream.init(testing.io, input);
        try stream.header("http-client");
        for (&a.at_ms, &a.frames) |*at, *frame| {
            frame.* = (try stream.next(arena)).?;
            at.* = nowMs(testing.io);
        }
    }
};

test "a delayed response reaches the SUT that long after the upstream's, and another request is answered at once" {
    var p: Passing = undefined;
    try p.init("HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nreal");
    defer p.deinit();
    try p.request("slow");
    try p.request("mocked");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var answers: Answers = .{};
    var reading = try testing.io.concurrent(Answers.read, .{ &answers, arena_state.allocator(), p.w.ch.sut_input });
    const start = nowMs(testing.io);
    p.up.release.set(testing.io);
    // The `await` holds for the delayed request, once that has its response.
    const r = try p.f.run.awaitRecords("s", "http-client", .some, 0, null, Responded{ .status = 200 }, &.{p.handler}, PassesOn{ .mocked = "mocked", .delay = 500 });
    try testing.expectEqualStrings("slow", r.r.body);
    try testing.expectEqualStrings("real", r.r.response.?.body);
    try reading.await(testing.io);
    try testing.expect(std.mem.find(u8, answers.frames[0], "mock") != null);
    try testing.expect(std.mem.find(u8, answers.frames[1], "real") != null);
    try testing.expect(answers.at_ms[0] - start < 500);
    try testing.expect(answers.at_ms[1] - p.up.answered_ms >= 500);
}

test "a delay is not waited out for an upstream that fails, nor by a run that ends" {
    var p: Passing = undefined;
    try p.init("HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nshort");
    defer p.deinit();
    p.up.release.set(testing.io);
    try p.request("x");
    try testing.expectError(error.SpecFailed, p.f.run.awaitRecords("s", "http-client", .some, 0, null, Responded{ .status = 200 }, &.{p.handler}, PassesOn{ .delay = std.math.maxInt(u64) }));
    try p.f.expectFailure(.environment, "  the upstream http://127.0.0.1:");

    // `deinit` cancels the one that is held.
    var held: Passing = undefined;
    try held.init("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
    defer held.deinit();
    held.up.release.set(testing.io);
    try held.request("x");
    try testing.expectError(error.SpecFailed, held.f.run.awaitRecords("s", "http-client", .some, 0, 200, Responded{ .status = 200 }, &.{held.handler}, PassesOn{ .delay = std.math.maxInt(u64) }));
    try held.f.expectFailure(.@"await-timeout", " ms for the upstream http://127.0.0.1:");
}

test "while an upstream has yet to respond another request is answered, and nothing settles" {
    var p: Passing = undefined;
    try p.init("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
    defer p.deinit();
    try p.request("slow");
    try p.request("mocked");
    var releasing = try testing.io.concurrent(setAfter, .{ &p.up.release, 60_000 });
    defer releasing.cancel(testing.io);
    // Whether the await is of that channel or of another. The deadline is the
    // spec's, and no failure of the upstream's.
    try testing.expectError(error.SpecFailed, p.wait(.some, 200, 100));
    try testing.expect(p.f.run.seen.items[1].answered);
    try testing.expectEqual(null, p.f.run.seen.items[1].forward);
    try p.f.expectFailure(.@"await-timeout", "  after 100 ms 0 of 1 records match on http-client\n");
    const waited = "  http-client request POST http://idp.test/token?a=1 slow waited ";
    try p.f.expectFailure(.@"await-timeout", waited);
    try p.f.expectFailure(.@"await-timeout", " ms for the upstream http://127.0.0.1:");

    p.f.run.failure = null;
    try testing.expectError(error.SpecFailed, p.f.run.awaitRecords("s", "amqp", .none, 0, 100, Any{}, &.{p.handler}, PassesOn{}));
    try p.f.expectFailure(.@"await-timeout", "  0 records match, as many as wanted, but a request waited for its upstream for 100 ms: the window did not settle\n" ++ waited);
    p.f.run.failure = null;
    const no_publish = [_]Clause{.{ .text = "a", .channel = "amqp", .quantifier = .none, .n = 0 }};
    var held: [1]Record = undefined;
    try testing.expectError(error.SpecFailed, p.f.run.awaitAll("s", &no_publish, 100, Each{ .clauses = &no_publish }, &.{p.handler}, PassesOn{}, &held));
    try p.f.expectFailure(.@"await-timeout", "  after 100 ms 1 of 1 clauses are met, but a request waited for its upstream: the window did not settle\n");
    try p.f.expectFailure(.@"await-timeout", waited);
    p.f.run.failure = null;
    p.f.run.timeout_ms = 100;
    try testing.expectError(error.SpecFailed, p.f.run.end(&.{p.handler}, PassesOn{}));
    try p.f.expectFailure(.@"await-timeout", "  a request waited for its upstream for 100 ms: the spec did not settle\n" ++ waited);
}

test "a slow upstream is a form's timeout when that is short, and none when it is long; one that refuses is environment" {
    for ([_]struct { u64, bool }{ .{ 100, false }, .{ 5000, true } }) |case| {
        const timeout, const in_time = case;
        var p: Passing = undefined;
        try p.init("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
        defer p.deinit();
        try p.request("x");
        var releasing = try testing.io.concurrent(setAfter, .{ &p.up.release, 600 });
        defer releasing.await(testing.io);
        if (in_time) {
            _ = try p.wait(.some, 200, timeout);
        } else {
            try testing.expectError(error.SpecFailed, p.wait(.some, 200, timeout));
            try p.f.expectFailure(.@"await-timeout", " ms for the upstream http://127.0.0.1:");
        }
    }
    var p: Passing = undefined;
    try p.init("");
    defer p.deinit();
    const none: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var closed = try none.listen(testing.io, .{});
    var url: [32]u8 = undefined;
    p.channels[0].upstream = try std.mem.print(&url, "http://127.0.0.1:{d}", .{closed.socket.address.getPort()});
    closed.deinit(testing.io);
    try p.request("x");
    try testing.expectError(error.SpecFailed, p.wait(.some, 200, 5000));
    try p.f.expectFailure(.environment, " cannot be reached, or failed: ConnectionRefused\n");
}

test "an upstream that is not connected for 5 s is environment when a form gives up, and one that is connected is not" {
    for ([_]struct { i64, bool, ?Kind }{
        .{ 5000, false, .environment },
        .{ 0, false, .@"await-timeout" },
        .{ 5000, true, .@"await-timeout" },
    }) |case| {
        const age, const reached, const kind = case;
        var p: Passing = undefined;
        try p.init("");
        defer p.deinit();
        try p.request("x");
        _ = try p.f.run.take("s");
        // One that no task sends: nothing becomes of it.
        const arena = p.f.run.proc.arena.allocator();
        const f = try arena.create(process.Forward);
        f.* = .{ .request = p.f.run.seen.items[0].record, .upstream = "http://far.test", .arena = .init(testing.allocator), .since_ms = nowMs(testing.io) - age, .reached = .init(reached) };
        try p.f.run.proc.forwards.append(arena, f);
        p.f.run.seen.items[0].answered = true;
        p.f.run.seen.items[0].forward = f;
        try testing.expectError(error.SpecFailed, p.wait(.some, 200, 100));
        try p.f.expectFailure(kind, if (kind == .environment) "  the upstream http://far.test cannot be reached: it is not connected after 5" else " ms for the upstream http://far.test\n");
    }
}

test "an upstream that fails is environment, unless the run has failed, and a request that is none the SUT's fault" {
    {
        var p: Passing = undefined;
        try p.init("HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nshort");
        defer p.deinit();
        p.up.release.set(testing.io);
        try p.request("x");
        try testing.expectError(error.SpecFailed, p.wait(.some, 200, null));
        try p.f.expectFailure(.environment, "  the upstream http://127.0.0.1:");
        try p.f.expectFailure(.environment, "\n  http-client request POST http://idp.test/token?a=1 x was forwarded to it\n");
    }
    {
        var p: Passing = undefined;
        try p.init("");
        defer p.deinit();
        p.up.release.set(testing.io);
        try p.request("x");
        _ = try p.f.run.take("s");
        try p.f.run.handle("s", 0, 1, &.{p.handler}, PassesOn{});
        // The SUT gave up on it, and the spec is told so.
        try testing.expectError(error.SpecFailed, p.f.run.checkFailed(null, "s", "#f", &.{}, &.{}));
        try p.f.expectFailure(.check, " x waited ");
        try testing.expectError(error.SpecFailed, p.wait(.some, 200, null));
        try p.f.expectFailure(.check, " ms for the upstream http://127.0.0.1:");
    }
    {
        var p: Passing = undefined;
        try p.init("");
        defer p.deinit();
        try p.request("x");
        p.f.run.proc.inbox.arrivals.items[0].record.headers = &.{.{ .name = "a", .value = "1\r\nb: 2" }};
        try testing.expectError(error.SpecFailed, p.wait(.some, 200, null));
        try p.f.expectFailure(.transport, " cannot be forwarded: InvalidHeader\n");
    }
}

test "a channel without an upstream takes no passthrough, and one with none of the driver either" {
    for ([_]struct { []const u8, []const u8 }{
        .{ "http-client", "  channel http-client has no upstream, and so takes no `passthrough`\n" },
        .{ "amqp", "  channel amqp is amqp, which takes no `passthrough`\n" },
    }) |case| {
        var f: Fixture = undefined;
        f.init();
        defer f.deinit();
        try testing.expectError(error.SpecFailed, f.run.install("s", case[0], "passthrough"));
        try f.expectFailure(harness_error, case[1]);
    }
}

/// Answers the first request with the fixture `name`, and the next as
/// `response` says.
const Replays = struct {
    name: []const u8,
    response: Response,
    fn call(p: Replays, _: u32, n: u32, _: Record) error{}!?Response {
        return if (n == 0) .{ .status = 0, .headers = &.{}, .body = "", .recorded = p.name } else p.response;
    }
};

test "a request that is answered with a fixture has the bytes that a `respond` of the same makes" {
    defer fixtures.forget();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const response: Response = .{ .status = 503, .headers = &.{.{ .name = "Retry-After", .value = "7" }}, .body = "busy" };
    const request: records.Record = .{ .channel = "idp", .driver = .http_client, .op = "request", .correlation = null, .fields = &.{ .{ .name = "method", .value = "GET" }, .{ .name = "url", .value = "http://idp.test/" } } };
    const upstream: records.Record = .{ .channel = "", .driver = .http, .op = "response", .correlation = null, .status = 503, .headers = response.headers, .body = "busy" };
    const file = (try capturing.fileOf(arena, testing.io, .{ .name = "idp/busy" }, &request, &upstream)).file;
    try tmp.dir.createDirPath(testing.io, "fixtures/idp");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "fixtures/idp/busy.kwrc", .data = file });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "fixtures/kwspec.fixtures", .data = try arena.print("idp/busy\t{s}\n", .{&capturing.hashOf(file)}) });
    try fixtures.add("idp/busy");
    try testing.expectEqual(null, try fixtures.read(testing.io, tmp.dir));

    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var w: Wire = undefined;
    try w.init(&f, .http_client);
    defer w.deinit();
    defer w.ch.sut_input.close(testing.io);
    defer w.ch.sut_output.close(testing.io);
    const handler = try f.run.install("s", "http-client", "respond-recorded");
    const id: CorrelationID = .newSyntheticRoot(testing.io, 0, 1);
    for (0..2) |_| try f.put(.http_client, "request", "x", id);
    _ = try f.run.awaitRecords("s", "http-client", .count, 2, null, Is{ .body = "x" }, &.{handler}, Replays{ .name = "idp/busy", .response = response });
    var stream: core.test_client.FrameStream = undefined;
    stream.init(testing.io, w.ch.sut_input);
    try stream.header("http-client");
    const replayed = (try stream.next(arena)).?;
    try testing.expectEqualSlices(u8, (try stream.next(arena)).?, replayed);
    try testing.expect(std.mem.find(u8, replayed, "Retry-After") != null);

    // One that no `main` has told of, which a `defun` without the extension may
    // name.
    const other = try f.run.install("x.dfl:3: (on ...)", "http-client", "respond-recorded");
    try f.put(.http_client, "request", "y", id);
    try testing.expectError(error.SpecFailed, f.run.awaitRecords("s", "http-client", .some, 0, null, Is{ .body = "y" }, &.{other}, Replays{ .name = "nope", .response = response }));
    try f.expectFailure(harness_error, "  the fixture nope was not read when the harness started\n");
}

test "a publish is answered with no fixture" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try testing.expectError(error.SpecFailed, f.run.install("s", "amqp", "respond-recorded"));
    try f.expectFailure(harness_error, "  channel amqp is amqp, which takes no `respond-recorded`\n");
}

test "a publish the SUT takes no confirmation of is its fault" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var w: Wire = undefined;
    try w.init(&f, .amqp);
    defer w.deinit();
    w.ch.sut_input.close(testing.io);
    const arena = f.arena.allocator();
    var aw: std.Io.Writer.Allocating = .init(arena);
    var rec = try core.recorder.Recorder(enum(u16) { unknown, open_channel }).init(testing.io, arena, &aw.writer, "amqp");
    defer rec.deinit();
    const id: CorrelationID = .newSyntheticRoot(testing.io, 0, 1);
    try rec.begin(.open_channel, &id.toBytes());
    try rec.str("1");
    try rec.end();
    try w.sutWrites(aw.written(), "");
    f.run.proc.readChannel(&w.ch);
    try testing.expectError(error.SpecFailed, f.wait(.some, 0, "a"));
    try f.expectFailure(.transport, "  channel amqp: what the SUT wrote cannot be confirmed: WriteFailed\n");
}

/// `f`'s SUT makes the call `op` of a consumer `tag` that is bound to `key` of
/// the exchange amq.direct.
fn consumes(f: *Fixture, op: []const u8, tag: []const u8, key: []const u8) !void {
    return consumesOf(f, op, tag, "amq.direct", key);
}

fn consumesOf(f: *Fixture, op: []const u8, tag: []const u8, exchange: []const u8, key: []const u8) !void {
    try f.put(.amqp, op, "", null);
    const record = @constCast(f.run.proc.inbox.arrivals.items[f.run.proc.inbox.arrivals.items.len - 1].record);
    record.fields = try f.arena.allocator().dupe(records.Pair, &.{
        .{ .name = "routing-key", .value = key },
        .{ .name = "exchange", .value = exchange },
        .{ .name = "consumer-tag", .value = tag },
    });
}

/// `f`'s SUT publishes "ask" in the trace `id`, to be answered on `reply_to`.
fn asks(f: *Fixture, id: CorrelationID, reply_to: ?[]const u8) !void {
    return asksOn(f, id, "amq.direct", reply_to);
}

fn asksOn(f: *Fixture, id: CorrelationID, exchange: []const u8, reply_to: ?[]const u8) !void {
    try f.put(.amqp, "publish", "ask", id);
    var fields: records.Fields = .{ .arena = f.arena.allocator() };
    try fields.add("exchange", exchange);
    try fields.add("reply-to", reply_to);
    @constCast(f.run.proc.inbox.arrivals.items[f.run.proc.inbox.arrivals.items.len - 1].record).fields = fields.list.items;
}

/// Replies to each "ask", after `slow_ms`.
const Replies = struct {
    slow_ms: i64 = 0,

    fn call(replies: Replies, _: u32, _: u32, r: Record) error{}!?Response {
        if (!std.mem.eql(u8, r.r.body, "ask")) return null;
        testing.io.sleep(.fromMilliseconds(replies.slow_ms), .awake) catch {};
        return .{ .status = 0, .headers = &.{}, .body = "answer" };
    }
};

const to_stock: Run.Message = .{ .kind = .amqp_message, .method = "", .target = "stock", .headers = &.{}, .body = "m", .exchange = "amq.direct" };
const to_invoice: Run.Message = .{ .kind = .amqp_message, .method = "", .target = "sales.invoice", .headers = &.{}, .body = "m", .exchange = "orders" };

test "a message goes to each consumer that is bound for it when it is sent, or to the first that is later" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var w: Wire = undefined;
    try w.init(&f, .amqp);
    defer w.deinit();
    defer w.ch.sut_output.close(testing.io);
    defer w.ch.sut_input.close(testing.io);
    try consumes(&f, "bind", "a", "stock");
    try consumes(&f, "bind", "b", "stock");
    try consumes(&f, "bind", "other", "orders");
    try consumes(&f, "bind", "gone", "stock");
    try consumes(&f, "unbind", "gone", "stock");
    // The connection of a was lost.
    try consumes(&f, "bind", "a", "stock");
    const sent = try f.run.send("s", "amqp", to_stock, &.{}, None{});
    try testing.expectEqual(2, f.run.deliveries);
    var late = to_stock;
    late.target = "late";
    _ = try f.run.send("s", "amqp", late, &.{}, None{});
    try testing.expectEqual(2, f.run.deliveries);
    try consumes(&f, "bind", "late", "late");
    _ = try f.wait(.none, 0, "x");
    try testing.expectEqual(0, f.run.undelivered.items.len);

    var stream: core.test_client.FrameStream = undefined;
    stream.init(testing.io, w.ch.sut_input);
    try stream.header("amqp");
    for ([_][]const u8{ "b", "a", "late" }, 1..) |tag, number| {
        const Ops = enum(u16) { deliver = @backingInt(records.AmqpOps.deliver) };
        var r = core.test_client.frameReader(Ops, (try stream.next(f.arena.allocator())).?, f.arena.allocator());
        const entry = (try r.next()).?;
        try testing.expectEqual(Ops.deliver, entry.op);
        try testing.expectEqual(number == 3, !std.mem.eql(u8, sent.r.correlation_bytes, entry.correlation));
        try testing.expectEqualStrings(tag, try r.str());
        try testing.expectEqual(number, try r.int(u64));
    }
    try testing.expectEqual(3, f.run.deliveries);
}

test "a message goes to no consumer while it is not known whether another's binding takes it, and its report says so" {
    for ([_][]const u8{ "sales.*", "audit" }) |other| for ([_]bool{ false, true }) |replies| {
        var f: Fixture = undefined;
        f.init();
        defer f.deinit();
        var w: Wire = undefined;
        try w.init(&f, .amqp);
        defer w.deinit();
        defer w.ch.sut_output.close(testing.io);
        defer w.ch.sut_input.close(testing.io);
        try consumesOf(&f, "bind", "one", "orders", "sales.invoice");
        try consumesOf(&f, "bind", "other", "orders", other);
        if (replies) {
            const id = try f.run.install("s", "amqp", "reply");
            try asksOn(&f, try f.run.proc.newRoot("a-spec"), "orders", "sales.invoice");
            try testing.expectError(error.SpecFailed, f.run.awaitRecords("s", "amqp", .none, 0, null, Is{ .body = "x" }, &.{id}, Replies{}));
        } else {
            _ = try f.run.send("s", "amqp", to_invoice, &.{}, None{});
            try testing.expectError(error.SpecFailed, f.wait(.none, 0, "x"));
        }
        try testing.expectEqual(0, f.run.deliveries);
        try f.expectFailure(.@"await-timeout", "  0 records match, as many as wanted, but a message waited for a consumer for 120 ms: the window did not settle\n");
        try f.expectFailure(.@"await-timeout", if (replies) "  amqp deliver orders/sales.invoice answer waited " else "  amqp deliver orders/sales.invoice m waited ");
        try f.expectFailure(.@"await-timeout", try f.arena.allocator().print(" ms with the binding {s}, which may take it too: the type of the exchange orders is not known\n", .{other}));
    };
}

test "a message to an exchange of the application's own goes to the consumers that are bound to its key, when no other is" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var w: Wire = undefined;
    try w.init(&f, .amqp);
    defer w.deinit();
    defer w.ch.sut_output.close(testing.io);
    defer w.ch.sut_input.close(testing.io);
    try consumesOf(&f, "bind", "a", "orders", "sales.invoice");
    try consumesOf(&f, "bind", "b", "orders", "sales.invoice");
    // Of another exchange, so in nobody's way.
    try consumesOf(&f, "bind", "c", "amq.direct", "audit");
    _ = try f.run.send("s", "amqp", to_invoice, &.{}, None{});
    try testing.expectEqual(2, f.run.deliveries);
    // In doubt until the other is gone.
    try consumesOf(&f, "bind", "other", "orders", "audit");
    _ = try f.run.send("s", "amqp", to_invoice, &.{}, None{});
    try testing.expectEqual(2, f.run.deliveries);
    try consumesOf(&f, "unbind", "other", "orders", "audit");
    _ = try f.wait(.none, 0, "x");
    try testing.expectEqual(4, f.run.deliveries);
}

test "a message to an exchange that looks at no key goes to all its consumers, and settles" {
    for ([_][]const u8{ "amq.fanout", "kw.grave" }) |exchange| {
        var f: Fixture = undefined;
        f.init();
        defer f.deinit();
        var w: Wire = undefined;
        try w.init(&f, .amqp);
        defer w.deinit();
        defer w.ch.sut_output.close(testing.io);
        defer w.ch.sut_input.close(testing.io);
        try consumesOf(&f, "bind", "one", exchange, "sales.invoice");
        try consumesOf(&f, "bind", "other", exchange, "audit");
        var m = to_invoice;
        m.exchange = exchange;
        _ = try f.run.send("s", "amqp", m, &.{}, None{});
        _ = try f.wait(.none, 0, "x");
        try testing.expectEqual(2, f.run.deliveries);
    }
}

test "a message that waits for a consumer keeps every window open, and its report names it" {
    const waited = "  amqp deliver amq.direct/stock m waited ";
    for (0..5) |form| {
        var f: Fixture = undefined;
        f.init();
        defer f.deinit();
        _ = try f.run.send("s", "amqp", to_stock, &.{}, None{});
        const clauses = [_]Clause{onAmqp(.none, 0, "x")};
        switch (form) {
            0 => {
                try testing.expectError(error.SpecFailed, f.wait(.none, 0, "x"));
                try f.expectFailure(.@"await-timeout", "  0 records match, as many as wanted, but a message waited for a consumer for 120 ms: the window did not settle\n" ++ waited);
            },
            1 => {
                try testing.expectError(error.SpecFailed, f.waitAll(&clauses, null));
                try f.expectFailure(.@"await-timeout", "  after 120 ms 1 of 1 clauses are met, but a message waited for a consumer: the window did not settle\n");
                try f.expectFailure(.@"await-timeout", waited);
            },
            2 => {
                try testing.expectError(error.SpecFailed, f.run.end(&.{}, None{}));
                try f.expectFailure(.@"await-timeout", "  a message waited for a consumer for 120 ms: the spec did not settle\n" ++ waited);
            },
            3 => {
                try testing.expectError(error.SpecFailed, f.wait(.some, 0, "x"));
                try f.expectFailure(.@"await-timeout", "0 of 1 records match");
                try f.expectFailure(.@"await-timeout", waited);
            },
            else => {
                // Only `some`: nothing has to settle.
                try f.publish("x");
                _ = try f.wait(.some, 0, "x");
                continue;
            },
        }
        try f.expectFailure(.@"await-timeout", " ms with no consumer bound for it\n");
    }
}

test "a reply is delivered in the trace of the publish it answers, and restarts the settle period" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var w: Wire = undefined;
    try w.init(&f, .amqp);
    defer w.deinit();
    defer w.ch.sut_output.close(testing.io);
    defer w.ch.sut_input.close(testing.io);
    f.run.timeout_ms = 60_000;
    const root = try f.run.proc.newRoot("a-spec");
    const cause = root.hop(testing.io, 7);
    try consumes(&f, "bind", "stock", "stock");
    const id = try f.run.install("s", "amqp", "reply");
    try asks(&f, cause, "stock");
    try f.publish("y");
    // Another's: no handler takes it.
    try f.put(.amqp, "publish", "other", root);
    const before = nowMs(testing.io);
    // The settle period of the publish is over when the reply goes out.
    const slow = f.run.quiet_ms * 3;
    _ = try f.run.awaitRecords("s", "amqp", .none, 0, null, Is{ .body = "x" }, &.{id}, Replies{ .slow_ms = slow });
    try testing.expectEqual(1, f.run.deliveries);
    try testing.expect(f.run.delivered_ms >= before + slow);
    try testing.expect(nowMs(testing.io) > f.run.delivered_ms + f.run.quiet_ms);

    var stream: core.test_client.FrameStream = undefined;
    stream.init(testing.io, w.ch.sut_input);
    try stream.header("amqp");
    const Ops = enum(u16) { deliver = @backingInt(records.AmqpOps.deliver) };
    var r = core.test_client.frameReader(Ops, (try stream.next(f.arena.allocator())).?, f.arena.allocator());
    const entry = (try r.next()).?;
    try testing.expectEqualSlices(u8, &cause.toBytes(), entry.correlation);
}

/// `f`'s SUT publishes `body` in the trace `id`.
fn publishesTo(f: *Fixture, id: ?CorrelationID, exchange: []const u8, key: []const u8, body: []const u8) !void {
    try f.put(.amqp, "publish", body, id);
    @constCast(f.run.proc.inbox.arrivals.items[f.run.proc.inbox.arrivals.items.len - 1].record).fields = try f.arena.allocator().dupe(records.Pair, &.{
        .{ .name = "exchange", .value = exchange },
        .{ .name = "routing-key", .value = key },
    });
}

test "the response to a contract's message is the first publish to its reply-to, on its exchange and in its trace" {
    var asked = to_stock;
    asked.reply_to = "back";
    const contract: Contract = .{ .name = "c", .response = "(response amqp string)" };
    for ([_]bool{ true, false }) |answers| {
        var f: Fixture = undefined;
        f.init();
        defer f.deinit();
        var w: Wire = undefined;
        try w.init(&f, .amqp);
        defer w.deinit();
        defer w.ch.sut_output.close(testing.io);
        defer w.ch.sut_input.close(testing.io);
        try consumes(&f, "bind", "stock", "stock");
        // Of the spec's, but of an earlier message.
        const earlier = try f.run.proc.newRoot("a-spec");
        try publishesTo(&f, earlier, "amq.direct", "back", "before");
        // Publishes, once the message is out.
        const Sut = struct {
            f: *Fixture,
            earlier: CorrelationID,
            answers: bool,
            done: *bool,

            fn call(sut: @This(), _: u32, _: u32, _: Record) !?Response {
                if (sut.done.*) return null;
                sut.done.* = true;
                try testing.expectEqual(1, sut.f.run.deliveries);
                const own = sut.f.run.proc.inbox.roots.getLast().hop(testing.io, 2);
                try publishesTo(sut.f, sut.earlier, "amq.direct", "back", "of the earlier");
                try publishesTo(sut.f, own, "amq.direct", "stock", "elsewhere");
                try publishesTo(sut.f, own, "amq.topic", "back", "on another exchange");
                try publishesTo(sut.f, null, "amq.direct", "back", "in no trace");
                if (!sut.answers) return null;
                try publishesTo(sut.f, own, "amq.direct", "back", "response");
                try publishesTo(sut.f, own, "amq.direct", "back", "again");
                return null;
            }
        };
        const id = try f.run.install("s", "amqp", "reply");
        f.run.contract = contract;
        var done = false;
        const got = f.run.send("s", "amqp", asked, &.{id}, Sut{ .f = &f, .earlier = earlier, .answers = answers, .done = &done });
        f.run.contract = null;
        if (!answers) {
            try testing.expectError(error.SpecFailed, got);
            try f.expectFailure(.@"await-timeout", "  no response in 120 ms, and the contract `c` has one:\n    (response amqp string)\n" ++
                "  it is a publish to amq.direct/back in the message's trace\n  4 other records on amqp in the window:\n" ++
                "    amqp publish amq.direct/back of the earlier\n    amqp publish amq.direct/stock elsewhere\n    amqp publish amq.topic/back on another exchange\n    amqp publish amq.direct/back in no trace\n");
            continue;
        }
        try testing.expectEqualStrings("response", (try got).r.body);
        // It is in the window, and matched for `closed`; the others are not.
        for (f.run.seen.items) |entry| try testing.expectEqual(std.mem.eql(u8, entry.record.body, "response"), entry.matched);
        try testing.expectEqualStrings("response", (try f.wait(.some, 0, "response")).r.body);
    }
}

test "a contract's message that no consumer is bound for has no response, and the report says why" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var asked = to_stock;
    asked.reply_to = "back";
    f.run.contract = .{ .name = "c", .response = "(response amqp string)" };
    try testing.expectError(error.SpecFailed, f.run.send("s", "amqp", asked, &.{}, None{}));
    try f.expectFailure(.@"await-timeout", "  it is a publish to amq.direct/back in the message's trace\n  0 other records on amqp in the window\n  amqp deliver amq.direct/stock m waited ");
    try f.expectFailure(.@"await-timeout", " ms with no consumer bound for it\n");
}

test "the last record of a report is no housekeeping of the SUT's consumers, unless there is no other" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try testing.expectEqual(null, f.run.lastRecord());
    try consumes(&f, "bind", "a", "stock");
    _ = try f.run.take("s");
    try testing.expectEqualStrings("bind", f.run.lastRecord().?.op);
    try f.publish("x");
    try consumes(&f, "bind", "b", "stock");
    _ = try f.run.take("s");
    try testing.expectEqualStrings("x", f.run.lastRecord().?.body);
}

test "a reply to a publish that has no reply-to is not delivered, and the report says why" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const id = try f.run.install("s", "amqp", "reply");
    try asks(&f, try f.run.proc.newRoot("a-spec"), null);
    try testing.expectError(error.SpecFailed, f.run.end(&.{id}, Replies{}));
    try f.expectFailure(.@"await-timeout", "  amqp deliver amq.direct answer waited ");
    try f.expectFailure(.@"await-timeout", " ms with no reply-to in the publish it answers\n");
}

test "a tick the SUT answers with anything but ok is its fault, and backpressure what it was" {
    const Sut = struct {
        /// Takes the call, answers it with `reply` and closes the channel: the
        /// harness sees both at once, and the answer holds.
        fn answer(run: *Run, w: *Wire, reply: *records.Record) !void {
            var stream: core.test_client.FrameStream = undefined;
            stream.init(testing.io, w.ch.sut_input);
            try stream.header("control");
            testing.allocator.free((try stream.next(testing.allocator)).?);
            run.proc.inbox.mutex.lockUncancelable(testing.io);
            defer run.proc.inbox.mutex.unlock(testing.io);
            run.proc.inbox.reply = reply;
            run.proc.inbox.control_ended = true;
            run.proc.inbox.version += 1;
            run.proc.inbox.changed.broadcast(testing.io);
        }
    };
    for ([_]struct { []const u8, ?Kind }{ .{ "ok", null }, .{ "unknown-event", .transport }, .{ "failed", .transport }, .{ "backpressure", .@"harness-backpressure" } }) |case| {
        const outcome, const kind = case;
        var f: Fixture = undefined;
        f.init();
        defer f.deinit();
        f.run.timeout_ms = 5000;
        f.run.channels = &.{.{ .name = "cron", .driver = .cron, .mount = "cron" }};
        var w: Wire = undefined;
        try w.init(&f, .control);
        defer w.deinit();
        defer w.ch.sut_input.close(testing.io);
        defer w.ch.sut_output.close(testing.io);
        var reply: records.Record = .{ .channel = "control", .driver = .control, .op = "reply", .correlation = null, .fields = &.{.{ .name = "outcome", .value = outcome }} };
        var sut = try testing.io.concurrent(Sut.answer, .{ &f.run, &w, &reply });
        const tick: Run.Message = .{ .kind = .cron_tick, .method = "", .target = "beat", .headers = &.{}, .body = null };
        const got = f.run.send("s", "cron", tick, &.{}, None{});
        try sut.await(testing.io);
        if (kind) |k| {
            try testing.expectError(error.SpecFailed, got);
            try f.expectFailure(k, try f.arena.allocator().print("  the SUT did not take tick:beat of cron: control reply outcome={s}\n", .{outcome}));
        } else _ = try got;
    }
}

test "a control channel the SUT closes before it answers a tick is its fault while it runs, and a crash once it has exited; one it leaves open blocks the send" {
    const Does = enum { closes, closes_unused, answers_and_closes, stays_silent };
    const Sut = struct {
        /// Takes the call, then does with its end what `does` says.
        fn run(w: *Wire, does: Does, header: []const u8, reply: []const u8) !void {
            var stream: core.test_client.FrameStream = undefined;
            stream.init(testing.io, w.ch.sut_input);
            try stream.header("control");
            testing.allocator.free((try stream.next(testing.allocator)).?);
            switch (does) {
                .closes => try w.sutWrites(header, ""),
                .closes_unused => try w.sutWrites("", ""),
                .answers_and_closes => try w.sutWrites(header, reply),
                .stays_silent => try w.ch.sut_output.writeStreamingAll(testing.io, header),
            }
        }
        /// The exit is seen after the end of the channel.
        fn exit(r: *Run) void {
            testing.io.sleep(.fromMilliseconds(300), .awake) catch {};
            r.proc.inbox.mutex.lockUncancelable(testing.io);
            defer r.proc.inbox.mutex.unlock(testing.io);
            r.proc.inbox.exited = true;
            r.proc.inbox.version += 1;
            r.proc.inbox.changed.broadcast(testing.io);
        }
    };
    for ([_]struct { does: Does, exits: bool = false }{
        .{ .does = .closes },
        .{ .does = .closes, .exits = true },
        .{ .does = .closes_unused },
        .{ .does = .answers_and_closes },
        .{ .does = .stays_silent },
    }) |case| {
        var f: Fixture = undefined;
        f.init();
        defer f.deinit();
        f.run.timeout_ms = if (case.does == .stays_silent) 500 else 5000;
        f.run.channels = &.{.{ .name = "cron", .driver = .cron, .mount = "cron" }};
        f.run.proc.term = .{ .exited = 1 };
        var w: Wire = undefined;
        try w.init(&f, .control);
        defer w.deinit();
        defer w.ch.sut_input.close(testing.io);
        const arena = f.arena.allocator();
        const header = try recordingHeader(arena, "control");
        var aw: std.Io.Writer.Allocating = .init(arena);
        var rec = try core.recorder.Recorder(enum(u16) { unknown, call, reply }).init(testing.io, arena, &aw.writer, "control");
        defer rec.deinit();
        try rec.begin(.reply, &CorrelationID.newSyntheticRoot(testing.io, 0, 1).toBytes());
        try rec.int(u64, 1);
        try rec.str("ok");
        try rec.int(u32, 0);
        try rec.end();
        const tick: Run.Message = .{ .kind = .cron_tick, .method = "", .target = "beat", .headers = &.{}, .body = null };

        var reading = try testing.io.concurrent(process.Process.readChannel, .{ &f.run.proc, &w.ch });
        defer reading.await(testing.io);
        var sut = try testing.io.concurrent(Sut.run, .{ &w, case.does, header, aw.written()[header.len..] });
        var exit: ?std.Io.Future(void) = if (case.exits) try testing.io.concurrent(Sut.exit, .{&f.run}) else null;
        defer if (exit) |*task| task.await(testing.io);
        const first = f.run.send("s", "cron", tick, &.{}, None{});
        try sut.await(testing.io);
        // Only now, as it ends the reading.
        if (case.does == .stays_silent) w.ch.sut_output.close(testing.io);
        const got = if (case.does == .answers_and_closes) again: {
            // What it answered before it closed the channel holds.
            try testing.expectEqualStrings("ok", (try first).r.field("outcome").?);
            break :again f.run.send("s", "cron", tick, &.{}, None{});
        } else first;
        try testing.expectError(error.SpecFailed, got);
        if (case.exits)
            try f.expectFailure(.crash, "  the SUT ended while this form ran: exit status 1\n")
        else if (case.does == .stays_silent)
            try f.expectFailure(.@"blocked-send", "  the SUT did not answer the control channel in 500 ms\n")
        else
            try f.expectFailure(.transport, "  the SUT closed the control channel and did not answer tick:beat of cron\n");
    }
}

test "a connection the SUT refuses or resets is its fault; one it leaves without an answer blocks the send" {
    const Listener = struct {
        fn reset(server: *std.Io.net.Server) void {
            const stream = server.accept(testing.io) catch return;
            stream.close(testing.io);
        }
        /// Opens `server` at `port` once the harness was refused.
        fn late(server: *std.Io.net.Server, port: u16) anyerror!void {
            try testing.io.sleep(.fromMilliseconds(2500), .awake);
            const at: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
            server.* = try at.listen(testing.io, .{});
        }
    };
    for ([_]enum { refuses, resets, waits, listens_late }{ .refuses, .resets, .waits, .listens_late }) |sut| {
        var f: Fixture = undefined;
        f.init();
        defer f.deinit();
        // Windows tries a refused connection for 2 seconds.
        f.run.timeout_ms = switch (sut) {
            .refuses => 4000,
            .listens_late => 6000,
            else => 1000,
        };
        f.run.channels = &.{.{ .name = "public", .driver = .http, .mount = "public" }};
        const any: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var server = try any.listen(testing.io, .{});
        f.run.proc.port = server.socket.address.getPort();
        if (sut == .refuses or sut == .listens_late) server.deinit(testing.io);
        defer if (sut != .refuses) server.deinit(testing.io);
        var reset: ?std.Io.Future(void) = if (sut == .resets) try testing.io.concurrent(Listener.reset, .{&server}) else null;
        defer if (reset) |*task| task.await(testing.io);
        var late: ?std.Io.Future(anyerror!void) = if (sut == .listens_late) try testing.io.concurrent(Listener.late, .{ &server, f.run.proc.port }) else null;
        const get: Run.Message = .{ .kind = .http_request, .method = "GET", .target = "/", .headers = &.{}, .body = null };
        const got = f.run.send("s", "public", get, &.{}, None{});
        if (late) |*task| try task.await(testing.io);
        try testing.expectError(error.SpecFailed, got);
        switch (sut) {
            .refuses => try f.expectFailure(.transport, "  the SUT refused the connection for 4000 ms: it does not listen on 127.0.0.1:"),
            .resets => try f.expectFailure(.transport, "  the request failed: "),
            .waits => try f.expectFailure(.@"blocked-send", "  no response in 1000 ms\n"),
            .listens_late => try f.expectFailure(.@"blocked-send", "  no response in 6000 ms\n"),
        }
    }
}

/// The bodies of the records `matching` gives an invariant's `await` of amqp.
fn matched(f: *Fixture, quantifier: Quantifier, n: u32, predicate: anytype) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (try f.run.matching(f.arena.allocator(), "the await", "amqp", quantifier, n, predicate)) |r| try out.print(f.arena.allocator(), "{s} ", .{r.r.body});
    return out.items;
}

/// Matches every record.
const Any = struct {
    fn call(_: Any, _: Record) error{}!Verdict {
        return .match;
    }
};

test "an invariant sees the in-scope records of the whole run, takes none, waits for none and moves nothing" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const other: CorrelationID = .newRoot(testing.io, 0, 1);
    try f.put(.amqp, "publish", "startup", other);
    try f.publish("loose");
    const root = try f.run.proc.newRoot("a-spec");
    try f.put(.amqp, "open_channel", "", root);
    try f.put(.amqp, "publish", "first", root);
    try f.put(.http_client, "request", "request", root);
    _ = try f.wait(.some, 0, "first");
    // The next await would see this one alone.
    try f.put(.amqp, "publish", "last", root.hop(testing.io, 2));
    try f.run.closed("the closed", "amqp");
    try f.run.end(&.{}, None{});
    const window = f.run.window;
    const reach = f.run.reach;

    // It came once the end had settled: no invariant sees it.
    try f.put(.amqp, "publish", "late", root);
    f.run.quiet_ms = 20_000;
    f.run.timeout_ms = 40_000;
    const start = nowMs(testing.io);
    try testing.expect(try f.run.judge(.{ .name = "i", .doc = "I.", .site = "x.dfl:1" }));
    try testing.expectEqualStrings("loose first last ", try matched(&f, .some, 0, Any{}));
    try testing.expectEqualStrings("loose first last ", try matched(&f, .count, 3, Any{}));
    try testing.expectEqualStrings("first ", try matched(&f, .exactly_once, 0, Is{ .body = "first" }));
    // `none`, and a `some` that nothing matches, hold.
    try testing.expectEqualStrings("", try matched(&f, .none, 0, Is{ .body = "startup" }));
    try testing.expectEqualStrings("", try matched(&f, .some, 0, Is{ .body = "startup" }));
    f.run.judged(true);
    try testing.expect(nowMs(testing.io) - start < 10_000);
    try testing.expectEqual(window, f.run.window);
    try testing.expectEqual(reach, f.run.reach);

    // What it matched is as unmatched as before, and the failure after it is
    // its own.
    try testing.expectError(error.SpecFailed, f.run.checkClosed());
    try f.expectFailure(.@"closed-violation", "2 records on amqp were matched by no on and no await:\n    amqp publish loose\n    amqp publish last\n");
}

test "an invariant whose count does not hold in the run fails, naming it, and the first failure stays" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    for ([_][]const u8{ "a", "b", "a", "bad" }) |body| try f.publish(body);
    try f.run.end(&.{}, None{});
    const says =
        \\  the invariant i does not hold, the definvariant at x.dfl:1:
        \\    I.
        \\
    ;
    const Case = struct { Quantifier, u32, []const u8, []const u8 };
    for ([_]Case{
        .{ .none, 0, "a", "  2 records of the run match, and 0 may:\n    amqp publish a\n    amqp publish a\n" },
        .{ .exactly_once, 0, "a", "  2 records of the run match, and 1 may:\n    amqp publish a\n    amqp publish a\n" },
        .{ .exactly_once, 0, "c", "  in the whole run 0 of 1 records match on amqp\n" ++
            "  1 record on amqp did not decode as order:\n    amqp publish bad\n      missing-slot at $.qty\n" ++
            "  3 other records on amqp in the window:\n    amqp publish a\n    amqp publish b\n    amqp publish a\n" },
        .{ .count, 3, "a", "  in the whole run 2 of 3 records match on amqp\n    amqp publish a\n    amqp publish a\n" ++
            "  1 record on amqp did not decode as order:\n    amqp publish bad\n      missing-slot at $.qty\n" ++
            "  1 other records on amqp in the window:\n    amqp publish b\n" },
    }) |case| {
        const quantifier, const n, const body, const text = case;
        f.run.failure = null;
        try testing.expect(try f.run.judge(.{ .name = "i", .doc = "I.", .site = "x.dfl:1" }));
        try testing.expectError(error.SpecFailed, matched(&f, quantifier, n, Is{ .body = body }));
        f.run.judged(false);
        try testing.expectEqual(.invariant, f.run.failure.?.kind);
        try testing.expectEqualStrings("the await", f.run.failure.?.site);
        try testing.expectEqualStrings(try f.arena.allocator().print("{s}{s}", .{ says, text }), f.run.failure.?.text);
    }
    // The run has failed: no other invariant is judged.
    try testing.expect(!try f.run.judge(.{ .name = "j", .doc = "J.", .site = "x.dfl:2" }));

    // One that raises an error of its own, after the spec did.
    f.run.failure = null;
    var addresses = [_]usize{ 0xa, 0xb };
    try f.run.raised(&.{ .index = 1, .instruction_addresses = &addresses });
    try testing.expect(try f.run.judge(.{ .name = "i", .doc = "I.", .site = "x.dfl:1" }));
    try f.run.raised(&.{ .index = 2, .instruction_addresses = &addresses });
    f.run.judged(false);
    try testing.expectEqualStrings("x.dfl:1\na b ", f.run.failure.?.site);
    try testing.expectEqualStrings(says ++ "  it raised an error that is not the harness's\n", f.run.failure.?.text);
}

test "an error a body raised is told by the forms it came through, however often, and not at all without all of them" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var addresses = [_]usize{ 0xa, 0xb, 0xb, 0xc, 0xb };
    for ([_]struct { usize, []const u8 }{ .{ 1, "s\na " }, .{ 3, "s\na b " }, .{ 4, "s\na b c " }, .{ 5, "s\na b c " } }) |case| {
        const index, const site = case;
        f.run.failure = null;
        try f.run.raised(&.{ .index = index, .instruction_addresses = &addresses });
        f.run.failRaised("s");
        try testing.expectEqualStrings(site, f.run.failure.?.site);
        try testing.expect(f.run.failure.?.placed);
    }
    // One more than there is room for.
    for ([_]?*const std.builtin.StackTrace{ null, &.{ .index = 6, .instruction_addresses = &addresses } }) |t| {
        f.run.failure = null;
        try f.run.raised(t);
        f.run.failRaised("s");
        try testing.expectEqualStrings("s", f.run.failure.?.site);
        try testing.expect(!f.run.failure.?.placed);
    }
}

test "more than the harness holds is harness-backpressure" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    f.run.proc.inbox.overflowed = true;
    try testing.expectError(error.SpecFailed, f.wait(.some, 0, "a"));
    try f.expectFailure(.@"harness-backpressure", "more than 1048576 bytes");
}

test "a failed check draws each value under its subexpression, the first below the others" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    // As they are noted: a call after its arguments. The é is one column.
    var values = [_]Subexpression{
        .{ .at = 11, .value = "2" },
        .{ .at = 3, .value = "\"é2\"" },
        .{ .at = 14, .value = "\"x\"" },
    };
    try testing.expectError(error.SpecFailed, f.run.checkFailed(null, "s", "(= (f \"é\" n) b)", &values, &.{".a: 1 ≠ 2"}));
    try testing.expectEqualStrings(
        \\  (= (f "é" n) b)
        \\     |      |  |
        \\     |      |  "x"
        \\     |      2
        \\     "é2"
        \\  the two differ:
        \\    .a: 1 ≠ 2
        \\
    , f.run.failure.?.text);
    // What follows a failure is not its cause.
    try testing.expectError(error.SpecFailed, f.run.checkFailed(null, "t", "#f", &.{}, &.{}));
    try testing.expectEqualStrings("s", f.run.failure.?.site);
}

test "a failed check names a request that waits, also one no form has taken yet, and draws no line without values" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try f.publish("a");
    try f.put(.http_client, "request", "", null);
    try testing.expectError(error.SpecFailed, f.run.checkFailed(null, "s", "(or a b)", &.{}, &.{}));
    const text = f.run.failure.?.text;
    try testing.expect(std.mem.startsWith(u8, text, "  (or a b)\n  http-client request"));
    try testing.expect(std.mem.endsWith(u8, text, " ms with no handler\n"));
    try testing.expectEqual(2, std.mem.countScalar(u8, text, '\n'));

    // One in an invariant names none, as the run is over, but its record.
    f.run.failure = null;
    try testing.expect(try f.run.judge(.{ .name = "i", .doc = "I.", .site = "x.dfl:1" }));
    const seen = f.run.seen.items.len;
    try f.publish("late");
    try testing.expectError(error.SpecFailed, f.run.checkFailed(.{ .r = f.run.seen.items[0].record }, "s", "(or a b)", &.{}, &.{}));
    try testing.expectEqualStrings("  the invariant i does not hold, the definvariant at x.dfl:1:\n    I.\n  (or a b)\n  of the record\n    amqp publish a\n", f.run.failure.?.text);
    try testing.expectEqual(seen, f.run.seen.items.len);
    f.run.judged(true);
}
