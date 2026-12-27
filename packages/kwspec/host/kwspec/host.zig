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

//! The externs of the module kwspec:host (src/kwspec/host.dfl), over
//! `run.zig` and `search.zig`. The generated code hands its own structs and
//! closures, whose types this module cannot name, so they come as `anytype`.

const std = @import("std");
const builtin = @import("builtin");
const process = @import("process.zig");
const records = @import("records.zig");
const run_ = @import("run.zig");
const search = @import("search.zig");

const Run = run_.Run;

pub const Record = run_.Record;
pub const Sut = struct { run: *Run };
/// Null: it passed. What it holds is that of the call it is given to.
pub const Outcome = struct { failed: ?*search.Failed };
/// Null: the case passed, or did not run.
pub const Search = struct { of: ?*search.Search };

/// Thread-safe, as the reading tasks need.
const gpa = std.heap.smp_allocator;

pub fn start(path: []const u8, name: []const u8, doc: []const u8, site: []const u8, seed: u64, inputs: []const u8, channels: anytype, config: anytype) Sut {
    const run = gpa.create(Run) catch @panic("OOM");
    const threaded = gpa.create(std.Io.Threaded) catch @panic("OOM");
    threaded.* = .init(gpa, .{ .environ = std.Io.Threaded.global_single_threaded.environ.process_environ });
    run.* = .{
        .gpa = gpa,
        .proc = .{
            .gpa = gpa,
            .io = threaded.io(),
            .threaded = threaded,
            .arena = .init(gpa),
            .inbox = .{ .limit = 64 << 20 },
            .log = .{},
            .http_arena = .init(gpa),
        },
        .name = name,
        .doc = doc,
        .site = site,
        .seed = seed,
        .inputs = inputs,
    };
    startRun(run, path, channels, config) catch |err| {
        run.fail(.environment, "starting the SUT", "  {s}: {t}\n", .{ path, err }) catch {};
    };
    return .{ .run = run };
}

fn startRun(run: *Run, path: []const u8, channels: anytype, config: anytype) !void {
    // An extern keeps nothing it is given: copy it.
    const arena = run.proc.arena.allocator();
    run.name = try arena.dupe(u8, run.name);
    run.doc = try arena.dupe(u8, run.doc);
    run.site = try arena.dupe(u8, run.site);
    run.inputs = try arena.dupe(u8, run.inputs);
    const specs = try arena.alloc(process.ChannelSpec, channels.len);
    for (specs, channels) |*to, from| to.* = .{
        .name = try arena.dupe(u8, from.name),
        .driver = records.Driver.parse(from.driver) orelse return error.UnknownDriver,
        .mount = try arena.dupe(u8, from.mount),
    };
    run.channels = specs;
    const settings = try arena.alloc(process.Setting, config.len);
    for (settings, config) |*to, from| to.* = .{ .path = from.path, .json = from.json };
    const stem = std.fs.path.stem(path);
    try run.proc.start(.{
        .path = path,
        .config_file = try arena.print("{s}.json", .{stem}),
        .channels = specs,
        .settings = settings,
    });
}

pub fn install(sut: Sut, site: []const u8, channel: []const u8) error{ SpecFailed, OutOfMemory }!u32 {
    return sut.run.install(site, channel);
}

pub fn use(sut: Sut, site: []const u8, spec: []const u8, depth: u32) u32 {
    return sut.run.use(site, spec, depth) catch @panic("OOM");
}

pub fn leave(sut: Sut, ids: []const u32, handlers: anytype, depth: u32) void {
    sut.run.leave(ids, handlers, depth);
}

pub fn inForce(sut: Sut, own: []const u32) []const u32 {
    return sut.run.inForce(own) catch @panic("OOM");
}

pub fn functionsOf(sut: Sut, ids: []const u32, own: []const u32, handlers: anytype) @TypeOf(handlers) {
    return sut.run.functionsOf(ids, own, handlers) catch @panic("OOM");
}

pub fn used(sut: Sut, outer: u32) void {
    sut.run.used(outer);
}

