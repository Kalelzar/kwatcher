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

//! `(use SPEC [:ARG VALUE]...)` in a spec (KWSPEC design §14), which its
//! macro (src/kwspec.dfl) expands to
//!
//!   (kwspec::%use ex SITE #'SPEC [:ARG VALUE]...)
//!
//! a contract between the two: there is no function `%use`, so one that no
//! spec has does not compile. Here it becomes
//!
//!   (let ((GIVEN TYPE (kwspec::given [TYPE] VALUE))...)
//!     (with OUTER u32 (kwspec::using ex SITE "SPEC") :all (setf ex (kwspec::after-use ex OUTER))
//!       (catch (SPEC ex ARG...)
//!         (#t (progn (kwspec::raised ex) (kwspec::use-raised ex) (raise :spec-failed))))))
//!
//! a call of SPEC's function, whose value is the form's. The VALUEs are
//! evaluated as they are written, before the `use` begins: what fails in one
//! is no failure of SPEC. GIVEN and OUTER are names the program does not
//! have.
//!
//! - An argument that is not given becomes one of the spec the `use` is in,
//!   `SPEC.ARG`, and so is generated and made smaller with its own. One of
//!   SPEC that a `use` in SPEC left out does too, `SPEC.OTHER.ARG`.
//! - The settings of SPEC's CONFIG join those of the spec the `use` is in: the
//!   SUT has them all as it starts. A path may be set by one CONFIG only.
//!
//! A type of SPEC's arguments is read as SPEC's module reads it: another
//! module names it by an alias defined there, `SPEC%ARG%type`.
//!
//! The specs are done in the order they use each other, a used one first. All
//! of this is before DFL resolves the program, so what the types say of it
//! DFL reports, at the VALUE.

const std = @import("std");
const dfl = @import("dfl");
const channels = @import("channels.zig");
const form = @import("form.zig");
const handlers = @import("handlers.zig");
const Parser = dfl.Parser;
const Node = Parser.Node;
const SrcLoc = Parser.SrcLoc;
const Module = dfl.Resolver.PreparedModule;
const Kind = dfl.Resolver.Diagnostic.Kind;

fn kind(comptime name: []const u8, comptime description: []const u8) Kind {
    return .{ .extension = &.{ .name = name, .description = description } };
}

const kinds = struct {
    const unknown_spec = kind("unknown_spec", "a `use` of what is no spec of the program:");
    const unknown_argument = kind("unknown_argument", "a `use` gives an argument that the spec does not have:");
    const argument_twice = kind("argument_twice", "a `use` gives an argument twice:");
    const malformed_use = kind("malformed_use", "a `use` that is written wrong, of the spec");
    const use_cycle = kind("use_cycle", "a cycle of `use`s, of the spec");
    const config_conflict = kind("config_conflict", "a `use` joins two CONFIGs that set the path");
    const late_argument = kind("late_argument", "a CONFIG takes a value that is known only as the spec runs, of the argument");
};

/// What the macro expands to, read.
pub const Call = struct {
    ex: Parser.RefNode,
    site: Parser.StringNode,
    spec: Parser.FuncRefNode,
    /// Each `:ARG VALUE`, and what is none.
    args: []Node,

    /// The spec's name, without its module.
    pub fn name(c: Call, module: *const Module) []const u8 {
        return dfl.Resolver.lastComponent(module.function_table.get(c.spec.symbol_id));
    }
};

/// Whether `call` is a `use`.
fn isUse(module: *const Module, call: *const Parser.FunctionCallNode) bool {
    return std.mem.eql(u8, channels.functionOf(module, call) orelse return false, "%use");
}

/// `call` as a `use`; null when it is none, or a `-->` put its value first.
pub fn read(module: *const Module, call: *const Parser.FunctionCallNode) ?Call {
    if (!isUse(module, call) or call.params.len < 3) return null;
    if (call.params[0] != .ref or call.params[1] != .string or call.params[2] != .func_ref) return null;
    return .{ .ex = call.params[0].ref, .site = call.params[1].string, .spec = call.params[2].func_ref, .args = call.params[3..] };
}

