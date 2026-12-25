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

//! Ends each handler of a spec with the innermost form with a body around
//! its `on` (KWSPEC design §6.4).
//!
//! An `on` expands to `(setf ex (kwspec:with-handler ex ...))`
//! (src/kwspec.dfl), so its handler lasts as long as the `ex` it sets. The
//! bodies of kwspec's macros bind one of their own; DFL's forms do not, so
//! each with an `on` in it is given one here, `(let ((ex kwspec:executor ex))
//! ...)`, and a form with none is left as it is:
//!
//! - around the form for a `let`, a `var`, a `with` (whose cleanups run with
//!   the handlers of its body) and a `progn`;
//! - around each branch of an `if` and each clause of a `cond`, a `when`, an
//!   `unless`, a `typecase` and a `catch`;
//! - around the body of a loop, so that a handler ends with its iteration.
//!
//! An `on` that is in such a form but in none of its bodies (a test, what is
//! looped over) ends with the form. One in a lambda is refused.

const std = @import("std");
const dfl = @import("dfl");
const channels = @import("channels.zig");
const form = @import("form.zig");
const Parser = dfl.Parser;
const Node = Parser.Node;
const Module = dfl.Resolver.PreparedModule;

const in_lambda: dfl.Resolver.Diagnostic.Kind = .{ .extension = &.{ .name = "on_in_lambda", .description = "an `on` in a lambda, for the channel" } };

/// DFL's loops, which it reads as calls, and where the body of each starts
/// among its arguments.
const loops = std.StaticStringMap(usize).initComptime(.{
    .{ "foreach", 1 }, .{ "map", 1 },    .{ "filter", 1 },    .{ "while", 1 },
    .{ "until", 1 },   .{ "reduce", 1 }, .{ "fold-left", 2 },
});

/// The threading forms that give each step its first argument, which is not
/// among those written.
const thread_first = std.StaticStringMap(void).initComptime(.{
    .{ "-->", {} }, .{ "thread-first", {} }, .{ "-some->", {} }, .{ "thread-first-if", {} },
});

