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

//! The code of the registry (KWSPEC design §3.5) and of each CONFIG (§4.2),
//! built in the merged program: it names functions of modules the module it
//! is in does not require, `std:json:encode` and those of src/kwspec/main.dfl,
//! so each name is written here whole.
//!
//! A `NAME%settings` is a chain of
//!
//!   (kwspec:main:with-setting SETTINGS "PATH" (NAME%json-K))
//!
//! over `(kwspec:main:no-settings)`, in the CONFIG's order. Each function of
//! a spec's CONFIG takes the spec's arguments, and gives them on. For the K-th
//! setting, `NAME%value-K` is its VALUE and `NAME%json-K` its JSON text.
//! `std:json:encode` takes its type from the static type of its argument,
//! which DFL has for no untyped number (a call that returns a float
//! literal, `(if C 1 2)`): so `NAME%json-K` is provisional until the
//! VALUE's type is checked (`encoded`). A suite's `main` is
//!
//!   (kwspec:main:run args (SUITE) #'SUITE%config ENTRIES CASES
//!                    INTEGRATION INVARIANTS
//!                    (kwspec:main:audience-of HOLDOUT "REPORT-HOLDOUT"
//!                    INTEGRATION "REPORT-INTEGRATION") "MODULE")
//!
//! ENTRIES a chain of `(kwspec:main:with-entry ENTRIES "NAME" "DOC"
//! "FILE:LINE" GENERATED LIVE USES #'NAME%case)` over
//! `(kwspec:main:no-entries)`, GENERATED whether the spec has arguments, LIVE
//! whether one of them is a `kwspec:live`, USES a chain of
//! `(kwspec:main:with-use USES "NAME")` over `(kwspec:main:no-uses)`, of the
//! specs it has a `use` of (use.zig). `NAME%case` is gen.zig's.
//! INTEGRATION is whether the suite is `:integration`.
//! INVARIANTS is one of `(kwspec:main:with-invariant INVARIANTS "NAME" "DOC"
//! "FILE:LINE" #'NAME%run)` over `(kwspec:main:no-invariants)`. Then comes
//! what the suite's options say of its reports (§2.3), those that are not given
//! as their defaults, and the module the suite is in, which tells its package.
//! Before it is a `(kwspec:main:fixture "NAME")` for each fixture that the
//! program names (fixtures.zig).

const std = @import("std");
const dfl = @import("dfl");
const form = @import("form.zig");
const Parser = dfl.Parser;
const Node = Parser.Node;
const SrcLoc = Parser.SrcLoc;
const Module = dfl.Resolver.PreparedModule;

/// The modules whose functions the code built here calls, which the module it
/// is in may not require.
pub const needed = [_][]const u8{ "kwspec:main", "std:json" };

/// A spec or an invariant of the registry, and where its form is.
pub const Spec = struct { payload: *const form.Payload, loc: SrcLoc };

