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

//! What a `use` gives a CONFIG must be right for every input of the spec it is in
//! (KWSPEC design §14.2).
//!
//! The SUT starts with the CONFIG, before the body runs, so the value is
//! evaluated for each input, whatever the body tests around the `use` (use.zig,
//! `closed`). One that is right for some inputs only is refused at the `use`. DFL
//! would not refuse it: it infers that the function with the value takes those
//! inputs alone, and gen.zig generates no others.
//!
//! What the type checker found of that function, `NAME%value-K` (registry.zig),
//! tells it:
//!
//! - that it does not take all of an argument's type: refused, always;
//! - that it is not known to be of the type of the used spec's argument, or not
//!   to fail. Refused when an argument is given as it is, or when the body has
//!   tested what the value is made of before it comes to the `use`: it may be
//!   right only after that test. Else it fails in the body as well.

const std = @import("std");
const dfl = @import("dfl");
const form = @import("form.zig");
const handlers = @import("handlers.zig");
const Checker = dfl.Typecheck.Checker;
const Resolver = dfl.Resolver.Resolver;
const Env = Resolver.Environment;
const EnvObject = Env.EnvObject;
const EnvType = Env.EnvType;
const IrNode = dfl.Ir.IrNode;

const partial_argument: dfl.Resolver.Diagnostic.Kind = .{ .extension = &.{ .name = "partial_argument", .description = "a CONFIG takes a value that is not right for every input, of the argument" } };

/// Report what the `use`s of the spec `p` give a CONFIG and may not.
pub fn check(a: std.mem.Allocator, module: *dfl.Resolver.PreparedModule, resolver: *Resolver, checker: *Checker, p: *form.Payload) !void {
    const id = p.function.function_definition.name;
    const spec = resolver.root.lookupFn(id) orelse return;
    for (p.config(), 0..) |setting, k| {
        if (setting.takes.len == 0) continue;
        const name = try a.print("{s}%value-{d}", .{ module.function_table.get(id), k });
        const function = resolver.root.lookupFn(try module.function_table.add(name)) orelse continue;
        const v: Value = .{ .a = a, .resolver = resolver, .checker = checker, .p = p, .spec = spec, .function = function };
        try v.judge(setting.takes);
    }
}

/// The objects of a function that some of its arguments tell something of:
/// made of one, or set only where one is tested.
const Told = struct {
    a: std.mem.Allocator,
    objects: std.AutoHashMapUnmanaged(*const EnvObject, void) = .empty,
    /// The binding whose value does not count.
    except: ?u64,
    failed: bool = false,

    fn by(a: std.mem.Allocator, function: *const EnvObject, arguments: []const u64, except: ?u64) !Told {
        var t: Told = .{ .a = a, .except = except };
        for (function.function.env.objects.items) |object| {
            if (object.* == .argument and std.mem.findScalar(u64, arguments, object.argument.name) != null) try t.objects.put(a, object, {});
        }
        while (true) {
            const before = t.objects.count();
            _ = follow(function.function.body.items, .{ .t = &t, .tested = false });
            if (t.failed) return error.OutOfMemory;
            if (t.objects.count() == before) return t;
        }
    }

    const Follow = struct { t: *Told, tested: bool };

    /// Add those that `nodes` bind or set. Always false, to see all of them.
    fn follow(nodes: []const *IrNode, in: Follow) bool {
        const t = in.t;
        for (nodes) |node| {
            const tested = in.tested or t.testedBy(node);
            switch (node.*) {
                .let => |let| for (let.bindings.items) |b| {
                    if (b.object.local.name != t.except and (tested or t.isIn(b.init))) t.add(b.object);
                },
                .assign => |assign| if (tested or t.isIn(assign.value)) t.add(assign.target),
                .foreach => |foreach| if (tested) t.add(foreach.element),
                .typecase => |typecase| if (tested) {
                    for (typecase.clauses.items) |clause| if (clause.shadow) |shadow| t.add(shadow);
                    if (typecase.default_shadow) |shadow| t.add(shadow);
                },
                else => {},
            }
            _ = handlers.anyPart(node, Follow{ .t = t, .tested = tested }, follow);
        }
        return false;
    }

    fn add(t: *Told, object: *const EnvObject) void {
        t.objects.put(t.a, object, {}) catch {
            t.failed = true;
        };
    }

    /// Whether one tells what of `node` runs.
    fn testedBy(t: *const Told, node: *const IrNode) bool {
        return switch (node.*) {
            .cond => |cond| for (cond.clauses.items) |clause| {
                if (t.isIn(clause.condition)) break true;
            } else false,
            .typecase => |typecase| t.isIn(typecase.subject),
            .foreach => |foreach| t.isIn(foreach.sequence),
            .@"while" => |loop| t.isIn(loop.condition),
            .@"catch" => |c| t.isIn(c.body),
            .call => |call| call.target.* == .intrinsic and switch (call.target.intrinsic.kind) {
                .@"or", .@"and" => for (call.arguments.items) |operand| {
                    if (t.isIn(operand)) break true;
                } else false,
                else => false,
            },
            else => false,
        };
    }

    /// Whether `node` reads one.
    fn isIn(t: *const Told, node: *IrNode) bool {
        return isRead(&.{node}, t);
    }

    fn isRead(nodes: []const *IrNode, t: *const Told) bool {
        for (nodes) |node| switch (node.*) {
            .ref => |ref| if (t.objects.contains(ref.target)) return true,
            .let => |let| {
                for (let.bindings.items) |b| if (b.object.local.name != t.except and t.isIn(b.init)) return true;
                if (isRead(let.body.items, t) or isRead(let.cleanups.forms, t)) return true;
            },
            else => if (handlers.anyPart(node, t, isRead)) return true,
        };
        return false;
    }
};