pub fn useRaised(sut: Sut) void {
    const run = sut.run;
    const spec = run.uses.items[run.uses.items.len - 1].spec;
    run.failRaised(run.proc.arena.allocator().print("the body of the spec {s}", .{spec}) catch @panic("OOM"));
}

pub fn send(ctx: anytype, sut: Sut, site: []const u8, later: []const u8, channel: []const u8, m: anytype, ids: []const u32, dispatch: anytype) !Record {
    const headers = try ctx.allocator.alloc(records.Pair, m.headers.len);
    for (headers, m.headers) |*to, from| to.* = .{ .name = from.name, .value = from.value };
    sut.run.later = later;
    defer sut.run.later = "";
    return sut.run.send(site, channel, .{
        .kind = switch (m.kind) {
            .http_request => .http_request,
            .cron_tick => .cron_tick,
        },
        .method = m.method,
        .target = m.target,
        .headers = headers,
        .body = m.body,
    }, ids, dispatch);
}

pub fn await_(ctx: anytype, sut: Sut, site: []const u8, later: []const u8, channel: []const u8, quantifier: anytype, count: u32, timeout: ?u64, predicate: anytype, ids: []const u32, dispatch: anytype) !Record {
    _ = ctx;
    sut.run.later = later;
    defer sut.run.later = "";
    return sut.run.awaitRecords(site, channel, quantifierOf(quantifier), count, timeout, Predicate(@TypeOf(predicate)){ .of = predicate }, ids, dispatch);
}

/// The predicate of an `await`.
fn Predicate(comptime Of: type) type {
    return struct {
        of: Of,
        pub fn call(p: @This(), r: Record) !run_.Verdict {
            return verdictOf(try p.of.call(r));
        }
    };
}

pub fn matching(ctx: anytype, sut: Sut, site: []const u8, channel: []const u8, quantifier: anytype, count: u32, predicate: anytype) ![]const Record {
    return sut.run.matching(ctx.allocator, site, channel, quantifierOf(quantifier), count, Predicate(@TypeOf(predicate)){ .of = predicate });
}

pub fn awaitAll(ctx: anytype, sut: Sut, site: []const u8, later: []const u8, clauses: anytype, timeout: ?u64, predicate: anytype, ids: []const u32, dispatch: anytype) ![]const Record {
    const wanted = try ctx.allocator.alloc(run_.Clause, clauses.len);
    for (wanted, clauses) |*to, from| to.* = .{ .text = from.text, .channel = from.channel, .quantifier = quantifierOf(from.quantifier), .n = from.count };
    const ClausePredicate = struct {
        of: @TypeOf(predicate),
        pub fn call(p: @This(), clause: u32, r: Record) !run_.Verdict {
            return verdictOf(try p.of.call(clause, r));
        }
    };
    const held = try ctx.allocator.alloc(Record, clauses.len);
    sut.run.later = later;
    defer sut.run.later = "";
    try sut.run.awaitAll(site, wanted, timeout, ClausePredicate{ .of = predicate }, ids, dispatch, held);
    return held;
}

fn quantifierOf(quantifier: anytype) run_.Quantifier {
    return switch (quantifier) {
        .some => .some,
        .exactly_once => .exactly_once,
        .count => .count,
        .none => .none,
    };
}

fn verdictOf(v: anytype) run_.Verdict {
    const failure = v.undecodable orelse return if (v.matches) .match else .other;
    return .{ .undecodable = .{ .expected = v.expected, .kind = @tagName(failure.kind), .path = failure.path } };
}

pub fn checkFailed(ctx: anytype, sut: Sut, site: []const u8, expression: []const u8, values: anytype, differences: []const []const u8) error{ SpecFailed, OutOfMemory }!void {
    return invariantCheckFailed(ctx, sut, null, site, expression, values, differences);
}

pub fn invariantCheckFailed(ctx: anytype, sut: Sut, about: ?Record, site: []const u8, expression: []const u8, values: anytype, differences: []const []const u8) error{ SpecFailed, OutOfMemory }!void {
    const subexpressions = try ctx.allocator.alloc(run_.Subexpression, values.len);
    for (subexpressions, values) |*to, from| to.* = .{ .at = from.at, .place = from.place, .text = from.text, .value = from.value };
    return sut.run.checkFailed(about, site, expression, subexpressions, differences);
}