const Code = struct {
    a: std.mem.Allocator,
    module: *Module,

    fn call(c: Code, loc: SrcLoc, name: []const u8, params: []const Node) !Node {
        return .{ .function_call = .{ .loc = loc, .name = try c.module.function_table.add(name), .params = try c.a.dupe(Node, params) } };
    }

    /// A string of the bytes `text`.
    fn string(loc: SrcLoc, text: []const u8) Node {
        return .{ .string = .{ .loc = loc, .value = text } };
    }

    fn symbol(c: Code, loc: SrcLoc, id: u64) Node {
        _ = c;
        return .{ .ref = .{ .loc = loc, .symbol_id = id } };
    }

    /// `#'NAME` of the function `of` defines, its name ending in `suffix`.
    fn reference(c: Code, loc: SrcLoc, of: Node, suffix: []const u8) !Node {
        return .{ .func_ref = .{ .loc = loc, .symbol_id = try c.module.function_table.add(try c.a.print("{s}{s}", .{ c.nameOf(of), suffix })) } };
    }

    /// The name of the function `of` defines, its module's path included.
    fn nameOf(c: Code, of: Node) []const u8 {
        return c.module.function_table.get(of.function_definition.name);
    }

    /// The name of the function `NAME%KIND-K` of the K-th setting of
    /// `payload`'s CONFIG.
    fn ofSetting(c: Code, payload: *const form.Payload, kind: []const u8, k: usize) ![]const u8 {
        return c.a.print("{s}%{s}-{d}", .{ c.nameOf(payload.function), kind, k });
    }

    /// The arguments of `payload`'s spec, as each function of its CONFIG has
    /// them.
    fn arguments(c: Code, payload: *const form.Payload, loc: SrcLoc) ![]const Node {
        const params = payload.configure.function_definition.arglist.arg;
        const out = try c.a.alloc(Node, params.len);
        for (params, out) |param, *node| node.* = c.symbol(loc, param.value.arg.name);
        return out;
    }

    /// A function `name` of the arguments of `payload`'s spec, whose body is
    /// `body`, at `loc`.
    fn thunk(c: Code, payload: *const form.Payload, name: []const u8, body: Node, loc: SrcLoc) !Parser.FunctionDefinitionNode {
        var out = payload.configure.function_definition;
        out.name = try c.module.function_table.add(name);
        out.loc = loc;
        out.body = try c.a.dupe(Node, &.{body});
        return out;
    }
};

fn boolean(value_: bool) Node {
    return if (value_) .{ .t = .{} } else .{ .f = .{} };
}

/// `NAME%value-K`, the VALUE of the K-th setting of `payload`'s CONFIG: the
/// user's code, checked as such.
pub fn value(a: std.mem.Allocator, module: *Module, payload: *const form.Payload, k: usize, setting: form.Setting) !Parser.FunctionDefinitionNode {
    const c: Code = .{ .a = a, .module = module };
    return c.thunk(payload, try c.ofSetting(payload, "value", k), setting.value, setting.loc);
}

/// `NAME%json-K` around `text`: its provisional and its final form return
/// what `kwspec:main:json-text` does, as DFL wants of the two.
fn jsonText(c: Code, payload: *const form.Payload, k: usize, text: Node, loc: SrcLoc) !Parser.FunctionDefinitionNode {
    return c.thunk(payload, try c.ofSetting(payload, "json", k), try c.call(loc, "kwspec:main:json-text", &.{text}), loc);
}

/// `NAME%json-K` as stage 1 emits it: no more than its return type.
pub fn json(a: std.mem.Allocator, module: *Module, payload: *const form.Payload, k: usize, setting: form.Setting) !Parser.FunctionDefinitionNode {
    const c: Code = .{ .a = a, .module = module };
    return jsonText(c, payload, k, Code.string(setting.loc, ""), setting.loc);
}

/// `NAME%json-K` as stage 2 finalises it:
/// `(let ((MODULE:value% (NAME%value-K))) (std:json:encode MODULE:value%))`,
/// whose binding takes what the checker knows of the call, an intrinsic's
/// result included; or, where `encoder` names one of src/kwspec/main.dfl,
/// `(ENCODER (NAME%value-K))`.
pub fn encoded(a: std.mem.Allocator, module: *Module, payload: *const form.Payload, k: usize, setting: form.Setting, encoder: ?[]const u8) !Parser.FunctionDefinitionNode {
    const c: Code = .{ .a = a, .module = module };
    const loc = setting.loc;
    const given = try c.call(loc, try c.ofSetting(payload, "value", k), try c.arguments(payload, loc));
    if (encoder) |function| return jsonText(c, payload, k, try c.call(loc, function, &.{given}), loc);
    const name = try module.symbol_table.add(try a.print("{s}:value%", .{payload.module}));
    const bound = try a.create(Node);
    bound.* = given;
    const bindings = try a.dupe(Parser.LetBindingNode, &.{.{ .loc = loc, .at = loc, .name = name, .value = bound }});
    const body = try a.dupe(Node, &.{try c.call(loc, "std:json:encode", &.{c.symbol(loc, name)})});
    return jsonText(c, payload, k, .{ .let = .{ .loc = loc, .bindings = bindings, .body = body } }, loc);
}

