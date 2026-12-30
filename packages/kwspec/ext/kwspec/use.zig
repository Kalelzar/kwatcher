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
//!     (with OUTER u32 (kwspec::using ex SITE "SPEC") :all (kwspec::after-use ex OUTER)
//!       (catch (SPEC ex ARG...)
//!         (#t (progn (kwspec::raised ex) (kwspec::use-raised ex) (raise :spec-failed))))))
//!
//! a call of SPEC's function, whose value is the form's. The VALUEs are
//! evaluated as they are written, before the `use` begins: what fails in one
//! is no failure of SPEC. GIVEN and OUTER are names the program does not
//! have. The handlers of SPEC are then in force to the end of the spec the
//! `use` is in, whatever forms are around it (src/kwspec.dfl).
//!
//! - An argument that is not given becomes one of the spec the `use` is in,
//!   `SPEC.ARG`, and so is generated and made smaller with its own. One of
//!   SPEC that a `use` in SPEC left out does too, `SPEC.OTHER.ARG`. A live one
//!   is made anew, by what makes SPEC's.
//! - The settings of SPEC's CONFIG join those of the spec the `use` is in: the
//!   SUT has them all as it starts. A path may be set by one CONFIG only.
//!
//! A type of SPEC's arguments is read as SPEC's module reads it: another
//! module names it by an alias defined there, `SPEC%ARG%type`.
//!
//! `(verify CONTRACT [:channel CH] [:ARG VALUE]...)` (§13.3), whose macro gives
//!
//!   (kwspec::%verify ex SITE #'CONTRACT "" "CH" [:ARG VALUE]...)
//!
//! with "" for no CH, is written out here too, as it runs a body as well, that
//! of the contract's `(given STATE GIVEN-ARG...)`:
//!
//!   (let ((GIVEN TYPE (kwspec::given [TYPE] VALUE))...)
//!     (progn
//!       what (use STATE :ARG (CONTRACT%given-K PARAM...)...) comes to
//!       (kwspec::verify-contract ex SITE "" "CH" (CONTRACT%contract) (CONTRACT PARAM...))))
//!
//! so that all said above of a used spec holds for the state: what fails there
//! is a precondition, and its handlers answer until the spec ends. A CONFIG that
//! the state brings may take a VALUE too, by way of `CONTRACT%given-K`. A PARAM
//! that is not given becomes an argument of the spec, `CONTRACT.PARAM`. STATE is
//! found by its name alone: the contract's module may be of a package that
//! knows none of the program's. Which channel it is, channels.zig says.
//!
//! `(contract CONTRACT [:respond EXPR])`, a response of an `on` (§13.3), whose
//! macro has
//!
//!   (kwspec::%contract ex SITE #'CONTRACT N raw [EXPR])
//!
//! in the function of the handler, N the number of the match, runs no body, but
//! is found and refused as a `verify` is. It becomes
//!
//!   (cond ((kwspec:contract:takes-p (CONTRACT%contract) raw) ANSWER) (#t nil))
//!
//! so that a request that is none of the contract's is no match. ANSWER is
//! `(kwspec::contract-answer ex (CONTRACT%contract) N)`, or for an EXPR
//!
//!   (let ((REQUEST kwspec:contract:request (kwspec:contract:request-of raw))
//!         (PARAM TYPE (kwspec:contract:taken [TYPE] (kwspec:contract:payload-of [TYPE] PART)))...)
//!     (catch (kwspec:contract:responded (CONTRACT%contract)
//!              (kwspec:answer STATUS (kwspec:contract:written [TYPE] (with-effects (alloc) EXPR))))
//!       (:out-of-memory (raise :out-of-memory))
//!       (#t (kwspec:contract:not-responded (CONTRACT%contract)))))
//!
//! with each PARAM that EXPR names and that is a PART of the REQUEST, a name the
//! program does not have: a PARAM may be named `raw`. DFL is told of CONTRACT as
//! the `on` names it (extension.zig), as nothing here calls it.
//!
//! The specs and states are done in the order they use each other, a used one
//! first. All of this is before DFL resolves the program, so what the types say
//! of it DFL reports, at the VALUE.

const std = @import("std");
const dfl = @import("dfl");
const channels = @import("channels.zig");
const contracts = @import("contract.zig");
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
    const no_state = kind("no_state", "a `verify` of a contract whose state the program does not define:");
    const state_arguments = kind("state_arguments", "a `verify` of a contract that gives its state too many arguments or too few:");
    const config_conflict = kind("config_conflict", "a `use` joins two CONFIGs that set the path");
    const late_argument = kind("late_argument", "a CONFIG takes a value that is known only as the spec runs, of the argument");
};