pub fn judge(ctx: anytype, sut: Sut, name: []const u8, doc: []const u8, site: []const u8) !bool {
    _ = ctx;
    return sut.run.judge(.{ .name = name, .doc = doc, .site = site });
}

pub fn judged(sut: Sut, ended: bool) void {
    sut.run.judged(ended);
}

/// The trace of an error a body raised, for one run at a time. Zig's own has
/// room for some 30 calls, and leaves out the outer ones.
var trace: [4096]usize = undefined;

/// Inline, as `raised` is.
pub inline fn traced() void {
    if (builtin.mode != .debug) return;
    // Zig gives a function its trace with the first call that may fail.
    mayFail() catch {};
    if (@errorReturnTrace()) |t| t.instruction_addresses = &trace;
}

fn mayFail() error{Never}!void {}

/// Inline, as an error's trace is that of the function that catches it. Only
/// in a debug build does it tell one form from another: an optimizer makes one
/// `return` of two.
pub inline fn raised(sut: Sut) void {
    sut.run.raised(if (builtin.mode == .debug) @errorReturnTrace() else null) catch @panic("OOM");
}

pub fn closed(sut: Sut, site: []const u8, channel: []const u8) error{ SpecFailed, OutOfMemory }!void {
    return sut.run.closed(site, channel);
}

pub fn end(ctx: anytype, sut: Sut, ids: []const u32, dispatch: anytype) !void {
    _ = ctx;
    sut.run.end(ids, dispatch) catch |err| switch (err) {
        error.SpecFailed => {}, // `finish` says so
        else => |e| return e,
    };
}

pub fn kill(sut: Sut) void {
    sut.run.proc.crash();
}

pub fn finish(sut: Sut, ended: bool) Outcome {
    const run = sut.run;
    run.checkClosed() catch |err| switch (err) {
        error.SpecFailed => {}, // the report says so
        error.OutOfMemory => @panic("OOM"),
    };
    if (!ended) run.failRaised("the body of the spec");
    run.proc.stop();
    const failed = search.Failed.of(gpa, run) catch @panic("OOM");
    const threaded = run.proc.threaded;
    run.deinit();
    gpa.destroy(run);
    threaded.deinit();
    gpa.destroy(threaded);
    return .{ .failed = failed };
}

pub fn follow(outcome: anytype) Search {
    const failed = failureOf(outcome) orelse return .{ .of = null };
    const s = gpa.create(search.Search) catch @panic("OOM");
    s.* = .init(gpa, failed);
    return .{ .of = s };
}

/// The failure of an `(or outcome nil)`.
fn failureOf(outcome: anytype) ?*search.Failed {
    return if (@as(?Outcome, outcome)) |o| o.failed else null;
}

pub fn failedP(s: Search) bool {
    return s.of != null;
}

pub fn roundP(s: Search) bool {
    return if (s.of) |of| of.round() else false;
}

pub fn mayP(s: Search) bool {
    return s.of.?.may();
}

pub fn take(s: Search, outcome: anytype) bool {
    return s.of.?.take(failureOf(outcome));
}

pub fn again(s: Search, outcome: anytype) void {
    s.of.?.again(failureOf(outcome));
}

pub fn report(s: Search, case: []const u8) u8 {
    const of = s.of.?;
    var buf: [1024]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(std.Io.Threaded.global_single_threaded.io(), &buf);
    of.report(case, &stderr.interface) catch {};
    stderr.interface.flush() catch {};
    of.deinit();
    gpa.destroy(of);
    return 1;
}

pub fn field(r: Record, name: []const u8) ?[]const u8 {
    return r.r.field(name);
}

pub fn recordHeader(r: Record, name: []const u8) ?[]const u8 {
    return r.r.header(name);
}

pub fn status(r: Record) u16 {
    return r.r.status;
}

pub fn body(r: Record) []const u8 {
    return r.r.body;
}