/// Write out each `use` of the specs `specs`. What is refused is added to the
/// `refused` of the spec it is in. `whole`: whether these are all that the
/// program has, or one may have been refused as it was read.
pub fn lower(a: std.mem.Allocator, module: *Module, specs: []const *form.Payload, whole: bool) !void {
    const states = try a.alloc(Uses.State, specs.len);
    @memset(states, .new);
    var u: Uses = .{ .a = a, .module = module, .specs = specs, .states = states, .whole = whole };
    for (0..specs.len) |i| if (states[i] == .new) try u.spec(i);
}

/// `(NAME PARAM...)`.
fn callOf(a: std.mem.Allocator, module: *Module, loc: SrcLoc, name: []const u8, params: []const Node) error{OutOfMemory}!Node {
    return .{ .function_call = .{ .loc = loc, .name = try module.function_table.add(name), .params = try a.dupe(Node, params) } };
}

/// What stands for a `use` that is refused, of the operands `params`: a form
/// of any type, in which what they name is used, so that DFL has no error of
/// its own to report.
pub fn instead(a: std.mem.Allocator, module: *Module, loc: SrcLoc, params: []const Node) error{OutOfMemory}!Node {
    var body: std.ArrayList(Node) = .empty;
    for (params) |param| switch (param) {
        .keyword_ref => |keyword| try body.append(a, keyword.value.*),
        .func_ref, .string => {},
        else => try body.append(a, param),
    };
    // An error that a lambda may raise too.
    try body.append(a, try callOf(a, module, loc, "raise", &.{.{ .string = .{ .loc = loc, .value = "out-of-memory" } }}));
    return .{ .progn = .{ .loc = loc, .body = body.items } };
}

