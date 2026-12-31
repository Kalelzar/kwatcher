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

//! The fixtures a program names (KWSPEC design §10.4): each
//! `(respond-recorded "NAME")` answers with `fixtures/NAME.kwrc` of the root
//! package, whose `fixtures/kwspec.fixtures` has a line for it,
//! `NAME<TAB>BLAKE3`, as the harness's `--capture` writes it. A NAME without
//! one does not compile, wherever in the program it is. package.dfl lists that
//! file in the extension's `(lockfiles ...)`, so what is read here is in the
//! keys of what is built.
//!
//! The macro `on` (src/kwspec.dfl) leaves the response as it is written, for
//! its place: `(kwspec::recorded (respond-recorded "NAME"))`. Here that becomes
//! `(kwspec::recorded "NAME")`.

const std = @import("std");
const dfl = @import("dfl");
const channels = @import("channels.zig");
const form = @import("form.zig");
const Parser = dfl.Parser;
const Module = dfl.Resolver.PreparedModule;

/// From the root package's directory, where `dfl` runs the compiler.
const dir = "fixtures";
const index = dir ++ "/kwspec.fixtures";

const no_fixture: dfl.Resolver.Diagnostic.Kind = .{ .extension = &.{ .name = "no_fixture", .description = "there is no fixture" } };

/// A `respond-recorded`, and where it is.
pub const Named = struct { name: []const u8, loc: Parser.SrcLoc };

/// Each `respond-recorded` of `module` and of `forms`, whose calls it gives the
/// NAME. All that has an expression in it is walked, as a lambda with an `on`
/// may be in any: DFL knows no function `respond-recorded`. One in a slot's
/// default is there twice, as the struct's JSON decoder has a copy of that.
pub fn read(a: std.mem.Allocator, module: *Module, forms: []const *form.Payload) error{OutOfMemory}![]const Named {
    var w: Walk = .{ .a = a, .module = module };
    try w.in(module.functions);
    try w.in(module.methods);
    try w.in(module.variables);
    try w.in(module.constants);
    try w.in(module.structs);
    try w.in(module.traits);
    try w.in(module.properties);
    for (forms) |p| {
        try w.in(p.function);
        for (p.config()) |setting| try w.in(setting.value);
        if (p.what == .contract) {
            try w.in(p.what.contract.holds);
            try w.in(p.what.contract.given);
        }
    }
    return w.named.items;
}

const Walk = struct {
    a: std.mem.Allocator,
    module: *Module,
    named: std.ArrayList(Named) = .empty,

    fn in(w: *Walk, part: anytype) error{OutOfMemory}!void {
        const Part = @TypeOf(part);
        switch (Part) {
            Parser.FunctionCallNode => if (try w.isRecorded(part)) return,
            // What no expression has in it, or no call.
            Parser.ExtensionNode, Parser.SrcLoc, Parser.IgnoreNode => return,
            else => {},
        }
        switch (@typeInfo(Part)) {
            .@"struct" => |s| inline for (s.field_names) |field| try w.in(@field(part, field)),
            .@"union" => |u| if (u.tag_type != null) switch (part) {
                inline else => |payload| try w.in(payload),
            },
            .optional => if (part) |payload| try w.in(payload),
            .pointer => |pointer| switch (pointer.size) {
                .one => if (@typeInfo(pointer.child) != .@"opaque" and @typeInfo(pointer.child) != .@"fn") try w.in(part.*),
                .slice => if (pointer.child != u8) for (part) |item| try w.in(item),
                else => {},
            },
            else => {},
        }
    }

    fn isRecorded(w: *Walk, call: Parser.FunctionCallNode) error{OutOfMemory}!bool {
        const name = channels.functionOf(w.module, &call) orelse return false;
        if (!std.mem.eql(u8, name, "recorded") or call.params.len != 1 or call.params[0] != .function_call) return false;
        const response = call.params[0].function_call;
        if (response.params.len != 1 or response.params[0] != .string) return false;
        const fixture = response.params[0].string.value;
        try w.named.append(w.a, .{ .name = fixture, .loc = response.loc });
        call.params[0] = .{ .string = .{ .loc = response.loc, .value = fixture } };
        return true;
    }
};

/// The fixtures that `named` names, each once; and what is refused, as the
/// index has no line for it, once at each place.
pub fn check(a: std.mem.Allocator, io: std.Io, named: []const Named) error{OutOfMemory}!struct { fixtures: []const []const u8, refused: []const form.Refused } {
    if (named.len == 0) return .{ .fixtures = &.{}, .refused = &.{} };
    const text: ?[]const u8 = std.Io.Dir.cwd().readFileAlloc(io, index, a, .unlimited) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        // `dfl` takes it for absent too.
        else => null,
    };
    var fixtures: std.ArrayList([]const u8) = .empty;
    var refused: std.ArrayList(form.Refused) = .empty;
    next: for (named, 0..) |n, i| {
        for (fixtures.items) |f| if (std.mem.eql(u8, f, n.name)) continue :next;
        if (hasLine(text orelse "", n.name)) {
            try fixtures.append(a, n.name);
            continue;
        }
        for (named, 0..) |other, k| {
            if (std.mem.eql(u8, other.name, n.name) and within(other.loc, n.loc) and (k < i or !within(n.loc, other.loc))) continue :next;
        }
        try refused.append(a, .{ .loc = n.loc, .problem = .{
            .kind = no_fixture,
            .name = try a.print(dir ++ "/{s}.kwrc", .{n.name}),
            .detail = try a.print("{s}: a `(passthrough :capture \"{s}\")` in an `:integration` suite captures it, when the DIR of its harness's `--capture` is this package's fixtures/", .{
                if (text == null) "the package has no " ++ index else index ++ " has no line for it", n.name,
            }),
        } });
    }
    return .{ .fixtures = fixtures.items, .refused = refused.items };
}

/// Whether `x` is a part of `y`, or the same. A response has no other in it, so
/// one that has is the copy in a decoder: its place is the whole `defstruct`.
fn within(x: Parser.SrcLoc, y: Parser.SrcLoc) bool {
    return std.mem.eql(u8, x.file, y.file) and y.start_byte <= x.start_byte and x.end_byte <= y.end_byte;
}

/// Whether `text`, an index, has a line for `name`, with a whole BLAKE3 hash:
/// the harness reads that when it starts, as `lineOf` in
/// host/kwspec/fixtures.zig, which has to take the same lines. A checkout may
/// have made its line ends CR LF.
fn hasLine(text: []const u8, name: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const of, const blake3 = std.mem.cutScalar(u8, std.mem.trimEnd(u8, line, "\r"), '\t') orelse continue;
        if (std.mem.eql(u8, of, name) and blake3.len == 64 and std.mem.findNone(u8, blake3, "0123456789abcdef") == null) return true;
    }
    return false;
}