/// The value of a setting of the spec `p`: `function` gives it, `spec` is the
/// function with the body.
const Value = struct {
    a: std.mem.Allocator,
    resolver: *Resolver,
    checker: *Checker,
    p: *const form.Payload,
    spec: *const EnvObject,
    function: *const EnvObject,

    fn judge(v: *const Value, takes: []const form.Taken) !void {
        const refused = try v.a.alloc(bool, takes.len);
        @memset(refused, false);
        var arguments: std.ArrayList(u64) = .empty;
        for (v.p.what.spec.args, v.p.configure.function_definition.arglist.arg) |arg, param| {
            // One that a `use` does not give is as the used spec has it.
            if (arg.of_use) continue;
            const id = param.value.arg.name;
            try arguments.append(v.a, id);
            const object = for (v.function.function.env.objects.items) |object| {
                if (object.* == .argument and object.argument.name == id) break object;
            } else continue;
            const only = v.checker.refinementFor(object);
            if (only == null and v.checker.guardedRefinementsFor(object).len == 0) continue;
            const told: Told = try .by(v.a, v.function, &.{id}, null);
            for (takes, refused) |taken, *is| if (told.isIn(bindingOf(v.function, taken.given).?.init)) {
                is.* = true;
                try v.refuse(taken, if (only) |set|
                    try v.a.print("it is right only when `{s}` is in {s}", .{ arg.name, try set.describe(v.a) })
                else
                    try v.a.print("it is not right for some values of `{s}`", .{arg.name}));
                break;
            };
        }
        for (takes, refused) |taken, is| if (!is) {
            if (try v.unshown(taken.given, arguments.items)) |why| try v.refuse(taken, why);
        };
    }

    fn refuse(v: *const Value, taken: form.Taken, why: []const u8) !void {
        const detail = try v.a.print("{s} before the body has tested anything, and {s}: give the argument of `{s}` a type that says so, or test it in the value, as with a `typecase`", .{ taken.detail, why, v.p.name });
        try v.resolver.ctx.diagFullAt(partial_argument, .err, taken.loc, taken.arg, "", detail);
    }

    /// What is not known of the value given as `given`, when that is a reason
    /// to refuse it. `arguments` are those of the spec.
    fn unshown(v: *const Value, given: u64, arguments: []const u64) !?[]const u8 {
        const binding = bindingOf(v.function, given).?;
        var read: std.ArrayList(u64) = .empty;
        var told: std.ArrayList(Told) = .empty;
        for (arguments) |id| {
            const by: Told = try .by(v.a, v.function, &.{id}, null);
            if (!by.isIn(binding.init)) continue;
            try read.append(v.a, id);
            try told.append(v.a, by);
        }
        // The same for every input, and so in the body.
        if (read.items.len == 0) return null;
        const before: Told = try .by(v.a, v.spec, read.items, given);
        const tested = isTested(v.spec.function.body.items, .{ .v = v, .told = &before, .given = given });

        const t = binding.object.local.ltype;
        var results: std.ArrayList(Result) = .empty;
        try v.resultsOf(&results, binding.init, null);
        const unknown = try v.isUndecided(t) or v.checker.runtimeCheckFor(binding.init) != null;
        if (unknown or v.checker.storedLengthsFor(binding.init).len > 0) {
            for (results.items) |result| {
                const of_argument = result.node.* == .ref and result.node.ref.target.* == .argument;
                switch (isTestedBy(told.items, result.node, result.tests)) {
                    .is_not_told => continue,
                    .no => if (!tested and !of_argument) continue,
                    // DFL does not follow what a test says of a length.
                    .yes => if (!tested or !unknown) continue,
                }
                const has = try v.checker.staticType(result.node);
                if (has != null and try v.holds(has.?, t)) continue;
                return try v.a.print("DFL does not know it to be of the type {s} then", .{try v.resolver.root.typeText(t)});
            }
        }
        if (!tested) return null;

        var unproved: std.AutoHashMapUnmanaged(usize, void) = .empty;
        for (v.resolver.ctx.diagnostics.items) |d| if (d.kind == .needs_runtime_check) try unproved.put(v.a, d.site, {});
        for (results.items) |result| _ = unproved.remove(@intFromPtr(result.node));
        if (isAmong(&.{binding.init}, &unproved)) return "DFL does not know that what it calls takes what it is given then";
        var errors: std.ArrayList([]const u8) = .empty;
        try v.checker.nodeLeavingErrors(binding.init, &errors);
        for (errors.items) |name| if (!dfl.Builtins.isBaseError(name)) return try v.a.print("it may raise :{s}", .{name});
        if (mayStop(&.{binding.init}, .{ .v = v, .told = told.items, .tests = null })) return "it may divide by zero, or read past an end, then";
        return null;
    }

    /// A node a value may come from, and what is around it there.
    const Result = struct { node: *IrNode, tests: ?*const Tests };

    fn resultsOf(v: *const Value, out: *std.ArrayList(Result), node: *IrNode, outer: ?*const Tests) !void {
        const tests = try v.a.create(Tests);
        tests.* = .{ .node = node, .outer = outer };
        switch (node.*) {
            .let, .block => {
                const tail = node.valueTail();
                if (tail != node) return v.resultsOf(out, tail, tests);
            },
            .cond => |cond| {
                for (cond.clauses.items) |clause| try v.resultsOf(out, clause.value, tests);
                return;
            },
            .typecase => |typecase| {
                for (typecase.clauses.items) |clause| if (IrNode.bodyValue(clause.body.items, null)) |last| try v.resultsOf(out, last, tests);
                if (typecase.default_body) |default| try v.resultsOf(out, default, tests);
                return;
            },
            .@"catch" => |c| {
                try v.resultsOf(out, c.body, tests);
                for (c.clauses.items) |clause| try v.resultsOf(out, clause.value, tests);
                return;
            },
            .ref => |ref| if (ref.target.* == .local and !ref.target.local.assigned) {
                if (bindingOf(v.function, ref.target.local.name)) |b| if (b.object == ref.target) return v.resultsOf(out, b.init, tests);
            },
            else => {},
        }
        try out.append(v.a, .{ .node = node, .tests = outer });
    }

    /// Whether the type `t` says something of a value that the checker has no
    /// set of numbers or lengths for.
    fn isUndecided(v: *const Value, t: *EnvType) !bool {
        return switch (t.*) {
            .trait => |trait| try v.checker.traitAcceptance(t) == .opaque_trait or try v.isUndecided(trait.arg_type),
            .intersection => |both| both.opaque_type or for (both.parts.items) |part| {
                if (try v.isUndecided(part)) break true;
            } else false,
            .type_union => |either| for (either.parts.items) |part| {
                if (part.* == .trait or try v.isUndecided(part)) break true;
            } else false,
            .complement => true,
            else => false,
        };
    }

    /// Whether every value of the type `has` is one of `t`, by their names.
    fn holds(v: *const Value, has: *EnvType, t: *EnvType) error{OutOfMemory}!bool {
        if (has == t) return true;
        // A name's text is without its module.
        const root = v.resolver.root;
        if (Env.typeName(has) == Env.typeName(t) and std.mem.eql(u8, try root.typeText(has), try root.typeText(t))) return true;
        switch (has.*) {
            .type_union => |either| return for (either.parts.items) |part| {
                if (!try v.holds(part, t)) break false;
            } else true,
            .intersection => |both| for (both.parts.items) |part| if (try v.holds(part, t)) return true,
            .trait => |trait| if (try v.holds(trait.arg_type, t)) return true,
            else => {},
        }
        return switch (t.*) {
            .type_union => |either| for (either.parts.items) |part| {
                if (try v.holds(has, part)) break true;
            } else false,
            .intersection => |both| for (both.parts.items) |part| {
                if (!try v.holds(has, part)) break false;
            } else true,
            else => false,
        };
    }
};