const Uses = struct {
    a: std.mem.Allocator,
    module: *Module,
    specs: []const *form.Payload,
    states: []State,
    whole: bool,
    /// The specs that are being done, each used by the one before it.
    open: std.ArrayList(usize) = .empty,

    const State = enum { new, open, done };
    const Error = error{OutOfMemory};

    fn spec(u: *Uses, i: usize) Error!void {
        u.states[i] = .open;
        try u.open.append(u.a, i);
        const p = u.specs[i];
        var w: Walk = .{ .u = u, .p = p };
        try w.all(p.function.function_definition.body);
        if (w.generated.items.len > 0) try w.addArguments();
        if (w.refused.items.len > 0) p.refused = try std.mem.concat(u.a, form.Refused, &.{ p.refused, w.refused.items });
        _ = u.open.pop();
        u.states[i] = .done;
    }

    /// The spec whose function is `id`.
    fn defined(u: *const Uses, id: u64) ?usize {
        return for (u.specs, 0..) |p, i| {
            if (p.function.function_definition.name == id) break i;
        } else null;
    }

    /// The spec that a function named `id` in the module `from` is of, read as
    /// DFL will read the name of its call (docs/dfl/spec/03, §3.2): also one
    /// written `PATH::NAME`, or with the path of `from` itself, and one of a
    /// module that `from` `:use`s. Whether it may be named so, and is the only
    /// one, DFL says.
    fn find(u: *const Uses, from: []const u8, id: u64) ?usize {
        if (u.defined(id)) |i| return i;
        const m = u.module;
        for (m.qualified_names) |q| {
            if (q.namespace != .function or q.id != id or !q.fallsBack() or !std.mem.eql(u8, q.module, from)) continue;
            if (u.defined(q.other)) |i| return i;
        }
        inline for (.{ m.functions, m.generics }) |definitions| for (definitions) |d| if (d.name == id) return null;
        const path, const name = std.mem.cutScalarLast(u8, m.function_table.get(id), ':') orelse return null;
        if (!std.mem.eql(u8, path, from)) return null;
        var hidden: ?usize = null;
        for (m.file_requires) |file| {
            const of = for (m.module_requires) |mr| {
                if (std.mem.eql(u8, mr.file, file.file)) break mr.module;
            } else continue;
            if (!std.mem.eql(u8, of, from)) continue;
            for (file.options, 0..) |options, r| if (options.use) for (u.specs, 0..) |p, i| {
                if (!std.mem.eql(u8, p.module, file.modules[r]) or !std.mem.eql(u8, p.name, name)) continue;
                if (u.exports(p)) return i;
                hidden = i;
            };
        }
        return hidden;
    }

    /// Whether the module of the spec `p` exports it.
    fn exports(u: *const Uses, p: *const form.Payload) bool {
        const m = u.module;
        return for (m.exports, m.export_modules) |id, of| {
            if (std.mem.eql(u8, of, p.module) and std.mem.eql(u8, dfl.Resolver.lastComponent(m.symbol_table.get(id)), p.name)) break true;
        } else false;
    }

    /// A name that nothing in the program has: `PREFIX%N`.
    fn fresh(u: *Uses, prefix: []const u8) Error!u64 {
        var n: usize = 0;
        while (true) : (n += 1) {
            const name = try u.a.print("{s}%{d}", .{ prefix, n });
            if (u.module.symbol_table.table.getIndex(name) == null) return u.module.symbol_table.add(name);
        }
    }

    // -- Nodes, each at `loc` ---------------------------------------------

    fn one(u: *Uses, node: Node) Error!*Node {
        const out = try u.a.create(Node);
        out.* = node;
        return out;
    }

    fn call(u: *Uses, loc: SrcLoc, name: []const u8, params: []const Node) Error!Node {
        return callOf(u.a, u.module, loc, name, params);
    }

    fn ref(loc: SrcLoc, id: u64) Node {
        return .{ .ref = .{ .loc = loc, .symbol_id = id } };
    }

    fn binding(u: *Uses, loc: SrcLoc, name: u64, of: *Node, value: Node) Error!Parser.LetBindingNode {
        return .{ .loc = loc, .at = loc, .name = name, .type = of, .value = try u.one(value) };
    }

    fn let(u: *Uses, loc: SrcLoc, bindings: []const Parser.LetBindingNode, body: Node) Error!Node {
        if (bindings.len == 0) return body;
        return .{ .let = .{ .loc = loc, .bindings = try u.a.dupe(Parser.LetBindingNode, bindings), .body = try u.a.dupe(Node, &.{body}) } };
    }
};

/// Whether `name` is what a loop, or a threading form that names the value,
/// binds in what it is given.
fn isImplicit(name: []const u8) bool {
    const last = dfl.Resolver.lastComponent(name);
    return std.mem.eql(u8, last, "it") or std.mem.eql(u8, last, "acc");
}