/// The forms that run a body from elsewhere, and the response that a contract
/// makes, which has no `:ARG` and is never a step.
pub const Which = enum {
    use,
    verify,
    contract,

    /// How many of the operands of the macro's call are before its `:ARG`s.
    fn operands(which: Which) usize {
        return if (which == .use) 3 else 5;
    }

    /// What it names.
    fn noun(which: Which) []const u8 {
        return if (which == .use) "spec" else "contract";
    }

    fn unknown(which: Which) Kind {
        return switch (which) {
            .use => kind("unknown_spec", "a `use` of what is no spec of the program:"),
            .verify => kind("unknown_contract", "a `verify` of what is no contract of the program:"),
            .contract => kind("unknown_contract", "an `on` that answers by what is no contract of the program:"),
        };
    }

    fn unknownArgument(which: Which) Kind {
        return if (which == .use) kind("unknown_argument", "a `use` gives an argument that the spec does not have:") else kind("unknown_argument", "a `verify` gives an argument that the contract does not have:");
    }

    fn argumentTwice(which: Which) Kind {
        return if (which == .use) kind("argument_twice", "a `use` gives an argument twice:") else kind("argument_twice", "a `verify` gives an argument twice:");
    }

    fn malformed(which: Which) Kind {
        return if (which == .use) kind("malformed_use", "a `use` that is written wrong, of the spec") else kind("malformed_verify", "a `verify` that is written wrong, of the contract");
    }

    fn cycle(which: Which) Kind {
        return if (which == .use) kind("use_cycle", "a cycle of `use`s, of the spec") else kind("verify_cycle", "a cycle of `verify`s, of the state");
    }
};

/// What the macro expands to, read.
pub const Call = struct {
    which: Which,
    ex: Parser.RefNode,
    site: Parser.StringNode,
    /// The spec, or the contract.
    of: Parser.FuncRefNode,
    /// Of a `verify`, its operands for the `on`s after it and the channel. Of a
    /// `contract`, the number of the match and the request.
    waits: []Node,
    /// Each `:ARG VALUE`, and what is none. Of a `contract`, EXPR, if any.
    args: []Node,

    /// The name of the spec or the contract, without its module.
    pub fn name(c: Call, module: *const Module) []const u8 {
        return dfl.Resolver.lastComponent(module.function_table.get(c.of.symbol_id));
    }
};

/// Which of the forms `call` is; null for none.
fn whichOf(module: *const Module, call: *const Parser.FunctionCallNode) ?Which {
    const function = channels.functionOf(module, call) orelse return null;
    return if (std.mem.eql(u8, function, "%use")) .use else if (std.mem.eql(u8, function, "%verify")) .verify else if (std.mem.eql(u8, function, "%contract")) .contract else null;
}

/// `call` as one of `Which`; null when it is none, or a `-->` put its
/// value first.
pub fn read(module: *const Module, call: *const Parser.FunctionCallNode) ?Call {
    const which = whichOf(module, call) orelse return null;
    const n = which.operands();
    if (call.params.len < n) return null;
    if (call.params[0] != .ref or call.params[1] != .string or call.params[2] != .func_ref) return null;
    return .{ .which = which, .ex = call.params[0].ref, .site = call.params[1].string, .of = call.params[2].func_ref, .waits = call.params[3..n], .args = call.params[n..] };
}

/// Write out each `use` and `verify` of the specs and states among `forms`, the
/// program's, which have its contracts too. What is refused is added to the
/// `refused` of the form it is in. `whole`: whether these are all that the
/// program has, or one may have been refused as it was read.
pub fn lower(a: std.mem.Allocator, module: *Module, forms: []const *form.Payload, whole: bool) !void {
    const progress = try a.alloc(Uses.Progress, forms.len);
    for (progress, forms) |*to, p| to.* = if (p.body() == null) .done else .new;
    var u: Uses = .{ .a = a, .module = module, .forms = forms, .progress = progress, .whole = whole };
    for (0..forms.len) |i| if (progress[i] == .new) try u.lowerForm(i);
}

/// `(NAME PARAM...)`.
fn callOf(a: std.mem.Allocator, module: *Module, loc: SrcLoc, name: []const u8, params: []const Node) error{OutOfMemory}!Node {
    return .{ .function_call = .{ .loc = loc, .name = try module.function_table.add(name), .params = try a.dupe(Node, params) } };
}

