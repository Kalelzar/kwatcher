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

/// Each `respond-recorded` of the functions of `module` and of `forms`, whose
/// calls it gives the NAME.
pub fn read(a: std.mem.Allocator, module: *Module, forms: []const *form.Payload) error{OutOfMemory}![]const Named {
    var w: Walk = .{ .a = a, .module = module };
    try w.in(module.functions);
    try w.in(module.methods);
    try w.in(module.variables);
    try w.in(module.constants);
    for (forms) |p| try w.in(p.function);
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

/// The fixtures that `named` names, each once, with the hash that its line in
/// the index has; and what is refused, as it has none.
pub fn check(a: std.mem.Allocator, io: std.Io, named: []const Named) error{OutOfMemory}!struct { fixtures: []const form.Fixture, refused: []const form.Refused } {
    if (named.len == 0) return .{ .fixtures = &.{}, .refused = &.{} };
    const text: ?[]const u8 = std.Io.Dir.cwd().readFileAlloc(io, index, a, .unlimited) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        // `dfl` takes it for absent too.
        else => null,
    };
    var fixtures: std.ArrayList(form.Fixture) = .empty;
    var refused: std.ArrayList(form.Refused) = .empty;
    next: for (named) |n| {
        for (fixtures.items) |f| if (std.mem.eql(u8, f.name, n.name)) continue :next;
        if (lineOf(text orelse "", n.name)) |blake3| {
            try fixtures.append(a, .{ .name = n.name, .blake3 = blake3 });
            continue;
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

/// The BLAKE3 hash of the line that `text`, an index, has for `name`; null when
/// it has none, or one that is cut short. A checkout may have made its line
/// ends CR LF.
fn lineOf(text: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const of, const blake3 = std.mem.cutScalar(u8, std.mem.trimEnd(u8, line, "\r"), '\t') orelse continue;
        if (std.mem.eql(u8, of, name) and blake3.len == 64 and std.mem.findNone(u8, blake3, "0123456789abcdef") == null) return blake3;
    }
    return null;
}