/// Goes through the body of a spec, `p`, for its `use`s.
const Walk = struct {
    u: *Uses,
    p: *form.Payload,
    refused: std.ArrayList(form.Refused) = .empty,
    /// The arguments of used specs that become `p`'s.
    generated: std.ArrayList(Generated) = .empty,
    /// What is bound around the form the walk is at, in the body.
    locals: std.ArrayList(u64) = .empty,

    const Error = Uses.Error;
    const Generated = struct { name: []const u8, component: Parser.ArglistComponent };

    fn all(w: *Walk, nodes: []Node) Error!void {
        for (nodes) |*node| try w.walk(node);
    }

    fn walk(w: *Walk, node: *Node) Error!void {
        const a = w.u.a;
        const outer = w.locals.items.len;
        switch (node.*) {
            .function_call => |*call| {
                const name = w.u.module.function_table.get(call.name);
                // A loop, or a threading form.
                if (handlers.bindsIt(name)) for (w.arglist().*) |component| {
                    if (isImplicit(w.u.module.symbol_table.get(component.value.arg.name))) try w.locals.append(a, component.value.arg.name);
                };
                var step_refused = false;
                for (call.params, 0..) |*param, i| {
                    if (i > 0 and param.* == .function_call and isUse(w.u.module, &param.function_call) and handlers.stopsAtNil(name)) {
                        const used = &param.function_call;
                        try w.refuse(used.loc, kinds.malformed_use, specName(w.u.module, used), "it is a step of a threading form, whose value a `use` takes for no argument: name it, as in `(-|> VALUE (use SPEC :ARG it))`");
                        step_refused = true;
                    } else try w.walk(param);
                }
                w.locals.shrinkRetainingCapacity(outer);
                // Only a call may be a step.
                if (step_refused) {
                    node.* = try instead(a, w.u.module, call.loc, call.params[0..1]);
                } else if (isUse(w.u.module, call)) node.* = try w.use(call.*);
            },
            .let => |*let| {
                for (let.bindings) |b| {
                    try w.walk(b.value);
                    try w.locals.append(a, b.name);
                }
                try w.all(let.body);
                for (let.cleanups) |cleanup| try w.walk(cleanup.value);
                w.locals.shrinkRetainingCapacity(outer);
            },
            .lambda => |*lambda| {
                for (lambda.arglist.arg) |component| if (component.tag == .arg) try w.locals.append(a, component.value.arg.name);
                try w.all(lambda.body);
                w.locals.shrinkRetainingCapacity(outer);
            },
            .progn => |*progn| try w.all(progn.body),
            .cond => |*cond| for (cond.conditions) |clause| {
                try w.walk(clause.left);
                try w.walk(clause.right);
            },
            .cons => |*cons| {
                try w.walk(cons.left);
                try w.walk(cons.right);
            },
            .typecase => |*typecase| {
                try w.walk(typecase.subject);
                for (typecase.clauses) |clause| try w.all(clause.body);
                try w.walk(typecase.default);
            },
            .catch_form => |*c| {
                try w.walk(c.expr);
                for (c.clauses) |clause| try w.walk(clause.value);
            },
            .keyword_ref => |*keyword| try w.walk(keyword.value),
            else => {},
        }
    }

    fn arglist(w: *Walk) *[]Parser.ArglistComponent {
        return &w.p.function.function_definition.arglist.arg;
    }

    fn specName(module: *const Module, call: *const Parser.FunctionCallNode) []const u8 {
        return if (read(module, call)) |c| c.name(module) else for (call.params) |param| {
            if (param == .func_ref) break dfl.Resolver.lastComponent(module.function_table.get(param.func_ref.symbol_id));
        } else "";
    }

    fn refuse(w: *Walk, loc: SrcLoc, of: Kind, name: []const u8, detail: []const u8) Error!void {
        try w.refused.append(w.u.a, .{ .loc = loc, .problem = .{ .kind = of, .name = name, .detail = detail } });
    }

    /// What the `use` `written` comes to.
    fn use(w: *Walk, written: Parser.FunctionCallNode) Error!Node {
        const u = w.u;
        const a = u.a;
        const loc = written.loc;
        const before = w.refused.items.len;
        const call = read(u.module, &written) orelse {
            try w.refuse(loc, kinds.malformed_use, specName(u.module, &written), "it is a step of a threading form, whose value a `use` takes for no argument: name it, as in `(-|> VALUE (use SPEC :ARG it))`");
            return instead(u.a, u.module, loc, written.params);
        };
        const name = call.name(u.module);
        const found = u.find(w.p.module, call.spec.symbol_id) orelse {
            if (u.whole) try w.refuse(loc, kinds.unknown_spec, name, "a `use` runs the body of a `defspec` of the same program");
            return instead(u.a, u.module, loc, written.params);
        };
        switch (u.states[found]) {
            .new => try u.spec(found),
            .open => {
                try w.refuse(loc, kinds.use_cycle, name, try w.cycle(found));
                return instead(u.a, u.module, loc, written.params);
            },
            .done => {},
        }
        const used = u.specs[found];
        const args = used.what.spec.args;
        const params = used.function.function_definition.arglist.arg[1..];

        const types = try a.alloc(*Node, args.len);
        for (types, args, params) |*t, arg, param| t.* = try w.typeHere(used, arg, param.value.arg);

        const given = try a.alloc(?Given, args.len);
        @memset(given, null);
        var bindings: std.ArrayList(Parser.LetBindingNode) = .empty;
        for (call.args) |*arg| {
            if (arg.* != .keyword_ref) {
                try w.refuse(loc, kinds.malformed_use, name, "each argument has its name before it: (use SPEC [:ARG VALUE]...)");
                continue;
            }
            const keyword = arg.keyword_ref;
            const written_name = dfl.Resolver.lastComponent(u.module.symbol_table.get(keyword.keyword));
            const at = if (keyword.loc.line > 0) keyword.loc else loc;
            const i = for (args, 0..) |own, i| {
                if (!own.of_use and std.mem.eql(u8, own.name, written_name)) break i;
            } else {
                try w.refuse(at, kinds.unknown_argument, written_name, try argumentsOf(a, name, args));
                continue;
            };
            if (given[i] != null) {
                try w.refuse(at, kinds.argument_twice, written_name, try a.print("the spec `{s}` takes one value for it", .{name}));
                continue;
            }
            const id = try u.fresh(written_name);
            given[i] = .{ .id = id, .value = keyword.value.*, .at = at };
            const place = dfl.Resolver.nodeLoc(keyword.value);
            const where = if (place.line > 0) place else at;
            const of = types[i];
            var held = try u.call(where, "kwspec:given", &.{keyword.value.*});
            held.function_call.instantiation = try a.dupe(Node, &.{of.*});
            try bindings.append(a, try u.binding(where, id, of, held));
        }

        // `SPEC.`, with a number when another `use` here has made one.
        const prefix = try w.unusedPrefix(name);
        const values = try a.alloc(Node, args.len);
        for (values, args, params, types, given) |*value, arg, param, t, g| {
            if (g) |is| {
                value.* = Uses.ref(loc, is.id);
                continue;
            }
            var component = param;
            component.value.arg.type = t;
            component.value.arg.name = try u.fresh(dfl.Resolver.lastComponent(u.module.symbol_table.get(param.value.arg.name)));
            try w.generated.append(a, .{ .name = try a.print("{s}.{s}", .{ prefix, arg.name }), .component = component });
            value.* = Uses.ref(loc, component.value.arg.name);
        }
        try w.join(loc, name, used, types, given, values);
        w.p.uses = try std.mem.concat(a, *form.Payload, &.{ w.p.uses, &.{used} });
        if (w.refused.items.len > before) return instead(u.a, u.module, loc, written.params);

        const ex: Node = .{ .ref = call.ex };
        const outer = try u.fresh("outer");
        // By its id: another module may have a function of the spelling.
        const run: Node = .{ .function_call = .{ .loc = loc, .name = call.spec.symbol_id, .params = try std.mem.concat(a, Node, &.{ &.{ex}, values }) } };
        const failed: Node = .{ .progn = .{ .loc = loc, .body = try a.dupe(Node, &.{
            try u.call(loc, "kwspec:raised", &.{ex}),
            try u.call(loc, "kwspec:use-raised", &.{ex}),
            try u.call(loc, "raise", &.{.{ .string = .{ .loc = loc, .value = "spec-failed" } }}),
        }) } };
        const body: Node = .{ .catch_form = .{
            .loc = loc,
            .expr = try u.one(run),
            .clauses = try a.dupe(Parser.CatchClauseNode, &.{.{ .loc = loc, .handles = null, .value = try u.one(failed), .value_loc = loc }}),
        } };
        const after = try u.call(loc, "kwspec:after-use", &.{ ex, Uses.ref(loc, outer) });
        const u32_ = Uses.ref(loc, try u.module.symbol_table.add("u32"));
        const begun = try u.call(loc, "kwspec:using", &.{ ex, .{ .string = call.site }, .{ .string = .{ .loc = loc, .value = name } } });
        return u.let(loc, bindings.items, .{ .let = .{
            .loc = loc,
            .with_form = true,
            .bindings = try a.dupe(Parser.LetBindingNode, &.{try u.binding(loc, outer, try u.one(u32_), begun)}),
            .body = try a.dupe(Node, &.{body}),
            .cleanups = try a.dupe(Parser.CleanupNode, &.{.{ .loc = loc, .kind = .all, .value = try u.one(try u.call(loc, "setf", &.{ ex, after })) }}),
        } });
    }

    /// The type of `param`, the argument `arg` of `used`, in the module of
    /// `p`: what a `:use` or a file of another module names is not named so
    /// here.
    fn typeHere(w: *Walk, used: *const form.Payload, arg: form.Arg, param: Parser.ArgNode) Error!*Node {
        const u = w.u;
        if (std.mem.eql(u8, used.module, w.p.module)) return param.type;
        const id = try u.module.symbol_table.addOwned(try u.a.print("{s}:{s}%{s}%type", .{ used.module, used.name, arg.name }), used.module);
        for (u.module.aliases) |alias| {
            if (alias.name == id) break;
        } else u.module.aliases = try std.mem.concat(u.a, Parser.AliasDefinitionNode, &.{ u.module.aliases, &.{.{
            .loc = param.loc,
            .name = id,
            .type = param.type,
            .docstring = "The type of an argument of a spec that another module uses.",
        }} });
        return u.one(Uses.ref(param.loc, id));
    }

    /// A value the `use` gives, which `id` is bound to.
    const Given = struct { id: u64, value: Node, at: SrcLoc };

    /// "`a` uses `b`, which uses `a`", from the spec `found` on, which the
    /// spec the walk is in uses.
    fn cycle(w: *Walk, found: usize) Error![]const u8 {
        const u = w.u;
        const from = std.mem.findScalar(usize, u.open.items, found).?;
        var out: std.ArrayList(u8) = .empty;
        for (u.open.items[from..], 0..) |i, n| try out.print(u.a, "`{s}`{s} uses ", .{ u.specs[i].name, if (n == 0) "" else ", which" });
        try out.print(u.a, "`{s}`", .{u.specs[found].name});
        return out.items;
    }

    /// "`priced` takes :qty and :item".
    fn argumentsOf(a: std.mem.Allocator, name: []const u8, args: []const form.Arg) Error![]const u8 {
        var own: std.ArrayList([]const u8) = .empty;
        for (args) |arg| if (!arg.of_use) try own.append(a, arg.name);
        if (own.items.len == 0) return a.print("the spec `{s}` has none", .{name});
        var out: std.ArrayList(u8) = .empty;
        try out.print(a, "the spec `{s}` has ", .{name});
        for (own.items, 0..) |arg, i| try out.print(a, "{s}:{s}", .{ if (i == 0) "" else if (i + 1 == own.items.len) " and " else ", ", arg });
        return out.items;
    }

    /// What the names of the arguments of a `use` of the spec `name` that `p`
    /// is given start with: no other argument of `p` has it.
    fn unusedPrefix(w: *Walk, name: []const u8) Error![]const u8 {
        const a = w.u.a;
        var out = name;
        var n: usize = 2;
        search: while (true) : (n += 1) {
            for (w.generated.items) |g| if (std.mem.startsWith(u8, g.name, try a.print("{s}.", .{out}))) {
                out = try a.print("{s}-{d}", .{ name, n });
                continue :search;
            };
            return out;
        }
    }

    // -- CONFIG -----------------------------------------------------------

    /// Join the CONFIG of `used`, the spec `name`, to that of `p`. `values`
    /// are what its arguments are in the body of `p`, of the types `types`,
    /// `given` those of them that the `use` gives.
    fn join(w: *Walk, loc: SrcLoc, name: []const u8, used: *form.Payload, types: []const *Node, given: []const ?Given, values: []const Node) Error!void {
        const u = w.u;
        const a = u.a;
        var out: std.ArrayList(form.Setting) = .fromOwnedSlice(w.p.what.spec.config);
        next: for (used.what.spec.config) |*setting| {
            const of = if (setting.of.len > 0) setting.of else used.name;
            const origin = setting.origin orelse &setting.value;
            for (out.items) |*other| {
                if (!overlap(setting.path, other.path)) continue;
                // One setting, which two `use`s bring, is no conflict, unless
                // the arguments they give may make it two values.
                const takes_none = !setting.of_arguments and try w.takes(used, setting) == null;
                if (other.origin == origin and takes_none and !other.of_arguments) continue :next;
                try w.refuse(loc, kinds.config_conflict, setting.path, try a.print("the CONFIG of `{s}` sets {s} at {s}:{d}, and that of `{s}` sets {s} at {s}:{d}", .{
                    of,                                           if (std.mem.eql(u8, other.path, setting.path)) "it" else try a.print("`{s}`", .{setting.path}), setting.loc.file, setting.loc.line,
                    if (other.of.len > 0) other.of else w.p.name, if (std.mem.eql(u8, other.path, setting.path)) "it" else try a.print("`{s}`", .{other.path}),   other.loc.file,   other.loc.line,
                }));
                continue :next;
            }
            var joined = setting.*;
            joined.of = of;
            joined.origin = origin;
            if (try w.takes(used, setting) != null) {
                joined.of_arguments = true;
                joined.value = try w.closed(loc, name, used, setting, types, given, values) orelse continue;
            }
            try out.append(a, joined);
        }
        w.p.what.spec.config = out.items;
    }

    /// Whether one of two paths of the SUT's config is the other, or in it.
    fn overlap(x: []const u8, y: []const u8) bool {
        const short, const long = if (x.len <= y.len) .{ x, y } else .{ y, x };
        return std.mem.startsWith(u8, long, short) and (long.len == short.len or long[short.len] == '.');
    }

    /// An argument of `used` that the VALUE of `setting`, of its CONFIG, names.
    fn takes(w: *Walk, used: *const form.Payload, setting: *const form.Setting) Error!?u64 {
        const a = w.u.a;
        const params = used.function.function_definition.arglist.arg[1..];
        const ids = try a.alloc(u64, params.len);
        for (ids, params) |*id, param| id.* = param.value.arg.name;
        return namedOf(a, setting.value, ids);
    }

    /// The VALUE of `setting` where the arguments of `p` are known, before
    /// its body runs:
    ///
    ///   (let ((GIVEN TYPE (with-effects (alloc) WRITTEN))...)
    ///     (let ((ARG TYPE GIVEN)...) VALUE))
    ///
    /// WRITTEN is evaluated here besides in the body, so it may have no
    /// effect. Null when it cannot be: it names what the body binds.
    fn closed(w: *Walk, loc: SrcLoc, name: []const u8, used: *const form.Payload, setting: *const form.Setting, types: []const *Node, given: []const ?Given, values: []const Node) Error!?Node {
        const u = w.u;
        const a = u.a;
        var outer: std.ArrayList(Parser.LetBindingNode) = .empty;
        var inner: std.ArrayList(Parser.LetBindingNode) = .empty;
        var known = true;
        for (used.function.function_definition.arglist.arg[1..], used.what.spec.args, types, given, values) |param, arg, t, g, value| {
            const own = param.value.arg;
            if (try namedOf(a, setting.value, &.{own.name}) == null) continue;
            if (g) |is| {
                if (try namedOf(a, is.value, w.locals.items)) |late| {
                    known = false;
                    try w.refuse(is.at, kinds.late_argument, arg.name, try a.print("the CONFIG of `{s}`, which the SUT starts with, sets `{s}` by it, and `{s}` has its value only then: give a value made of the arguments of `{s}`", .{
                        name, setting.path, dfl.Resolver.lastComponent(u.module.symbol_table.get(late)), w.p.name,
                    }));
                    continue;
                }
                const body = try a.dupe(Node, &.{is.value});
                try outer.append(a, try u.binding(is.at, is.id, t, .{ .progn = .{ .loc = is.at, .body = body, .effects = .{ .alloc = true } } }));
            }
            try inner.append(a, try u.binding(loc, own.name, t, value));
        }
        if (!known) return null;
        return try u.let(loc, outer.items, try u.let(loc, inner.items, setting.value));
    }

    // -- Arguments --------------------------------------------------------

    /// Give `p` the arguments in `generated`: each function of it takes them
    /// after its own, and gives them on where it gives those.
    fn addArguments(w: *Walk) Error!void {
        const u = w.u;
        const a = u.a;
        const p = w.p;
        const n = w.generated.items.len;
        const components = try a.alloc(Parser.ArglistComponent, n);
        const args = try a.alloc(form.Arg, n);
        const refs = try a.alloc(Node, n);
        const ignorable = try a.alloc(Parser.IgnoreNode, n);
        for (w.generated.items, components, args, refs, ignorable) |g, *component, *arg, *node, *item| {
            const own = g.component.value.arg;
            component.* = g.component;
            arg.* = .{ .name = g.name, .loc = own.loc, .of_use = true };
            node.* = Uses.ref(own.loc, own.name);
            item.* = .{ .loc = own.loc, .name = own.name, .ignorable = true };
        }
        p.what.spec.args = try std.mem.concat(a, form.Arg, &.{ p.what.spec.args, args });
        for ([_]*Node{ &p.function, &p.configure, &p.entry }) |node| {
            const function = &node.function_definition;
            function.arglist.arg = try std.mem.concat(a, Parser.ArglistComponent, &.{ function.arglist.arg, components });
            if (node != &p.entry) function.ignore = try std.mem.concat(a, Parser.IgnoreNode, &.{ function.ignore, ignorable });
        }
        for (form.givesArguments(p)) |given| given.params = try std.mem.concat(a, Node, &.{ given.params, refs });
    }
};