/// `NAME%settings`, of the CONFIG of `payload`, whose form is at `loc`.
pub fn settings(a: std.mem.Allocator, module: *Module, payload: *const form.Payload, config: []const form.Setting, loc: SrcLoc) !Parser.FunctionDefinitionNode {
    const c: Code = .{ .a = a, .module = module };
    var chain = try c.call(loc, "kwspec:main:no-settings", &.{});
    for (config, 0..) |setting, k| chain = try c.call(loc, "kwspec:main:with-setting", &.{
        chain,
        Code.string(setting.loc, setting.path),
        try c.call(setting.loc, try c.ofSetting(payload, "json", k), try c.arguments(payload, setting.loc)),
    });
    return c.thunk(payload, try a.print("{s}%settings", .{c.nameOf(payload.function)}), chain, loc);
}

/// The `main` of the program whose suite is `suite`, whose specs are `specs`
/// and whose invariants are `invariants`.
pub fn main(a: std.mem.Allocator, module: *Module, suite: *const form.Payload, specs: []const Spec, invariants: []const Spec, loc: SrcLoc) !Parser.FunctionDefinitionNode {
    const c: Code = .{ .a = a, .module = module };
    const kind = suite.what.suite;
    var entries = try c.call(loc, "kwspec:main:no-entries", &.{});
    for (specs) |spec| {
        const p = spec.payload;
        var uses = try c.call(spec.loc, "kwspec:main:no-uses", &.{});
        for (p.uses) |used| uses = try c.call(spec.loc, "kwspec:main:with-use", &.{ uses, Code.string(spec.loc, used.name) });
        entries = try c.call(spec.loc, "kwspec:main:with-entry", &.{
            entries,
            Code.string(spec.loc, p.name),
            Code.string(spec.loc, p.function.function_definition.docstring),
            Code.string(spec.loc, try a.print("{s}:{d}", .{ p.file, spec.loc.line })),
            boolean(p.what.spec.args.len > 0),
            boolean(for (p.what.spec.args) |arg| {
                if (arg.live != null) break true;
            } else false),
            uses,
            .{ .func_ref = .{ .loc = spec.loc, .symbol_id = try module.function_table.add(p.case) } },
        });
    }
    var held = try c.call(loc, "kwspec:main:no-invariants", &.{});
    for (invariants) |invariant| {
        const p = invariant.payload;
        held = try c.call(invariant.loc, "kwspec:main:with-invariant", &.{
            held,
            Code.string(invariant.loc, p.name),
            Code.string(invariant.loc, p.function.function_definition.docstring),
            Code.string(invariant.loc, try a.print("{s}:{d}", .{ p.file, invariant.loc.line })),
            try c.reference(invariant.loc, p.function, "%run"),
        });
    }
    var out = suite.entry.function_definition;
    out.loc = loc;
    const body = try a.alloc(Node, suite.fixtures.len + 1);
    for (suite.fixtures, body[0..suite.fixtures.len]) |name, *node| node.* = try c.call(loc, "kwspec:main:fixture", &.{Code.string(loc, name)});
    // The body it was parsed with is its parameter alone.
    body[suite.fixtures.len] = try c.call(loc, "kwspec:main:run", &.{
        out.body[0],
        try c.call(loc, c.nameOf(suite.function), &.{}),
        try c.reference(loc, suite.function, "%config"),
        entries,
        .{ .integral = .{ .loc = loc, .value = try a.print("{d}", .{kind.casesOfSpec()}) } },
        boolean(kind.integration),
        held,
        try c.call(loc, "kwspec:main:audience-of", &.{
            boolean(kind.holdout),
            Code.string(loc, @tagName(kind.report_holdout orelse .count)),
            boolean(kind.integration),
            Code.string(loc, @tagName(kind.report_integration orelse .full)),
        }),
        Code.string(loc, suite.module),
    });
    out.body = body;
    return out;
}