/// What stands for a form that is refused, of the operands `params`: a form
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
    forms: []const *form.Payload,
    progress: []Progress,
    whole: bool,
    /// The specs and states that are being done, each used by the one before
    /// it.
    open: std.ArrayList(usize) = .empty,

    const Progress = enum { new, open, done };
    const Error = error{OutOfMemory};
    const What = std.meta.Tag(@FieldType(form.Payload, "what"));

    fn lowerForm(u: *Uses, i: usize) Error!void {
        u.progress[i] = .open;
        try u.open.append(u.a, i);
        const p = u.forms[i];
        var w: Walk = .{ .u = u, .p = p };
        try w.all(p.function.function_definition.body);
        if (w.generated.items.len > 0) try w.addArguments();
        if (w.refused.items.len > 0) p.refused = try std.mem.concat(u.a, form.Refused, &.{ p.refused, w.refused.items });
        p.refused_late = w.late.items;
        _ = u.open.pop();
        u.progress[i] = .done;
    }

    /// The form of the kind `what` whose function is `id`.
    fn defined(u: *const Uses, what: What, id: u64) ?usize {
        return for (u.forms, 0..) |p, i| {
            if (p.what == what and p.function.function_definition.name == id) break i;
        } else null;
    }

    /// The state named `name`, whatever its module: a program has one of a
    /// name (extension.zig).
    fn state(u: *const Uses, name: []const u8) ?usize {
        return for (u.forms, 0..) |p, i| {
            if (p.what == .state and std.mem.eql(u8, p.name, name)) break i;
        } else null;
    }

    /// The spec or contract, as `what` says, that a function named `id` in the
    /// module `from` is of, read as
    /// DFL will read the name of its call (docs/dfl/spec/03, §3.2): also one
    /// written `PATH::NAME`, or with the path of `from` itself, and one of a
    /// module that `from` `:use`s. Whether it may be named so, and is the only
    /// one, DFL says.
    fn find(u: *const Uses, what: What, from: []const u8, id: u64) ?usize {
        if (u.defined(what, id)) |i| return i;
        const m = u.module;
        for (m.qualified_names) |q| {
            if (q.namespace != .function or q.id != id or !q.fallsBack() or !std.mem.eql(u8, q.module, from)) continue;
            if (u.defined(what, q.other)) |i| return i;
        }
        inline for (.{ m.functions, m.generics }) |definitions| for (definitions) |d| if (d.name == id) return null;
        const path, const name = std.mem.cutScalarLast(u8, m.function_table.get(id), ':') orelse return null;
        if (!std.mem.eql(u8, path, from)) return null;
        var hidden: ?usize = null;
        for (m.file_requires) |file| {
            const of = for (m.module_requires) |mr| {
                // As DFL tells two files of one name apart.
                if (mr.file.ptr == file.file.ptr and mr.file.len == file.file.len) break mr.module;
            } else continue;
            if (!std.mem.eql(u8, of, from)) continue;
            for (file.options, 0..) |options, r| if (options.use) for (u.forms, 0..) |p, i| {
                if (p.what != what or !std.mem.eql(u8, p.module, file.modules[r]) or !std.mem.eql(u8, p.name, name)) continue;
                if (u.exports(p)) return i;
                hidden = i;
            };
        }
        return hidden;
    }

    /// Whether the module of `p` exports it.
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
        const ignore = try u.a.alloc(Parser.IgnoreNode, bindings.len);
        for (ignore, bindings) |*item, b| item.* = .{ .loc = loc, .name = b.name, .ignorable = true };
        return .{ .let = .{ .loc = loc, .bindings = try u.a.dupe(Parser.LetBindingNode, bindings), .body = try u.a.dupe(Node, &.{body}), .ignore = ignore } };
    }
};

/// Add to `bound` what `call` binds in its argument `i`. `threaded`: whether
/// it is a step that is written without its first argument.
fn bindImplicit(a: std.mem.Allocator, module: *Module, bound: *std.ArrayList(u64), call: *const Parser.FunctionCallNode, i: usize, threaded: bool) error{OutOfMemory}!void {
    const binds = handlers.binds(module.function_table.get(call.name)) orelse return;
    if (i + @intFromBool(threaded) < binds.from) return;
    try bound.append(a, try module.symbol_table.add("it"));
    if (binds.acc) try bound.append(a, call.acc orelse try module.symbol_table.add("acc"));
}