/// A name of `names` that `node` has and does not bind itself around it, or
/// null.
fn namedOf(a: std.mem.Allocator, node: Node, names: []const u64) error{OutOfMemory}!?u64 {
    var bound: std.ArrayList(u64) = .empty;
    return inPart(a, node, names, &bound);
}

fn inPart(a: std.mem.Allocator, part: anytype, names: []const u64, bound: *std.ArrayList(u64)) error{OutOfMemory}!?u64 {
    const Part = @TypeOf(part);
    const outer = bound.items.len;
    defer bound.shrinkRetainingCapacity(outer);
    switch (Part) {
        Parser.RefNode => return if (std.mem.findScalar(u64, names, part.symbol_id) != null and std.mem.findScalar(u64, bound.items, part.symbol_id) == null) part.symbol_id else null,
        Parser.LetNode => {
            for (part.bindings) |b| {
                if (b.type) |t| if (try inPart(a, t.*, names, bound)) |found| return found;
                if (try inPart(a, b.value.*, names, bound)) |found| return found;
                try bound.append(a, b.name);
            }
            return try inPart(a, part.body, names, bound) orelse inPart(a, part.cleanups, names, bound);
        },
        Parser.LambdaNode => {
            for (part.arglist.arg) |component| if (component.tag == .arg) try bound.append(a, component.value.arg.name);
            return inPart(a, part.body, names, bound);
        },
        // What no expression has in it, or no name.
        Parser.ExtensionNode, Parser.ArglistNode, Parser.SrcLoc, Parser.IgnoreNode => return null,
        else => {},
    }
    switch (@typeInfo(Part)) {
        .@"struct" => |s| inline for (s.field_names) |field| {
            if (try inPart(a, @field(part, field), names, bound)) |found| return found;
        },
        .@"union" => |u| if (u.tag_type != null) switch (part) {
            inline else => |payload| return inPart(a, payload, names, bound),
        },
        .optional => if (part) |payload| return inPart(a, payload, names, bound),
        .pointer => |pointer| switch (pointer.size) {
            .one => if (@typeInfo(pointer.child) != .@"opaque" and @typeInfo(pointer.child) != .@"fn") return inPart(a, part.*, names, bound),
            .slice => if (pointer.child != u8) for (part) |item| {
                if (try inPart(a, item, names, bound)) |found| return found;
            },
            else => {},
        },
        else => {},
    }
    return null;
}
