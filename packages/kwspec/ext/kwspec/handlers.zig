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
//!
//! `-->` and `->>` put each value into the next step, a loop's body too, so
//! they are first made the nested calls DFL makes of them. A step of a
//! `-some->` or a `-some>>` has to stay a call, so one whose handler could end
//! where it is to only in another shape is refused. What reads the executor is
//! told by what its names are bound to, once DFL has bound them (`endsEarly`).
//!
//! The handlers a `use` (use.zig) hands on end with none of these forms, but
//! with the body of the spec (§14.2). A `use` is refused in a lambda too, and
//! so is a `verify`, which runs a state as a `use` does a spec.

const std = @import("std");
const dfl = @import("dfl");
const channels = @import("channels.zig");
const form = @import("form.zig");
const use = @import("use.zig");
const Parser = dfl.Parser;
const Node = Parser.Node;
const Module = dfl.Resolver.PreparedModule;
const IrNode = dfl.Ir.IrNode;
const EnvObject = dfl.Resolver.Resolver.Environment.EnvObject;

const in_lambda: dfl.Resolver.Diagnostic.Kind = .{ .extension = &.{ .name = "on_in_lambda", .description = "an `on` in a lambda, for the channel" } };
const use_in_lambda: dfl.Resolver.Diagnostic.Kind = .{ .extension = &.{ .name = "use_in_lambda", .description = "a `use` in a lambda, of the spec" } };
const verify_in_lambda: dfl.Resolver.Diagnostic.Kind = .{ .extension = &.{ .name = "verify_in_lambda", .description = "a `verify` in a lambda, of the contract" } };
const in_step: dfl.Resolver.Diagnostic.Kind = .{ .extension = &.{ .name = "on_in_step", .description = "an `on` in an argument of a step that may loop, for the channel" } };
const before_value: dfl.Resolver.Diagnostic.Kind = .{ .extension = &.{ .name = "on_before_value", .description = "an `on` in the body of a step, before what is threaded to its end, for the channel" } };

/// DFL's loops, which it reads as calls, and where the body of each starts
/// among its arguments.
const loops = std.StaticStringMap(usize).initComptime(.{
    .{ "foreach", 1 }, .{ "map", 1 },    .{ "filter", 1 },    .{ "while", 1 },
    .{ "until", 1 },   .{ "reduce", 1 }, .{ "fold-left", 2 },
});

/// The threading forms that put the value before each step into its call, and
/// whether that is as its first argument (or its last).
const threads = std.StaticStringMap(bool).initComptime(.{
    .{ "-->", true },  .{ "thread-first", true },
    .{ "->>", false }, .{ "thread-last", false },
});

/// Those that stop at nil: the value is bound before the step, whose call is
/// given the binding.
const nil_threads = std.StaticStringMap(bool).initComptime(.{
    .{ "-some->", true },  .{ "thread-first-if", true },
    .{ "-some>>", false }, .{ "thread-last-if", false },
});

/// Whether `name` is a threading form that stops at nil.
pub fn stopsAtNil(name: []const u8) bool {
    return nil_threads.has(name);
}

/// Whether the steps of the threading form `name` are written without their
/// first argument, which is the value before them. Not of a `-->`, which
/// `unthreaded` takes apart.
pub fn givesFirst(name: []const u8) bool {
    return nil_threads.get(name) orelse false;
}

/// What a call binds in its arguments from the `from`th on: `it`, and `acc`
/// too in a fold.
pub const Bound = struct { from: usize, acc: bool = false };

/// What a call of `name` binds; null for none, as of a `while`.
pub fn binds(name: []const u8) ?Bound {
    if (std.mem.eql(u8, name, "-|>") or std.mem.eql(u8, name, "thread-with")) return .{ .from = 1 };
    if (std.mem.eql(u8, name, "while") or std.mem.eql(u8, name, "until")) return null;
    const from = loops.get(name) orelse return null;
    return .{ .from = from, .acc = std.mem.eql(u8, name, "reduce") or std.mem.eql(u8, name, "fold-left") };
}