const Walk = struct {
    a: std.mem.Allocator,
    module: *Module,
    refused: std.ArrayList(form.Refused) = .empty,
    lambda_depth: usize = 0,

    const Error = error{OutOfMemory};
    /// The `ex` an `on` sets, when no form the walk has left ends it.
    const Open = ?Parser.RefNode;

    fn all(w: *Walk, nodes: []Node) Error!Open {
        var found: Open = null;
        for (nodes) |*node| keep(&found, try w.walk(node));
        return found;
    }

    /// Walk `node`, a form of a body, and end in it what is to end in it.
    fn walk(w: *Walk, node: *Node) Error!Open {
        const found: Open = switch (node.*) {
            .function_call => |*call| found: {
                var found = try w.callForm(call, false);
                if (loops.has(w.module.function_table.get(call.name))) break :found found;
                keep(&found, try w.installed(node));
                return found;
            },
            .let => |*let| try w.letForm(let),
            .progn => |*progn| try w.all(progn.body),
            .cond => |*cond| found: {
                var found: Open = null;
                for (cond.conditions) |clause| {
                    keep(&found, try w.walk(clause.left));
                    try w.branch(clause.right);
                }
                break :found found;
            },
            .typecase => |*typecase| found: {
                const found = try w.walk(typecase.subject);
                for (typecase.clauses) |*clause| clause.body = try w.body(clause.body);
                try w.branch(typecase.default);
                break :found found;
            },
            .catch_form => |*c| found: {
                const found = try w.walk(c.expr);
                for (c.clauses) |clause| try w.branch(clause.value);
                break :found found;
            },
            .lambda => |*lambda| {
                w.lambda_depth += 1;
                defer w.lambda_depth -= 1;
                return w.all(lambda.body);
            },
            .cons => |*cons| {
                var found = try w.walk(cons.left);
                keep(&found, try w.walk(cons.right));
                return found;
            },
            .keyword_ref => |*keyword| return w.walk(keyword.value),
            else => return null,
        };
        if (found) |ex| node.* = try w.own(try w.a.dupe(Node, &.{node.*}), ex);
        return null;
    }

    /// The arguments of `call`, and its body when it is a loop. `threaded`: it
    /// is a step that is given its first argument.
    fn callForm(w: *Walk, call: *Parser.FunctionCallNode, threaded: bool) Error!Open {
        const name = w.module.function_table.get(call.name);
        const given = @intFromBool(threaded);
        const start = if (loops.get(name)) |at| @min(call.params.len, at - given) else call.params.len;
        var found: Open = null;
        for (call.params[0..start], 0..) |*param, i| {
            const step = i + given > 0 and param.* == .function_call and thread_first.has(name);
            // A step must stay a call.
            keep(&found, if (step) try w.callForm(&param.function_call, true) else try w.walk(param));
        }
        if (start < call.params.len) {
            const body_forms = try w.body(call.params[start..]);
            call.params = try std.mem.concat(w.a, Node, &.{ call.params[0..start], body_forms });
        }
        return found;
    }

    /// A `let`, a `var` or a `with`. What it binds as `ex` itself ends the
    /// handlers of what comes after that binding.
    fn letForm(w: *Walk, let: *Parser.LetNode) Error!Open {
        var found: Open = null;
        for (let.bindings, 0..) |binding, i| keep(&found, unbound(let.bindings[0..i], try w.walk(binding.value)));
        // One that is all of the body ends with it: one executor does for
        // both, but for a cleanup, which runs between the two ends.
        const nested = let.cleanups.len == 0 and let.body.len == 1 and let.body[0] == .let;
        var inner = if (nested) try w.letForm(&let.body[0].let) else try w.all(let.body);
        for (let.cleanups) |cleanup| keep(&inner, try w.walk(cleanup.value));
        // The body of a `var` may start with what it binds the name to.
        keep(&found, if (let.var_form) inner else unbound(let.bindings, inner));
        return found;
    }

    fn unbound(bindings: []const Parser.LetBindingNode, open: Open) Open {
        const ex = open orelse return null;
        for (bindings) |binding| if (binding.name == ex.symbol_id) return null;
        return ex;
    }

    /// A branch or a clause, one form.
    fn branch(w: *Walk, node: *Node) Error!void {
        if (try w.walk(node)) |ex| node.* = try w.own(try w.a.dupe(Node, &.{node.*}), ex);
    }

    /// The forms of a body, in one with an executor of its own when an `on`
    /// among them needs it.
    fn body(w: *Walk, nodes: []Node) Error![]Node {
        const ex = try w.all(nodes) orelse return nodes;
        return w.a.dupe(Node, &.{try w.own(nodes, ex)});
    }

    /// `(let ((ex kwspec:executor ex)) NODE...)`.
    fn own(w: *Walk, nodes: []Node, ex: Parser.RefNode) Error!Node {
        const loc = dfl.Resolver.nodeLoc(&nodes[0]);
        const parts = try w.a.dupe(Node, &.{
            .{ .ref = .{ .loc = loc, .symbol_id = try w.module.symbol_table.add("kwspec:executor") } },
            .{ .ref = .{ .loc = loc, .symbol_id = ex.symbol_id } },
        });
        const bindings = try w.a.dupe(Parser.LetBindingNode, &.{.{ .loc = loc, .at = loc, .name = ex.symbol_id, .type = &parts[0], .value = &parts[1] }});
        return .{ .let = .{ .loc = loc, .bindings = bindings, .body = nodes } };
    }

    /// The `ex` `node` sets when it is what an `on` expands to. In a lambda it
    /// is refused, and only that `ex` is left of it: DFL has errors of its own
    /// for the rest (what it assigns, raises and does), which say less.
    fn installed(w: *Walk, node: *Node) Error!Open {
        const call = &node.function_call;
        if (call.params.len != 2 or call.params[0] != .ref or call.params[1] != .function_call) return null;
        if (!std.mem.eql(u8, w.module.function_table.get(call.name), "setf")) return null;
        const handler = &call.params[1].function_call;
        if (!std.mem.eql(u8, channels.functionOf(w.module, handler) orelse return null, "with-handler")) return null;
        if (w.lambda_depth == 0) return call.params[0].ref;
        const channel = if (handler.params.len > 2 and handler.params[2] == .string) handler.params[2].string.value else "";
        try w.refused.append(w.a, .{ .loc = handler.loc, .problem = .{
            .kind = in_lambda,
            .name = channel,
            .detail = "a handler ends with the form of the spec its `on` is in, and a lambda is none, as it may run at any time: write the `on` outside of it",
        } });
        node.* = call.params[0];
        return null;
    }
};

fn keep(found: *Walk.Open, more: Walk.Open) void {
    found.* = found.* orelse more;
}

/// Give each form of `spec` that ends a handler an executor of its own. What
/// is refused.
pub fn scope(a: std.mem.Allocator, module: *Module, spec: *form.Payload) ![]const form.Refused {
    var w: Walk = .{ .a = a, .module = module };
    // Its body is the `let` form.zig makes, which binds `ex`.
    _ = try w.all(spec.function.function_definition.body);
    return w.refused.items;
}