/// The nodes around one, from the innermost.
const Tests = struct { node: *const IrNode, outer: ?*const Tests };

/// Whether `tests` test an argument that `node` is made of. `told`: what each
/// argument tells something of.
fn isTestedBy(told: []const Told, node: *IrNode, tests: ?*const Tests) enum { is_not_told, no, yes } {
    var is_told = false;
    for (told) |*by| if (by.isIn(node)) {
        is_told = true;
        var next = tests;
        while (next) |test_| : (next = test_.outer) if (by.testedBy(test_.node)) return .yes;
    };
    return if (is_told) .no else .is_not_told;
}

const Binding = std.meta.Elem(@FieldType(@FieldType(@FieldType(IrNode, "let"), "bindings"), "items"));

/// The binding `name` in the body of `function`.
fn bindingOf(function: *const EnvObject, name: u64) ?Binding {
    var found: ?Binding = null;
    _ = findBinding(function.function.body.items, .{ .name = name, .found = &found });
    return found;
}

fn findBinding(nodes: []const *IrNode, sought: struct { name: u64, found: *?Binding }) bool {
    for (nodes) |node| {
        if (node.* == .let) for (node.let.bindings.items) |b| if (b.object.local.name == sought.name) {
            sought.found.* = b;
            return true;
        };
        if (handlers.anyPart(node, sought, findBinding)) return true;
    }
    return false;
}