/// `call`, or when it is a `-->` or a `->>` the calls it stands for.
pub fn unthreaded(a: std.mem.Allocator, module: *Module, call: Parser.FunctionCallNode) error{OutOfMemory}!Parser.FunctionCallNode {
    var w: Walk = .{ .a = a, .module = module };
    var node: Node = .{ .function_call = call };
    while (try w.nest(&node)) {}
    return node.function_call;
}

/// What an `on` expands to: the `ex` it sets, and what a refusal names.
const On = struct { ex: Parser.RefNode, loc: Parser.SrcLoc, channel: []const u8 };

const Walk = struct {
    a: std.mem.Allocator,
    module: *Module,
    refused: std.ArrayList(form.Refused) = .empty,
    /// Those refused only if `endsEarly`: number N is that of the executor
    /// given to the body it is in.
    early: std.ArrayList(form.Refused) = .empty,
    lambda_depth: usize = 0,

    const Error = error{OutOfMemory};
    /// An `on` that no form the walk has left ends.
    const Open = ?On;

    fn all(w: *Walk, nodes: []Node) Error!Open {
        var found: Open = null;
        for (nodes) |*node| keep(&found, try w.walk(node));
        return found;
    }

    /// Walk `node`, a form of a body, and end in it what is to end in it.
    fn walk(w: *Walk, node: *Node) Error!Open {
        while (try w.nest(node)) {}
        const found: Open = switch (node.*) {
            .function_call => |*call| found: {
                var found = try w.callForm(call, null);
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
        if (found) |on| node.* = try w.own(try w.a.dupe(Node, &.{node.*}), on, 0);
        return null;
    }

    /// Make `node`, a `-->` or a `->>`, the calls it stands for, as DFL does
    /// (`threadStepAst` in its resolver.zig); false when it is none, or has
    /// only a value and a step that is no call, which is left to DFL.
    fn nest(w: *Walk, node: *Node) Error!bool {
        if (node.* != .function_call) return false;
        const thread = node.function_call;
        const first = threads.get(w.module.function_table.get(thread.name)) orelse return false;
        const written = thread.params;
        if (written.len < 2 or (written.len == 2 and written[1] != .function_call)) return false;
        var value = written[0];
        var value_loc = argLoc(&thread, 0);
        for (written[1..], 1..) |step, i| {
            const step_loc = argLoc(&thread, i);
            var call: Parser.FunctionCallNode = .{ .loc = thread.loc, .name = thread.name, .params = undefined };
            if (step == .function_call) {
                call = step.function_call;
                const at = if (first) 0 else call.params.len;
                // Where a fold's sequence is written, too, when that is `value`.
                if (call.step_locs.len > 0 or (first and call.acc != null))
                    call.step_locs = try std.mem.concat(w.a, Parser.SrcLoc, if (first) &.{ &.{value_loc}, call.step_locs } else &.{ call.step_locs, &.{value_loc} });
                call.params = try std.mem.concat(w.a, Node, &.{ call.params[0..at], &.{value}, call.params[at..] });
                call.ignore = try w.a.dupe(Parser.IgnoreNode, call.ignore);
                if (first) for (call.ignore) |*item| {
                    item.before_param += 1;
                };
            } else {
                call.params = try w.a.dupe(Node, &.{ value, step });
                call.step_locs = try w.a.dupe(Parser.SrcLoc, &.{ value_loc, step_loc });
            }
            value = .{ .function_call = call };
            value_loc = step_loc;
        }
        node.* = value;
        return true;
    }

    /// Where argument `i` of `thread` is written; a literal has no `loc`.
    fn argLoc(thread: *const Parser.FunctionCallNode, i: usize) Parser.SrcLoc {
        const loc = dfl.Resolver.nodeLoc(&thread.params[i]);
        return if (loc.line == 0 and i < thread.step_locs.len) thread.step_locs[i] else loc;
    }

    /// The arguments of `call`, and its body when it is a loop. `given`:
    /// whether what it is given besides, as a step, is its first argument or
    /// its last.
    fn callForm(w: *Walk, call: *Parser.FunctionCallNode, given: ?bool) Error!Open {
        const name = w.module.function_table.get(call.name);
        const before = @intFromBool(given orelse false);
        const start = if (loops.get(name)) |at| @min(call.params.len, at - before) else call.params.len;
        const plain = threads.has(name);
        const first = nil_threads.get(name) orelse threads.get(name);
        var found: Open = null;
        for (call.params[0..start], 0..) |*param, i| {
            const step = if (first != null and i + before > 0 and param.* == .function_call) &param.function_call else null;
            // A step must stay a call, so it cannot be given an executor.
            const open = (if (step) |step_call| try w.callForm(step_call, first) else try w.walk(param)) orelse continue;
            // What a `-->` or a `->>` has in a step goes into those after it.
            const looped = (step != null and loops.has(w.module.function_table.get(step.?.name))) or
                (plain and for (call.params[i + 1 ..]) |*later| {
                    if (w.loopsOver(later, first.?)) break true;
                } else false);
            if (looped)
                try w.refuse(in_step, open, "the handler would not end with the form around it: write the `on` before the threading form")
            else
                keep(&found, open);
        }
        if (start < call.params.len) if (try w.all(call.params[start..])) |on| {
            var number: u32 = 0;
            if (given == false) {
                try w.early.append(w.a, refusal(before_value, on, "the handler would end before that, which reads the handlers in force: write it in the body"));
                number = @intCast(w.early.items.len);
            }
            const scoped = try w.own(call.params[start..], on, number);
            call.params = try std.mem.concat(w.a, Node, &.{ call.params[0..start], &.{scoped} });
        };
        return found;
    }

    /// Whether what a threading form puts into `step`, as its first argument
    /// or its last, is then in a loop.
    fn loopsOver(w: *Walk, step: *const Node, first: bool) bool {
        if (step.* != .function_call) return false;
        const call = &step.function_call;
        const name = w.module.function_table.get(call.name);
        if (loops.has(name)) return true;
        // The first argument of a `-->` or a `->>` goes into each of its
        // steps; the last is its last step.
        const inner = threads.get(name) orelse return false;
        if (!first) return false;
        for (call.params) |*param| if (w.loopsOver(param, inner)) return true;
        return false;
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
        const on = open orelse return null;
        for (bindings) |binding| if (binding.name == on.ex.symbol_id) return null;
        return on;
    }

    /// A branch or a clause, one form.
    fn branch(w: *Walk, node: *Node) Error!void {
        if (try w.walk(node)) |on| node.* = try w.own(try w.a.dupe(Node, &.{node.*}), on, 0);
    }

    /// The forms of a body, in one with an executor of its own when an `on`
    /// among them needs it.
    fn body(w: *Walk, nodes: []Node) Error![]Node {
        const on = try w.all(nodes) orelse return nodes;
        return w.a.dupe(Node, &.{try w.own(nodes, on, 0)});
    }

    /// `(let ((ex kwspec:executor ex)) NODE...)`. Its `ex` is written nowhere,
    /// so the empty place of its name holds `number`, for `endsEarly` to know
    /// it by; 0 for none.
    fn own(w: *Walk, nodes: []Node, on: On, number: u32) Error!Node {
        const loc = dfl.Resolver.nodeLoc(&nodes[0]);
        var name_loc = loc;
        name_loc.name_start_byte = number;
        name_loc.name_end_byte = number;
        const parts = try w.a.dupe(Node, &.{
            .{ .ref = .{ .loc = loc, .symbol_id = try w.module.symbol_table.add("kwspec:executor") } },
            .{ .ref = .{ .loc = loc, .symbol_id = on.ex.symbol_id } },
        });
        const bindings = try w.a.dupe(Parser.LetBindingNode, &.{.{ .loc = name_loc, .at = loc, .name = on.ex.symbol_id, .type = &parts[0], .value = &parts[1] }});
        return .{ .let = .{ .loc = loc, .bindings = bindings, .body = nodes } };
    }

    /// `node` when it is what an `on` expands to. In a lambda it
    /// is refused, and only that `ex` is left of it: DFL has errors of its own
    /// for the rest (what it assigns, raises and does), which say less.
    fn installed(w: *Walk, node: *Node) Error!Open {
        const call = &node.function_call;
        if (use.read(w.module, call)) |used| {
            // That of an `on` is in the function of its handler.
            if (w.lambda_depth == 0 or used.which == .contract) return null;
            try w.refused.append(w.a, .{ .loc = call.loc, .problem = switch (used.which) {
                .use => .{ .kind = use_in_lambda, .name = used.name(w.module), .detail = "the handlers of the spec are in force from then to the end of the one its `use` is in, and a lambda may run at any time: write the `use` outside of it" },
                .verify => .{ .kind = verify_in_lambda, .name = used.name(w.module), .detail = "the handlers of its state are in force from then to the end of the spec, and a lambda may run at any time: write the `verify` outside of it" },
                .contract => unreachable,
            } });
            node.* = try use.instead(w.a, w.module, call.loc, call.params);
            return null;
        }
        if (call.params.len != 2 or call.params[0] != .ref or call.params[1] != .function_call) return null;
        if (!std.mem.eql(u8, w.module.function_table.get(call.name), "setf")) return null;
        const handler = &call.params[1].function_call;
        if (!std.mem.eql(u8, channels.functionOf(w.module, handler) orelse return null, "with-handler")) return null;
        const on: On = .{
            .ex = call.params[0].ref,
            .loc = handler.loc,
            .channel = if (handler.params.len > 2 and handler.params[2] == .string) handler.params[2].string.value else "",
        };
        if (w.lambda_depth == 0) return on;
        try w.refuse(in_lambda, on, "a handler ends with the form of the spec its `on` is in, and a lambda is none, as it may run at any time: write the `on` outside of it");
        node.* = call.params[0];
        return null;
    }

    fn refuse(w: *Walk, kind: dfl.Resolver.Diagnostic.Kind, on: On, detail: []const u8) Error!void {
        try w.refused.append(w.a, refusal(kind, on, detail));
    }
};

fn refusal(kind: dfl.Resolver.Diagnostic.Kind, on: On, detail: []const u8) form.Refused {
    return .{ .loc = on.loc, .problem = .{ .kind = kind, .name = on.channel, .detail = detail } };
}

fn keep(found: *Walk.Open, more: Walk.Open) void {
    found.* = found.* orelse more;
}

/// Give each form of `spec` that ends a handler an executor of its own, and
/// note in it what is refused.
pub fn scope(a: std.mem.Allocator, module: *Module, spec: *form.Payload) !void {
    var w: Walk = .{ .a = a, .module = module };
    _ = try w.all(spec.function.function_definition.body);
    spec.refused = w.refused.items;
    spec.refused_early = w.early.items;
}

/// Whether, in `nodes`, forms of a spec as DFL resolved them, a form after the
/// body with the executor `number` (`own`), and so threaded there, names the
/// executor that one is a copy of: it is to have the handlers of that body.
/// DFL has bound each name by now, so an `ex` in what a form binds its own
/// `ex` to is the one around that form, whatever the form and the type are.
pub fn endsEarly(nodes: []const *IrNode, number: u32) bool {
    for (nodes, 1..) |node, next| {
        if (copiedBy(node, number)) |ex| return names(nodes[next..], ex);
        if (anyPart(node, number, endsEarly)) return true;
    }
    return false;
}

/// The executor that the one `number` is a copy of, when `node` is its `let`.
fn copiedBy(node: *const IrNode, number: u32) ?*const EnvObject {
    if (node.* != .let or node.let.bindings.items.len != 1) return null;
    const binding = node.let.bindings.items[0];
    const loc = binding.object.local.loc;
    if (loc.name_start_byte != number or loc.name_end_byte != number) return null;
    return if (binding.init.* == .ref) binding.init.ref.target else null;
}

fn names(nodes: []const *IrNode, object: *const EnvObject) bool {
    for (nodes) |node| {
        switch (node.*) {
            .ref => |ref| if (ref.target == object) return true,
            .assign => |assign| if (assign.target == object) return true,
            else => {},
        }
        if (anyPart(node, object, names)) return true;
    }
    return false;
}

/// Whether what the binding `name` holds, in the body `spec` as DFL resolved
/// it, reads what only the body knows: a local that is bound around it, or
/// which type a value of a union has. Nothing else in the spec has that name.
pub fn readsLocal(spec: []const *IrNode, name: u64) bool {
    return bindingReads(spec, .{ .spec = spec, .name = name });
}

fn bindingReads(nodes: []const *IrNode, sought: struct { spec: []const *IrNode, name: u64 }) bool {
    for (nodes) |node| {
        if (node.* == .let) for (node.let.bindings.items) |binding| {
            if (binding.object.local.name == sought.name) return readsOutside(&.{binding.init}, .{ .spec = sought.spec, .whole = binding.init });
        };
        if (anyPart(node, sought, bindingReads)) return true;
    }
    return false;
}

/// Whether `nodes`, parts of `in.whole`, which is in `in.spec`, read a local
/// that `in.whole` does not bind, or an argument of a union's type that a
/// `typecase` around `in.whole` has narrowed: the CONFIG, which has no such
/// `typecase`, would have the union. One that is narrowed to a trait has its
/// type there too.
fn readsOutside(nodes: []const *IrNode, in: struct { spec: []const *IrNode, whole: *IrNode }) bool {
    for (nodes) |node| {
        const read: ?*const EnvObject = switch (node.*) {
            .ref => |ref| ref.target,
            .assign => |assign| assign.target,
            else => null,
        };
        if (read) |target| {
            var object = target;
            while (narrows(&.{in.whole}, &object)) {}
            const own = object;
            while (narrows(in.spec, &object)) {}
            switch (object.*) {
                .local => if (!bindsObject(&.{in.whole}, object)) return true,
                .argument => |argument| if (object != own and (argument.atype.* == .type_union or argument.atype.* == .@"union")) return true,
                else => {},
            }
        }
        if (anyPart(node, in, readsOutside)) return true;
    }
    return false;
}

/// Whether `object` is what a clause of a `typecase` in `nodes` has for the
/// name it tests (a test for nil is one too), and then make it what that name
/// is bound to around the `typecase`.
fn narrows(nodes: []const *IrNode, object: **const EnvObject) bool {
    for (nodes) |node| {
        if (node.* == .typecase) if (node.typecase.subject_obj) |subject| {
            const shadowed = node.typecase.default_shadow == object.* or for (node.typecase.clauses.items) |clause| {
                if (clause.shadow == object.*) break true;
            } else false;
            if (shadowed) {
                object.* = subject;
                return true;
            }
        };
        if (anyPart(node, object, narrows)) return true;
    }
    return false;
}

fn bindsObject(nodes: []const *IrNode, object: *const EnvObject) bool {
    for (nodes) |node| {
        switch (node.*) {
            .let => |let| for (let.bindings.items) |binding| if (binding.object == object) return true,
            .foreach => |foreach| if (foreach.element == object) return true,
            else => {},
        }
        if (anyPart(node, object, bindsObject)) return true;
    }
    return false;
}

/// Whether `of` holds, with `with`, for one of the bodies and the operands
/// `node` is made of.
pub fn anyPart(node: *const IrNode, with: anytype, comptime of: fn ([]const *IrNode, @TypeOf(with)) bool) bool {
    switch (node.*) {
        .call => |call| return of(call.arguments.items, with),
        inline .keyword_arg, .narrow, .trait_test, .assign => |n| return of(&.{n.value}, with),
        .typecase => |typecase| {
            for (typecase.clauses.items) |clause| if (of(clause.body.items, with)) return true;
            if (typecase.default_body) |default| if (of(&.{default}, with)) return true;
            return of(&.{typecase.subject}, with);
        },
        .let => |let| {
            for (let.bindings.items) |binding| if (of(&.{binding.init}, with)) return true;
            return of(let.body.items, with) or of(let.cleanups.forms, with);
        },
        .cond => |cond| {
            for (cond.clauses.items) |clause| if (of(&.{clause.condition}, with) or of(&.{clause.value}, with)) return true;
            return false;
        },
        .foreach => |foreach| return of(&.{foreach.sequence}, with) or of(foreach.body.items, with),
        .@"while" => |loop| return of(&.{loop.condition}, with) or of(loop.body.items, with),
        .lambda => |lambda| return of(lambda.body.items, with),
        .@"catch" => |c| {
            for (c.clauses.items) |clause| if (of(&.{clause.value}, with)) return true;
            return of(&.{c.body}, with);
        },
        .block, .list => |forms| return of(forms.items, with),
        .struct_literal => |literal| return of(literal.fields.items, with),
        .ref, .func_ref, .anyint, .anyfloat, .string, .boolean, .nil => return false,
    }
}