/// Goes through the body of a spec or a state, `p`, for its `use`s and
/// `verify`s.
const Walk = struct {
    u: *Uses,
    p: *form.Payload,
    refused: std.ArrayList(form.Refused) = .empty,
    /// The arguments of used specs, and of contracts, that become `p`'s.
    generated: std.ArrayList(Generated) = .empty,
    /// What is bound around the form the walk is at, in the body.
    locals: std.ArrayList(u64) = .empty,
    /// `p.refused_late`.
    late: std.ArrayList(form.Late) = .empty,

    const Error = Uses.Error;
    const Generated = struct { name: []const u8, component: Parser.ArglistComponent, live: ?*form.Live };

    fn all(w: *Walk, nodes: []Node) Error!void {
        for (nodes) |*node| try w.walk(node);
    }

    fn walk(w: *Walk, node: *Node) Error!void {
        const a = w.u.a;
        const outer = w.locals.items.len;
        switch (node.*) {
            .function_call => try w.callForm(node, false),
            .let => |*let| {
                // The first form of the body of a `var` is its value when the
                // form before is its type, and does not see the name then.
                const maybe_value = @intFromBool(let.var_form and let.body.len > 0);
                for (let.bindings) |b| {
                    try w.walk(b.value);
                    try w.all(let.body[0..maybe_value]);
                    try w.locals.append(a, b.name);
                }
                try w.all(let.body[maybe_value..]);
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

    /// Walk `node`, a call. `threaded`: whether it is a step that is written
    /// without its first argument.
    fn callForm(w: *Walk, node: *Node, threaded: bool) Error!void {
        const a = w.u.a;
        const module = w.u.module;
        const call = &node.function_call;
        const name = module.function_table.get(call.name);
        const outer = w.locals.items.len;
        var step_refused = false;
        for (call.params, 0..) |*param, i| {
            defer w.locals.shrinkRetainingCapacity(outer);
            try bindImplicit(a, module, &w.locals, call, i, threaded);
            if (i == 0 or param.* != .function_call) {
                try w.walk(param);
            } else if (whichOf(module, &param.function_call) != null and handlers.stopsAtNil(name)) {
                try w.refuseStep(&param.function_call);
                step_refused = true;
            } else try w.callForm(param, handlers.givesFirst(name));
        }
        // Only a call may be a step.
        if (step_refused) {
            node.* = try instead(a, module, call.loc, call.params[0..1]);
        } else if (whichOf(module, call) != null) node.* = try w.lowered(call.*);
    }

    fn specName(module: *const Module, call: *const Parser.FunctionCallNode) []const u8 {
        return if (read(module, call)) |c| c.name(module) else for (call.params) |param| {
            if (param == .func_ref) break dfl.Resolver.lastComponent(module.function_table.get(param.func_ref.symbol_id));
        } else "";
    }

    fn refuse(w: *Walk, loc: SrcLoc, of: Kind, name: []const u8, detail: []const u8) Error!void {
        try w.refused.append(w.u.a, .{ .loc = loc, .problem = .{ .kind = of, .name = name, .detail = detail } });
    }

    fn refuseStep(w: *Walk, call: *const Parser.FunctionCallNode) Error!void {
        const which = whichOf(w.u.module, call).?;
        try w.refuse(call.loc, which.malformed(), specName(w.u.module, call), switch (which) {
            .use => "it is a step of a threading form, whose value a `use` takes for no argument: name it, as in `(-|> VALUE (use SPEC :ARG it))`",
            .verify => "it is a step of a threading form, whose value a `verify` takes for no argument: name it, as in `(-|> VALUE (verify CONTRACT :ARG it))`",
            .contract => unreachable, // the macro puts it in a `cond`
        });
    }

    /// What the `use`, the `verify` or the `contract` `written` comes to.
    fn lowered(w: *Walk, written: Parser.FunctionCallNode) Error!Node {
        const u = w.u;
        const loc = written.loc;
        const before = w.refused.items.len;
        const call = read(u.module, &written) orelse {
            try w.refuseStep(&written);
            return instead(u.a, u.module, loc, written.params);
        };
        const name = call.name(u.module);
        const found = u.find(if (call.which == .use) .spec else .contract, w.p.module, call.of.symbol_id) orelse {
            if (u.whole) try w.refuse(loc, call.which.unknown(), name, switch (call.which) {
                .use => "a `use` runs the body of a `defspec` of the same program",
                .verify => "a `verify` holds the SUT to a `defcontract` of the same program",
                .contract => "`(contract NAME)` answers as a `defcontract` of the same program says",
            });
            return instead(u.a, u.module, loc, written.params);
        };
        const out = switch (call.which) {
            .use => if (try w.ready(loc, .use, found)) try w.use(loc, call, u.forms[found], call.of.symbol_id, call.args, null) else null,
            .verify => try w.verify(loc, call, u.forms[found]),
            .contract => try w.answer(loc, call, u.forms[found]),
        };
        return if (out != null and w.refused.items.len == before) out.? else instead(u.a, u.module, loc, written.params);
    }

    /// Whether the body of the form `found` is written out and may be used
    /// here, by a form that is `which`; it is refused when it uses this one.
    fn ready(w: *Walk, loc: SrcLoc, which: Which, found: usize) Error!bool {
        const u = w.u;
        switch (u.progress[found]) {
            .new => try u.lowerForm(found),
            .open => {
                try w.refuse(loc, which.cycle(), u.forms[found].name, try w.cycle(found));
                return false;
            },
            .done => {},
        }
        return true;
    }

    /// What the arguments of a used spec, or the PARAMs of a contract, are
    /// here.
    const Arguments = struct {
        args: []const form.Arg,
        types: []const *Node,
        /// Those that the form gives, and what binds them.
        given: []const ?Given,
        bindings: []const Parser.LetBindingNode,
        /// What each is in the body.
        values: []const Node,
    };

    /// The arguments `args` of `used`, its parameters `params`, for a form that
    /// is `which` and gives those of `written`; the others become `p`'s.
    fn argumentsFor(w: *Walk, loc: SrcLoc, which: Which, used: *const form.Payload, args: []const form.Arg, params: []const Parser.ArglistComponent, written: []const Node) Error!Arguments {
        const u = w.u;
        const a = u.a;
        const name = used.name;
        const types = try a.alloc(*Node, args.len);
        for (types, args, params) |*t, arg, param| t.* = try w.typeHere(used, arg, param.value.arg);

        const given = try a.alloc(?Given, args.len);
        @memset(given, null);
        var bindings: std.ArrayList(Parser.LetBindingNode) = .empty;
        for (written) |*arg| {
            if (arg.* != .keyword_ref) {
                try w.refuse(loc, which.malformed(), name, switch (which) {
                    .use => "each argument has its name before it: (use SPEC [:ARG VALUE]...)",
                    .verify => "each argument has its name before it: (verify CONTRACT [:channel CHANNEL] [:ARG VALUE]...)",
                    .contract => unreachable, // it gives none
                });
                continue;
            }
            const keyword = arg.keyword_ref;
            const written_name = dfl.Resolver.lastComponent(u.module.symbol_table.get(keyword.keyword));
            const at = if (keyword.loc.line > 0) keyword.loc else loc;
            const i = for (args, 0..) |own, i| {
                if (!own.of_use and std.mem.eql(u8, own.name, written_name)) break i;
            } else {
                try w.refuse(at, which.unknownArgument(), written_name, try argumentsOf(a, which.noun(), name, args));
                continue;
            };
            if (given[i] != null) {
                try w.refuse(at, which.argumentTwice(), written_name, try a.print("the {s} `{s}` takes one value for it", .{ which.noun(), name }));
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

        // `SPEC.`, with a number when another form here has made one.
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
            try w.generated.append(a, .{ .name = try a.print("{s}.{s}", .{ prefix, arg.name }), .component = component, .live = arg.live });
            value.* = Uses.ref(loc, component.value.arg.name);
        }
        return .{ .args = args, .types = types, .given = given, .bindings = bindings.items, .values = values };
    }

    /// What `(use SPEC [:ARG VALUE]...)` comes to in the place of `call`, for
    /// SPEC, or the state of a contract, `used`, whose function the call names
    /// `function`, and the `:ARG VALUE`s `written`. `contract`: the PARAMs that
    /// those are made of, for a state.
    fn use(w: *Walk, loc: SrcLoc, call: Call, used: *form.Payload, function: u64, written: []const Node, contract: ?Arguments) Error!Node {
        const u = w.u;
        const a = u.a;
        const name = used.name;
        const arguments = try w.argumentsFor(loc, .use, used, used.body().?.args, used.function.function_definition.arglist.arg[1..], written);
        try w.join(loc, name, used, arguments, contract);

        const ex: Node = .{ .ref = call.ex };
        const outer = try u.fresh("outer");
        // By its id: another module may have a function of the spelling.
        const run: Node = .{ .function_call = .{ .loc = loc, .name = function, .params = try std.mem.concat(a, Node, &.{ &.{ex}, arguments.values }) } };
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
        // A state is no spec of its own, so what it uses is `p`'s.
        if (used.what == .state) {
            w.p.uses = try std.mem.concat(a, *form.Payload, &.{ w.p.uses, used.uses });
            w.p.verifies = try std.mem.concat(a, *form.Payload, &.{ w.p.verifies, &.{used}, used.verifies });
        } else w.p.uses = try std.mem.concat(a, *form.Payload, &.{ w.p.uses, &.{used} });
        return u.let(loc, arguments.bindings, .{ .let = .{
            .loc = loc,
            .with_form = true,
            .bindings = try a.dupe(Parser.LetBindingNode, &.{try u.binding(loc, outer, try u.one(u32_), begun)}),
            .body = try a.dupe(Node, &.{body}),
            .cleanups = try a.dupe(Parser.CleanupNode, &.{.{ .loc = loc, .kind = .all, .value = try u.one(after) }}),
        } });
    }

    /// What the `verify` `call` of `contract` comes to; null when it is
    /// refused.
    fn verify(w: *Walk, loc: SrcLoc, call: Call, contract: *form.Payload) Error!?Node {
        const u = w.u;
        const a = u.a;
        const of = &contract.what.contract;
        const arguments = try w.argumentsFor(loc, .verify, contract, of.params, contract.function.function_definition.arglist.arg, call.args);
        w.p.verifies = try std.mem.concat(a, *form.Payload, &.{ w.p.verifies, &.{contract} });

        var body: std.ArrayList(Node) = .empty;
        if (of.state) |name| {
            const found = u.state(name) orelse {
                if (u.whole) try w.refuse(loc, kinds.no_state, name, try a.print("the contract `{s}` is given `{s}`, which is a `defstate` of the program that has the `verify`", .{ contract.name, name }));
                return null;
            };
            if (!try w.ready(loc, .verify, found)) return null;
            const state = u.forms[found];
            var own: std.ArrayList([]const u8) = .empty;
            for (state.body().?.args) |arg| if (!arg.of_use) try own.append(a, arg.name);
            if (own.items.len != of.given.len) {
                try w.refuse(loc, kinds.state_arguments, name, try a.print("the state takes {d}, and the contract `{s}` gives it {d}", .{ own.items.len, contract.name, of.given.len }));
                return null;
            }
            const written = try a.alloc(Node, of.given.len);
            for (written, own.items, of.given) |*arg, own_name, given| {
                var read_: std.ArrayList(Node) = .empty;
                for (given.function_definition.arglist.arg) |param| for (contract.function.function_definition.arglist.arg, arguments.values) |whole, value| {
                    if (whole.value.arg.name == param.value.arg.name) try read_.append(a, value);
                };
                arg.* = .{ .keyword_ref = .{
                    .loc = loc,
                    .keyword = try u.module.symbol_table.add(own_name),
                    .value = try u.one(.{ .function_call = .{ .loc = loc, .name = given.function_definition.name, .params = read_.items } }),
                } };
            }
            try body.append(a, try w.use(loc, call, state, state.function.function_definition.name, written, arguments));
        }
        const value = try w.contractOf(loc, contract);
        // By the name the `verify` has: DFL says whether it may.
        const message: Node = .{ .function_call = .{ .loc = loc, .name = call.of.symbol_id, .params = try a.dupe(Node, arguments.values) } };
        try body.append(a, try u.call(loc, "kwspec:verify-contract", &.{ .{ .ref = call.ex }, .{ .string = call.site }, call.waits[0], call.waits[1], value, message }));
        return try u.let(loc, arguments.bindings, .{ .progn = .{ .loc = loc, .body = body.items } });
    }

    /// `(CONTRACT%contract)`.
    fn contractOf(w: *Walk, loc: SrcLoc, contract: *const form.Payload) Error!Node {
        const u = w.u;
        return u.call(loc, try u.a.print("{s}%contract", .{u.module.function_table.get(contract.function.function_definition.name)}), &.{});
    }

    /// What the `(contract NAME [:respond EXPR])` `call` of `contract` comes to,
    /// nil for a request that is none of its own.
    fn answer(w: *Walk, loc: SrcLoc, call: Call, contract: *form.Payload) Error!Node {
        const u = w.u;
        const a = u.a;
        w.p.answers = try std.mem.concat(a, *form.Payload, &.{ w.p.answers, &.{contract} });
        w.p.answer_names = try std.mem.concat(a, form.Named, &.{ w.p.answer_names, &.{.{ .id = call.of.symbol_id, .loc = loc }} });
        const n, const raw = .{ call.waits[0], call.waits[1] };
        const own = try w.contractOf(loc, contract);
        const answered = if (call.args.len == 0)
            try u.call(loc, "kwspec:contract-answer", &.{ .{ .ref = call.ex }, own, n })
        else
            try w.respond(loc, raw, contract, own, call.args[0]);
        return .{ .cond = .{ .loc = loc, .conditions = try a.dupe(Parser.ConsNode, &.{
            .{ .loc = loc, .left = try u.one(try u.call(loc, "kwspec:contract:takes-p", &.{ own, raw })), .right = try u.one(answered), .right_loc = loc },
            .{ .loc = loc, .left = try u.one(.{ .t = .{} }), .right = try u.one(.{ .nil = .{} }), .right_loc = loc },
        }) } };
    }

    /// The response of `contract`, which `own` is, whose payload is `payload`,
    /// the EXPR of a `:respond`, for the request `raw`.
    fn respond(w: *Walk, loc: SrcLoc, raw: Node, contract: *const form.Payload, own: Node, payload: Node) Error!Node {
        const u = w.u;
        const a = u.a;
        const of = &contract.what.contract;
        const request = try u.fresh("request");
        const request_type = Uses.ref(loc, try u.module.symbol_table.add("kwspec:contract:request"));
        var bindings: std.ArrayList(Parser.LetBindingNode) = .empty;
        try bindings.append(a, try u.binding(loc, request, try u.one(request_type), try u.call(loc, "kwspec:contract:request-of", &.{raw})));
        for (of.params, contract.function.function_definition.arglist.arg, 0..) |arg, param, k| {
            const part = contracts.placeOf(&of.message, k) orelse continue;
            // DFL has the name of a local with the module it is written in.
            var ids: std.ArrayList(u64) = .empty;
            for ([_][]const u8{ arg.name, try a.print("{s}:{s}", .{ w.p.module, arg.name }) }) |spelling| {
                if (u.module.symbol_table.table.getIndex(spelling)) |id| try ids.append(a, id);
            }
            const id = try namedOf(a, u.module, payload, ids.items, .may) orelse continue;
            const t = try w.typeHere(contract, arg, param.value.arg);
            const text = try u.call(loc, try a.print("kwspec:contract:request:{t}", .{part}), &.{Uses.ref(loc, request)});
            var read_ = try u.call(loc, if (part == .@"content-type") "kwspec:contract:header-of" else "kwspec:contract:payload-of", &.{text});
            read_.function_call.instantiation = try a.dupe(Node, &.{t.*});
            var taken = try u.call(loc, "kwspec:contract:taken", &.{read_});
            taken.function_call.instantiation = read_.function_call.instantiation;
            try bindings.append(a, try u.binding(loc, id, t, taken));
        }
        const place = dfl.Resolver.nodeLoc(&payload);
        const at = if (place.line > 0) place else loc;
        // `%` is in no name of a parameter's that this could take for its own.
        const t = try w.typeHere(contract, .{ .name = "%response", .loc = of.type_loc }, of.holds.function_definition.arglist.arg[0].value.arg);
        const expression: Node = .{ .progn = .{ .loc = at, .body = try a.dupe(Node, &.{payload}), .effects = .{ .alloc = true } } };
        var written = try u.call(at, "kwspec:contract:written", &.{expression});
        written.function_call.instantiation = try a.dupe(Node, &.{t.*});
        const status: Node = .{ .integral = .{ .loc = loc, .value = try a.print("{d}", .{of.status}) } };
        const oom = "out-of-memory";
        const caught: Node = .{ .catch_form = .{
            .loc = loc,
            .expr = try u.one(try u.call(loc, "kwspec:contract:responded", &.{ own, try u.call(loc, "kwspec:answer", &.{ status, written }) })),
            .clauses = try a.dupe(Parser.CatchClauseNode, &.{
                .{ .loc = loc, .handles = .{ .member = oom }, .value = try u.one(try u.call(loc, "raise", &.{.{ .string = .{ .loc = loc, .value = oom } }})), .value_loc = loc },
                .{ .loc = loc, .handles = null, .value = try u.one(try u.call(loc, "kwspec:contract:not-responded", &.{own})), .value_loc = loc },
            }),
        } };
        return u.let(loc, if (bindings.items.len > 1) bindings.items else &.{}, caught);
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

    /// "`a` uses `b`, which uses `a`", from the form `found` on, which the
    /// one the walk is in uses.
    fn cycle(w: *Walk, found: usize) Error![]const u8 {
        const u = w.u;
        const from = std.mem.findScalar(usize, u.open.items, found).?;
        var out: std.ArrayList(u8) = .empty;
        for (u.open.items[from..], 0..) |i, n| try out.print(u.a, "`{s}`{s} uses ", .{ u.forms[i].name, if (n == 0) "" else ", which" });
        try out.print(u.a, "`{s}`", .{u.forms[found].name});
        return out.items;
    }

    /// "the spec `priced` has :qty and :item", which is a `noun`.
    fn argumentsOf(a: std.mem.Allocator, noun: []const u8, name: []const u8, args: []const form.Arg) Error![]const u8 {
        var own: std.ArrayList([]const u8) = .empty;
        for (args) |arg| if (!arg.of_use) try own.append(a, arg.name);
        if (own.items.len == 0) return a.print("the {s} `{s}` has none", .{ noun, name });
        var out: std.ArrayList(u8) = .empty;
        try out.print(a, "the {s} `{s}` has ", .{ noun, name });
        for (own.items, 0..) |arg, i| try out.print(a, "{s}:{s}", .{ if (i == 0) "" else if (i + 1 == own.items.len) " and " else ", ", arg });
        return out.items;
    }

    /// What the names of the arguments of the spec or contract `name` that `p`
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

    /// Join the CONFIG of `used`, the spec `name`, to that of `p`, whose body
    /// gives it `arguments`, made of those of `contract` for a state.
    fn join(w: *Walk, loc: SrcLoc, name: []const u8, used: *form.Payload, arguments: Arguments, contract: ?Arguments) Error!void {
        const u = w.u;
        const a = u.a;
        var out: std.ArrayList(form.Setting) = .fromOwnedSlice(w.p.body().?.config);
        next: for (used.body().?.config) |*setting| {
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
                joined.value = try w.closed(loc, name, used, setting, arguments, contract, &joined.takes) orelse continue;
            }
            try out.append(a, joined);
        }
        w.p.body().?.config = out.items;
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
        return namedOf(a, w.u.module, setting.value, ids, .may);
    }

    /// The VALUE of `setting` where the arguments of `p` are known, before
    /// its body runs:
    ///
    ///   (let ((GIVEN TYPE (with-effects (alloc) WRITTEN))...)
    ///     (let ((ARG TYPE GIVEN)...) VALUE))
    ///
    /// For a state the GIVENs of `contract` that a WRITTEN reads come first.
    ///
    /// WRITTEN is evaluated here besides in the body, so it may have no
    /// effect. Null when it cannot be: it reads what the body binds around the
    /// `use`. Where only DFL can tell, that is refused later (`form.Late`), as
    /// is what the body narrows there. `given_to`: the GIVENs, which are to be
    /// right for every input (start.zig).
    fn closed(w: *Walk, loc: SrcLoc, name: []const u8, used: *form.Payload, setting: *const form.Setting, arguments: Arguments, contract: ?Arguments, given_to: *[]const form.Taken) Error!?Node {
        const u = w.u;
        const a = u.a;
        const params = used.function.function_definition.arglist.arg[1..];
        var inner: std.ArrayList(Parser.LetBindingNode) = .empty;
        const takes_it = try a.alloc(bool, params.len);
        for (params, arguments.types, arguments.values, takes_it) |param, t, value, *is| {
            const own = param.value.arg;
            is.* = try namedOf(a, u.module, setting.value, &.{own.name}, .may) != null;
            if (is.*) try inner.append(a, try u.binding(loc, own.name, t, value));
        }

        var c: Closing = .{ .w = w, .name = name, .setting = setting };
        if (contract) |of| for (of.args, of.types, of.given) |arg, t, g| if (g) |is| {
            for (arguments.given, takes_it) |state_given, taken| {
                if (taken) if (state_given) |state_is| if (try namedOf(a, u.module, state_is.value, &.{is.id}, .may) != null) break;
            } else continue;
            try c.add(arg, t, is, true);
        };
        for (arguments.args, arguments.types, arguments.given, takes_it) |arg, t, g, taken| {
            // What a state is given reads only what is `contract`'s.
            if (taken) if (g) |is| try c.add(arg, t, is, contract == null);
        }
        if (!c.known) return null;
        given_to.* = c.taken.items;
        return try u.let(loc, c.bindings.items, try u.let(loc, inner.items, setting.value));
    }

    /// The GIVENs of a CONFIG's VALUE that the body of `w` gives the spec or
    /// the state `name`.
    const Closing = struct {
        w: *Walk,
        name: []const u8,
        setting: *const form.Setting,
        bindings: std.ArrayList(Parser.LetBindingNode) = .empty,
        taken: std.ArrayList(form.Taken) = .empty,
        /// Whether each is known before the body runs.
        known: bool = true,

        /// Add `is`, for the argument `arg`. `of_body`: whether it is written
        /// in the body, and so may read what that binds.
        fn add(c: *Closing, arg: form.Arg, t: *Node, is: Given, of_body: bool) Error!void {
            const w = c.w;
            const u = w.u;
            const a = u.a;
            if (of_body) {
                if (try namedOf(a, u.module, is.value, w.locals.items, .does)) |late| {
                    c.known = false;
                    return w.refuse(is.at, kinds.late_argument, arg.name, try w.whyLate(c.name, c.setting, try a.print("`{s}`", .{dfl.Resolver.lastComponent(u.module.symbol_table.get(late))})));
                }
                try w.late.append(a, .{ .given = is.id, .refused = .{
                    .loc = is.at,
                    .problem = .{ .kind = kinds.late_argument, .name = arg.name, .detail = try w.whyLate(c.name, c.setting, "what it reads, as the body binds or narrows it,") },
                } });
            }
            try c.taken.append(a, .{
                .given = is.id,
                .arg = arg.name,
                .loc = is.at,
                .detail = try a.print("the CONFIG of `{s}`, which the SUT starts with, sets `{s}` by it", .{ c.name, c.setting.path }),
            });
            const body = try a.dupe(Node, &.{is.value});
            try c.bindings.append(a, try u.binding(is.at, is.id, t, .{ .progn = .{ .loc = is.at, .body = body, .effects = .{ .alloc = true } } }));
        }
    };

    /// Why the CONFIG of the spec `name` cannot have a value that reads `what`.
    fn whyLate(w: *Walk, name: []const u8, setting: *const form.Setting, what: []const u8) Error![]const u8 {
        return w.u.a.print("the CONFIG of `{s}`, which the SUT starts with, sets `{s}` by it, and {s} has its value only then: give a value made of the arguments of `{s}`", .{ name, setting.path, what, w.p.name });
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
            arg.* = .{ .name = g.name, .loc = own.loc, .of_use = true, .live = g.live };
            node.* = Uses.ref(own.loc, own.name);
            item.* = .{ .loc = own.loc, .name = own.name, .ignorable = true };
        }
        const own = p.body().?;
        own.args = try std.mem.concat(a, form.Arg, &.{ own.args, args });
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
fn namedOf(a: std.mem.Allocator, module: *Module, node: Node, names: []const u64, sure: Names.Sure) error{OutOfMemory}!?u64 {
    var n: Names = .{ .a = a, .module = module, .names = names, .sure = sure };
    return n.in(node);
}

const Names = struct {
    a: std.mem.Allocator,
    module: *Module,
    names: []const u64,
    sure: Sure,
    bound: std.ArrayList(u64) = .empty,

    /// Whether a name counts that the `node` only `may` have, or one it
    /// `does`: a `var` binds its name in the first form of its body or not
    /// (`form.Late`).
    const Sure = enum { may, does };
    const Error = error{OutOfMemory};

    fn in(n: *Names, part: anytype) Error!?u64 {
        const Part = @TypeOf(part);
        const outer = n.bound.items.len;
        defer n.bound.shrinkRetainingCapacity(outer);
        switch (Part) {
            Parser.RefNode => return if (std.mem.findScalar(u64, n.names, part.symbol_id) != null and std.mem.findScalar(u64, n.bound.items, part.symbol_id) == null) part.symbol_id else null,
            Parser.FunctionCallNode => return n.inCall(part, false),
            Parser.LetNode => {
                for (part.bindings) |b| {
                    if (b.type) |t| if (try n.in(t.*)) |found| return found;
                    if (try n.in(b.value.*)) |found| return found;
                    if (part.var_form and part.body.len > 0 and n.sure == .may) if (try n.in(part.body[0])) |found| return found;
                    try n.bound.append(n.a, b.name);
                }
                return try n.in(part.body) orelse n.in(part.cleanups);
            },
            Parser.LambdaNode => {
                for (part.arglist.arg) |component| if (component.tag == .arg) try n.bound.append(n.a, component.value.arg.name);
                return n.in(part.body);
            },
            // What no expression has in it, or no name.
            Parser.ExtensionNode, Parser.ArglistNode, Parser.SrcLoc, Parser.IgnoreNode => return null,
            else => {},
        }
        switch (@typeInfo(Part)) {
            .@"struct" => |s| inline for (s.field_names) |field| {
                if (try n.in(@field(part, field))) |found| return found;
            },
            .@"union" => |u| if (u.tag_type != null) switch (part) {
                inline else => |payload| return n.in(payload),
            },
            .optional => if (part) |payload| return n.in(payload),
            .pointer => |pointer| switch (pointer.size) {
                .one => if (@typeInfo(pointer.child) != .@"opaque" and @typeInfo(pointer.child) != .@"fn") return n.in(part.*),
                .slice => if (pointer.child != u8) for (part) |item| {
                    if (try n.in(item)) |found| return found;
                },
                else => {},
            },
            else => {},
        }
        return null;
    }

    /// `threaded`: whether `written` is a step that is written without its
    /// first argument.
    fn inCall(n: *Names, written: Parser.FunctionCallNode, threaded: bool) Error!?u64 {
        const call = try handlers.unthreaded(n.a, n.module, written);
        const given = handlers.givesFirst(n.module.function_table.get(call.name));
        const outer = n.bound.items.len;
        if (try n.in(call.instantiation)) |found| return found;
        for (call.params, 0..) |param, i| {
            defer n.bound.shrinkRetainingCapacity(outer);
            try bindImplicit(n.a, n.module, &n.bound, &call, i, threaded);
            const found = if (i > 0 and param == .function_call) try n.inCall(param.function_call, given) else try n.in(param);
            if (found != null) return found;
        }
        return null;
    }
};