/// Whether what `told` has is tested around the binding `given`, which is in
/// `nodes`, or by what runs before it and may leave the body. `nodes` run one
/// after the other.
fn isTested(nodes: []const *IrNode, in: struct { v: *const Value, told: *const Told, given: u64 }) bool {
    for (nodes, 0..) |node, i| {
        var found: ?Binding = null;
        if (!findBinding(&.{node}, .{ .name = in.given, .found = &found })) continue;
        for (nodes[0..i]) |earlier| if (in.told.isIn(earlier) and mayLeave(in.v, earlier)) return true;
        if (node.* == .let) for (node.let.bindings.items) |b| {
            if (b.object.local.name != in.given and in.told.isIn(b.init) and mayLeave(in.v, b.init)) return true;
        };
        return in.told.testedBy(node) or handlers.anyPart(node, in, isTested);
    }
    return false;
}

/// Whether what comes after `node` may not run.
fn mayLeave(v: *const Value, node: *IrNode) bool {
    var errors: std.ArrayList([]const u8) = .empty;
    v.checker.nodeLeavingErrors(node, &errors) catch return true;
    return errors.items.len > 0 or hasReturn(&.{node}, {});
}

fn hasReturn(nodes: []const *IrNode, none: void) bool {
    return for (nodes) |node| {
        if (node.returnedValue() != null or handlers.anyPart(node, none, hasReturn)) break true;
    } else false;
}

fn isAmong(nodes: []const *IrNode, sites: *const std.AutoHashMapUnmanaged(usize, void)) bool {
    return for (nodes) |node| {
        if (sites.contains(@intFromPtr(node)) or handlers.anyPart(node, sites, isAmong)) break true;
    } else false;
}

/// Whether `nodes`, parts of a value, have an operation that stops the program
/// on some operands, of which the checker says nothing, on what the value does
/// not test, of the arguments in `told`.
fn mayStop(nodes: []const *IrNode, in: struct { v: *const Value, told: []const Told, tests: ?*const Tests }) bool {
    for (nodes) |node| {
        if (node.* == .call and node.call.target.* == .intrinsic) {
            const operands = node.call.arguments.items;
            switch (node.call.target.intrinsic.kind) {
                .div, .floor_div => for (operands[@min(1, operands.len -| 1)..]) |divisor| {
                    if (isTestedBy(in.told, divisor, in.tests) == .no and !isNeverZero(in.v, divisor)) return true;
                },
                .subseq, .bytes_ref => for (operands) |operand| if (isTestedBy(in.told, operand, in.tests) == .no) return true,
                else => {},
            }
        }
        const tests: Tests = .{ .node = node, .outer = in.tests };
        var inner = in;
        inner.tests = &tests;
        if (handlers.anyPart(node, inner, mayStop)) return true;
    }
    return false;
}

fn isNeverZero(v: *const Value, node: *IrNode) bool {
    const t = (v.checker.staticType(node) catch null) orelse return false;
    const meaning = v.checker.interpretType(t) catch return false;
    return meaning.set == .numeric and !meaning.set.numeric.contains(0);
}
