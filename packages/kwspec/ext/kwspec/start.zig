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
//! tells it. Refused is a value
//!
//! - that the function has for some of an argument's type only;
//! - that is not shown to be of the type of the used spec's argument;
//! - with an operation, its own or of what it calls, that is not shown to work:
//!   a check that DFL did not prove, a division, a read, an error (`Faults`).
//!
//! It is shown by the types of the arguments, and by what the value itself has
//! tested on the way to where it is needed. What the body tests is no part of
//! the function, and so shows nothing.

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
const IntervalSet = dfl.IntervalSet.IntervalSet;

const partial_argument: dfl.Resolver.Diagnostic.Kind = .{ .extension = &.{ .name = "partial_argument", .description = "a CONFIG takes a value that is not right for every input, of the argument" } };

/// Report what the `use`s of the spec `p` give a CONFIG and may not.
pub fn check(a: std.mem.Allocator, module: *dfl.Resolver.PreparedModule, resolver: *Resolver, checker: *Checker, p: *form.Payload) !void {
    const id = p.function.function_definition.name;
    for (p.config(), 0..) |setting, k| {
        if (setting.takes.len == 0) continue;
        const name = try a.print("{s}%value-{d}", .{ module.function_table.get(id), k });
        const function = resolver.root.lookupFn(try module.function_table.add(name)) orelse continue;
        const v: Value = .{ .a = a, .resolver = resolver, .checker = checker, .p = p, .function = function };
        try v.judge(setting.takes);
    }
}

/// The objects of a function that one of them tells something of: made of it,
/// or set only where it is tested.
const Told = struct {
    a: std.mem.Allocator,
    objects: std.AutoHashMapUnmanaged(*const EnvObject, void) = .empty,
    failed: bool = false,

    fn by(a: std.mem.Allocator, function: *const EnvObject, object: *const EnvObject) !Told {
        var t: Told = .{ .a = a };
        try t.objects.put(a, object, {});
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
                    if (tested or t.isIn(b.init)) t.add(b.object);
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
            else => if (handlers.anyPart(node, t, isRead)) return true,
        };
        return false;
    }
};

/// The value of a setting of the spec `p`, which `function` gives.
const Value = struct {
    a: std.mem.Allocator,
    resolver: *Resolver,
    checker: *Checker,
    p: *const form.Payload,
    function: *EnvObject,

    fn judge(v: *const Value, takes: []const form.Taken) !void {
        const refused = try v.a.alloc(bool, takes.len);
        @memset(refused, false);
        for (v.p.what.spec.args, v.p.configure.function_definition.arglist.arg) |arg, param| {
            // One that a `use` does not give is as the used spec has it.
            if (arg.of_use) continue;
            const object = for (v.function.function.env.objects.items) |object| {
                if (object.* == .argument and object.argument.name == param.value.arg.name) break object;
            } else continue;
            const only = v.checker.refinementFor(object);
            if (only == null and v.checker.guardedRefinementsFor(object).len == 0) continue;
            const told: Told = try .by(v.a, v.function, object);
            for (takes, refused) |taken, *is| if (told.isIn(bindingOf(v.function, taken.given).?.init)) {
                is.* = true;
                try v.refuse(taken, if (only) |set|
                    try v.a.print("it is right only when `{s}` is in {s}", .{ arg.name, try set.describe(v.a) })
                else
                    try v.a.print("it is not right for some values of `{s}`", .{arg.name}));
                break;
            };
        }
        var faults: Faults = .{ .v = v };
        for (try faults.find()) |fault| {
            // One in what a `use` gives is of that, else of what it is made of.
            const of = for (takes, 0..) |taken, i| {
                if (isAmong(&.{bindingOf(v.function, taken.given).?.init}, fault.at)) break i;
            } else for (takes, 0..) |taken, i| {
                const told: Told = try .by(v.a, v.function, bindingOf(v.function, taken.given).?.object);
                if (told.isIn(fault.at)) break i;
            } else continue;
            if (refused[of]) continue;
            refused[of] = true;
            try v.refuse(takes[of], fault.why);
        }
    }

    fn refuse(v: *const Value, taken: form.Taken, why: []const u8) !void {
        const detail = try v.a.print("{s} before the body has tested anything, and {s}: give the argument of `{s}` a type that says so, or test it in the value, as with a `typecase`", .{ taken.detail, why, v.p.name });
        try v.resolver.ctx.diagFullAt(partial_argument, .err, taken.loc, taken.arg, "", detail);
    }
};

/// What may go wrong as a value is computed, for some input, that neither it
/// nor what it calls has made sure of where that runs. `at`: the node of the
/// value's function that it comes from.
const Fault = struct { at: *IrNode, why: []const u8 };

/// Finds the faults of `v`. DFL says of its own checks which it did not prove
/// (`Checker.strictSignaturesOf`: what `(declare (strict))` would refuse). It
/// has none for what Zig stops at (`stops`), for a trait it has no set of
/// numbers or lengths for in a `let` (`holdsType`), nor for an error.
const Faults = struct {
    v: *const Value,
    found: std.ArrayList(Fault) = .empty,
    /// Where DFL has a check that it did not prove and that is no fault: it is
    /// proved here, or a `catch` takes its failure, as it raises. An argument
    /// of a call whose check does raise, and is caught by none, has false.
    settled: std.AutoHashMapUnmanaged(usize, bool) = .empty,
    /// What was gone into from the node of the value's function being visited.
    seen: std.AutoHashMapUnmanaged(struct { body: usize, caught: bool }, void) = .empty,
    failed: ?anyerror = null,

    const In = struct {
        f: *Faults,
        /// The node of the value's function that calls what is visited; null
        /// for that function itself.
        from: ?*IrNode = null,
        /// The function or the trait visited, when it is another.
        name: []const u8 = "",
        catches: ?*const Catch = null,

        fn catching(in: In, name: []const u8) bool {
            var next = in.catches;
            while (next) |c| : (next = c.outer) if (Checker.catchHandles(c.clauses, name)) return true;
            return false;
        }
    };

    /// The `catch`es around a node, from the innermost.
    const Catch = struct { clauses: []const IrNode.CatchClause, outer: ?*const Catch };

    fn find(f: *Faults) ![]const Fault {
        const function = f.v.function;
        _ = walk(function.function.body.items, .{ .f = f });
        if (f.failed) |err| return err;
        for ((try f.v.checker.strictSignaturesOf(&.{function}))[0]) |hazard| {
            const settled = if (hazard.kind == .trap) null else f.settled.get(hazard.origin);
            if (settled == true or hazard.kind == .trap and callsValue(@ptrFromInt(hazard.origin))) continue;
            try f.add(@ptrFromInt(hazard.via), if (hazard.kind == .trap)
                try f.v.a.print("it may stop the harness then ({s})", .{hazard.what})
            else if (settled != null)
                "DFL does not know that what it calls takes what it is given then"
            else
                // After what is checked, which is in a function of a name made up.
                try f.v.a.print("DFL does not know that it passes a check then ({s})", .{if (std.mem.cut(u8, hazard.what, ": ")) |parts| parts[1] else hazard.what}), hazard.path);
        }
        return f.found.items;
    }

    /// Whether `node` calls a function that is a value. DFL knows nothing of
    /// such a function, but it is one of those written in what is visited, as
    /// no input is one, and each was visited where it is.
    fn callsValue(node: *const IrNode) bool {
        return node.* == .call and node.call.target.* == .intrinsic and switch (node.call.target.intrinsic.kind) {
            .funcall, .mapcar, .filter => true,
            else => false,
        };
    }

    fn add(f: *Faults, at: *IrNode, why: []const u8, name: []const u8) !void {
        const a = f.v.a;
        try f.found.append(a, .{ .at = at, .why = if (name.len > 0) try a.print("{s}, in `{s}`", .{ why, name }) else why });
    }

    /// Always false, to see all of `nodes`.
    fn walk(nodes: []const *IrNode, in: In) bool {
        for (nodes) |node| in.f.visit(node, in) catch |err| {
            in.f.failed = err;
        };
        return false;
    }

    fn visit(f: *Faults, node: *IrNode, in: In) anyerror!void {
        const at = in.from orelse node;
        switch (node.*) {
            .@"catch" => |c| {
                const around: Catch = .{ .clauses = c.clauses.items, .outer = in.catches };
                var body = in;
                body.catches = &around;
                _ = walk(&.{c.body}, body);
                for (c.clauses.items) |clause| _ = walk(&.{clause.value}, in);
                return;
            },
            .call => |call| {
                if (in.from == null) try f.raises(node, in);
                // What raises in it panics, whatever is around it.
                if (Checker.nothrowOperand(node)) |operand| {
                    var body = in;
                    body.catches = null;
                    _ = walk(&.{operand}, body);
                    return;
                }
                switch (call.target.*) {
                    .intrinsic => |i| {
                        if (try f.stops(i.kind, node)) |why| try f.add(at, why, in.name);
                        if (stored(node)) |store| if (store.list) if (try f.v.checker.staticType(store.into)) |list| {
                            // Of any other element DFL says whether it is.
                            if (try f.v.resolver.root.sequenceOf(list)) |sequence| if (refinesParts(sequence.element)) try f.holdsType(store.element, sequence.element, at, in.name);
                        };
                    },
                    .function => if (Env.literalOf(call.target)) |of| {
                        try f.holdsSlots(of, call.arguments.items, at, in.name);
                    } else {
                        try f.settleArguments(call.target, call.arguments.items, at, in);
                        try f.enter(call.target, at, in);
                    },
                    .variant_constructor => |variant| if (call.arguments.items.len == 1) {
                        const payload = variant.owner.@"union".variants.items[variant.index].payload;
                        if (refinesParts(payload)) try f.holdsType(call.arguments.items[0], payload, at, in.name);
                    },
                    .deferred => try f.add(at, "only as it runs is it known what it calls", in.name),
                    else => {},
                }
            },
            .func_ref => |ref| if (ref.target.* == .intrinsic) switch (ref.target.intrinsic.kind) {
                .div, .floor_div, .split, .bytes_ref, .bytes_slice, .sum => try f.add(at, "it is not known what an operation is given then", in.name),
                else => {},
            } else try f.enter(ref.target, at, in),
            .let => |let| for (let.bindings.items) |b| {
                if (!b.object.local.inferred) try f.holdsType(b.init, b.object.local.ltype, in.from orelse b.init, in.name);
            },
            .struct_literal => |literal| try f.holdsSlots(literal.stype, literal.fields.items, at, in.name),
            // What DFL has no set of numbers for. Of a number it says itself.
            .assign => |assign| if (if (f.v.checker.assignmentCheck(node)) |check_| check_.test_type else if (try f.isUndecided(assign.target.local.ltype)) assign.target.local.ltype else null) |t| {
                const lengths: []const Checker.LengthCheck = if (try f.v.checker.typeLengths(t)) |set| &.{.{ .path = &.{}, .set = set }} else &.{};
                const shown = try f.isShown(assign.value, t, lengths);
                if (!shown) try f.add(at, try f.notOfType(t), in.name);
                try f.settled.put(f.v.a, @intFromPtr(node), shown);
            },
            .typecase => |typecase| for (typecase.clauses.items) |clause| try f.enterType(clause.ctype, at, in),
            .trait_test => |t| try f.enterType(t.trait, at, in),
            else => {},
        }
        _ = handlers.anyPart(node, in, walk);
    }

    /// Note which of the `arguments` of a call of `function` it takes, though
    /// DFL does not know, and which it may refuse with no `catch` around that.
    fn settleArguments(f: *Faults, function: *EnvObject, arguments: []const *IrNode, at: *IrNode, in: In) !void {
        const caught = in.catching("refinement-violated");
        for (arguments, 0..) |arg, i| {
            const value = if (arg.* == .keyword_arg) arg.keyword_arg.value else arg;
            const params = function.function.signature.function.args.items;
            const param: ?*EnvType = if (arg.* == .keyword_arg) for (params) |param| {
                if (param.arg_name == arg.keyword_arg.keyword) break param.arg_type;
            } else null else if (i < params.len) params[i].arg_type else null;
            if (param) |t| if (refinesParts(t)) {
                try f.holdsType(value, t, at, in.name);
                continue;
            };
            const shown = caught or arg.* != .keyword_arg and i < params.len and params[i].kind == .positional and for (function.function.env.objects.items) |object| {
                if (object.* == .argument and object.argument.name == params[i].arg_name) break try f.isShown(value, params[i].arg_type, f.v.checker.entryLengthsFor(object));
            } else false;
            const entry = try f.settled.getOrPutValue(f.v.a, @intFromPtr(value), shown);
            entry.value_ptr.* = entry.value_ptr.* and shown;
        }
    }

    fn holdsSlots(f: *Faults, of: *EnvType, fields: []const *IrNode, at: *IrNode, name: []const u8) !void {
        for (fields) |field| if (field.* == .keyword_arg) {
            const t = f.v.checker.slotTypeNamed(of, field.keyword_arg.keyword) orelse continue;
            try f.holdsType(field.keyword_arg.value, t, at, name);
        };
    }

    /// Go into what `function` does, called or given at `at`.
    fn enter(f: *Faults, function: *const EnvObject, at: *IrNode, in: In) !void {
        if (function.* != .function or function.function.extern_effects != null) return;
        if (in.from == null) f.seen.clearRetainingCapacity();
        var inner = in;
        inner.from = at;
        inner.name = f.v.checker.functionName(function);
        // What it checks as it is entered.
        for (function.function.signature.function.args.items) |arg| {
            try f.enterType(arg.arg_type, at, inner);
            if (arg.default) |default| _ = walk(&.{default}, inner);
        }
        const returns = function.function.signature.function.return_type;
        if (refinesParts(returns)) if (IrNode.bodyValue(function.function.body.items, null)) |last| try f.holdsType(last, returns, at, inner.name);
        if (try f.isNew(@intFromPtr(function.function.signature), in)) _ = walk(function.function.body.items, inner);
    }

    /// Go into the predicates that a test for the type `t` at `at` runs.
    fn enterType(f: *Faults, t: *EnvType, at: *IrNode, in: In) !void {
        switch (t.*) {
            .trait => |trait| {
                if (in.from == null) f.seen.clearRetainingCapacity();
                var inner = in;
                inner.from = at;
                inner.name = f.v.checker.symName(trait.name);
                if (try f.isNew(@intFromPtr(trait.body), in)) _ = walk(&.{trait.body}, inner);
                try f.enterType(trait.arg_type, at, inner);
            },
            .complement => |c| try f.enterType(c.inner, at, in),
            inline .intersection, .type_union => |of| for (of.parts.items) |part| try f.enterType(part, at, in),
            else => {},
        }
    }

    fn isNew(f: *Faults, body: usize, in: In) !bool {
        return !(try f.seen.getOrPut(f.v.a, .{ .body = body, .caught = in.catching("refinement-violated") })).found_existing;
    }

    /// The errors that the call `node` itself, and none of its arguments, lets
    /// out of the value.
    fn raises(f: *Faults, node: *IrNode, in: In) !void {
        var errors: std.ArrayList([]const u8) = .empty;
        var of_arguments: std.ArrayList([]const u8) = .empty;
        try f.v.checker.nodeLeavingErrors(node, &errors);
        for (node.call.arguments.items) |arg| try f.v.checker.nodeLeavingErrors(arg, &of_arguments);
        for (errors.items) |name| {
            if (in.catching(name)) continue;
            for (of_arguments.items) |other| {
                if (std.mem.eql(u8, name, other)) break;
            } else try f.add(node, try f.v.a.print("it may raise :{s}", .{name}), "");
        }
    }

    /// How the call `node` of the intrinsic `kind` may stop the harness, where
    /// DFL says nothing of it, or says it where it may say another thing.
    /// Null when it cannot.
    fn stops(f: *Faults, kind: dfl.Builtins.Intrinsic, node: *IrNode) !?[]const u8 {
        const checker = f.v.checker;
        const operands = node.call.arguments.items;
        switch (kind) {
            .subseq => if (!checker.indicesProved(node)) return "it may read past an end then",
            .div, .floor_div => for (operands[@min(1, operands.len)..]) |divisor| {
                if (!try f.isNeverZero(divisor)) return "it may divide by zero then";
            },
            .split => if (operands.len > 0 and (try f.lengthsOf(operands[0])).contains(0)) return "it may split at an empty string then",
            .bytes_ref, .bytes_slice => if (operands.len > 0) {
                // The last byte or bound it asks for, and each before it.
                const lengths = try f.lengthsOf(operands[0]);
                var last: i129 = 0;
                for (operands[1..]) |operand| {
                    const n = checker.constantNum(operand) orelse return "it may read past an end then";
                    if (n != .int or n.int < last) return "it may read past an end then";
                    last = n.int;
                }
                if (kind == .bytes_ref) last += 1;
                if (!try lengths.subsetOf(f.v.a, try .fromInterval(f.v.a, .{ .lo = .incl(last), .hi = .pos_inf }))) return "it may read past an end then";
            },
            // It adds up in 64 bits.
            .sum => {
                const fused = Checker.fusedSumArguments(operands) orelse return "a sum may be too large then";
                const last = IrNode.bodyValue(fused.lambda.lambda.body.items, fused.lambda.lambda.result) orelse return null;
                const int = checker.intTypeOf(last) orelse return if (try checker.floatKind(last) != null) null else "a sum may be too large then";
                if (int.bits > 32) return "a sum may be too large then";
            },
            else => {},
        }
        return null;
    }

    /// Whether DFL proves, of what the path to `divisor` has tested, that it
    /// is not 0. It would where a value enters an `(opaque T)`, so that is what
    /// it is asked, of a function that is only a `let` of one.
    fn isNeverZero(f: *Faults, divisor: *IrNode) !bool {
        const a = f.v.a;
        const checker = f.v.checker;
        if (divisor.* == .call and divisor.call.target.* == .intrinsic and divisor.call.target.intrinsic.kind == .length) {
            return !(try f.lengthsOf(divisor.call.arguments.items[0])).contains(0);
        }
        const divisors = f.v.resolver.root.lookupType(try f.v.resolver.root.source.symbol_table.add("kwspec:divisor")) orelse return error.NoDivisorType;
        const t = try a.create(EnvType);
        t.* = .{ .intersection = .{ .parts = .fromOwnedSlice(try a.dupe(*EnvType, &.{divisors})), .opaque_type = true } };
        const object = try a.create(EnvObject);
        object.* = .{ .local = .{ .name = divisors.trait.name, .ltype = t } };
        const let = try a.create(IrNode);
        let.* = .{ .let = .{
            .env = f.v.function.function.env,
            .bindings = .fromOwnedSlice(try a.dupe(IrNode.LetBinding, &.{.{ .object = object, .init = divisor }})),
            .body = .empty,
        } };
        const function = try a.create(EnvObject);
        function.* = f.v.function.*;
        function.function.body = .fromOwnedSlice(try a.dupe(*IrNode, &.{let}));
        for ((try checker.strictSignaturesOf(&.{function}))[0]) |hazard| if (hazard.origin == @intFromPtr(divisor)) return false;
        return true;
    }

    /// The lengths `node`, a list, a string or a view of one, may have where
    /// it is.
    fn lengthsOf(f: *Faults, node: *IrNode) anyerror!IntervalSet {
        const a = f.v.a;
        const checker = f.v.checker;
        var least: usize = 0;
        if (dfl.Resolver.Resolver.Environment.constantString(node)) |text| return .singleton(a, text.len);
        switch (node.*) {
            .ref => |ref| {
                var set: IntervalSet = try .fromInterval(a, .{ .lo = .incl(0), .hi = .pos_inf });
                var object = ref.target;
                while (true) {
                    var path = checker.strict_narrow.get(@intFromPtr(node)) orelse null;
                    while (path) |test_| : (path = test_.parent) switch (test_.kind) {
                        .length => |length| if (length.obj == object) {
                            set = try set.intersect(a, length.set);
                        },
                        else => {},
                    };
                    const t = switch (object.*) {
                        .argument => |argument| argument.atype,
                        // What a `let` binds is not held to the lengths of its type.
                        .local => |local| if (checker.shadow_subjects.contains(object)) local.ltype else null,
                        else => null,
                    };
                    if (t) |of| if (try checker.typeLengths(of)) |lengths| {
                        set = try set.intersect(a, lengths);
                    };
                    object = checker.shadow_subjects.get(object) orelse break;
                }
                if (object.* == .local and !object.local.assigned and object.local.grows == .none) if (checker.local_inits.get(object)) |init| {
                    set = try set.intersect(a, try f.lengthsOf(init));
                };
                return set;
            },
            .let, .block => {
                const tail = node.valueTail();
                if (tail != node) return f.lengthsOf(tail);
            },
            .call => |call| if (call.target.* == .intrinsic and call.arguments.items.len > 0) switch (call.target.intrinsic.kind) {
                .string_to_bytes, .bytes_view => return f.lengthsOf(call.arguments.items[0]),
                .concat => for (call.arguments.items) |part| {
                    const lengths = try f.lengthsOf(part);
                    if (lengths.intervals.len > 0 and lengths.intervals[0].lo.value == .int) least += @intCast(@max(0, lengths.intervals[0].lo.value.int));
                },
                .format => if (dfl.Resolver.Resolver.Environment.constantString(call.arguments.items[0])) |control| {
                    var i: usize = 0;
                    while (i < control.len) : (i += 1) {
                        if (control[i] == '~') {
                            i += 1;
                            // What these write may be empty.
                            if (i < control.len and std.mem.findScalar(u8, "aA&", control[i]) != null) continue;
                        }
                        least += 1;
                    }
                },
                else => {},
            },
            else => {},
        }
        return .fromInterval(a, .{ .lo = .incl(least), .hi = .pos_inf });
    }

    /// See that `value` is known to be of the type `t` of what it is put in,
    /// where that says more than DFL has proved. `at` and `name` are for the
    /// fault when it is not.
    fn holdsType(f: *Faults, value: *IrNode, t: *EnvType, at: *IrNode, name: []const u8) !void {
        const lengths = f.v.checker.storedLengthsFor(value);
        if (!try f.isUndecided(t) and lengths.len == 0 and f.v.checker.runtimeCheckFor(value) == null) return;
        const shown = try f.isShown(value, t, lengths);
        if (!shown) try f.add(at, try f.notOfType(t), name);
        try f.settled.put(f.v.a, @intFromPtr(value), shown);
    }

    fn notOfType(f: *Faults, t: *EnvType) ![]const u8 {
        return f.v.a.print("DFL does not know it to be of the type {s} then", .{try f.v.resolver.root.typeText(t)});
    }

    /// Whether each value `value` may have is known to be of the type `t`.
    /// `lengths`: those that `t` asks for.
    fn isShown(f: *Faults, value: *IrNode, t: *EnvType, lengths: []const Checker.LengthCheck) anyerror!bool {
        const by_length = lengths.len > 0 and !try f.isUndecided(t);
        var results: std.ArrayList(*IrNode) = .empty;
        try f.resultsOf(&results, value);
        for (results.items) |result| {
            // The empty list.
            if (result.* == .nil and refinesParts(t)) continue;
            // The list itself, with an element that `visit` sees to.
            if (stored(result)) |store| if (store.list) continue else return false;
            if (try f.v.checker.staticType(result)) |has| if (try f.holds(has, t) and !(result.* == .call and result.call.target.* == .intrinsic and refinesParts(t))) continue;
            if (try f.isTestedFor(result, t)) continue;
            if (try f.isConstantOf(result, t)) continue;
            if (!by_length) return false;
            for (lengths) |length| if (length.path.len > 0 or !try (try f.lengthsOf(result)).subsetOf(f.v.a, length.set)) return false;
        }
        return true;
    }

    /// The nodes that the value of `node` may come from.
    fn resultsOf(f: *Faults, out: *std.ArrayList(*IrNode), node: *IrNode) !void {
        switch (node.*) {
            .let, .block => {
                const tail = node.valueTail();
                if (tail != node) return f.resultsOf(out, tail);
            },
            .cond => |cond| {
                for (cond.clauses.items) |clause| try f.resultsOf(out, clause.value);
                return;
            },
            .typecase => |typecase| {
                for (typecase.clauses.items) |clause| if (IrNode.bodyValue(clause.body.items, null)) |last| try f.resultsOf(out, last);
                if (typecase.default_body) |default| try f.resultsOf(out, default);
                return;
            },
            .@"catch" => |c| {
                try f.resultsOf(out, c.body);
                for (c.clauses.items) |clause| try f.resultsOf(out, clause.value);
                return;
            },
            else => if (Resolver.Environment.neverYields(node)) return,
        }
        try out.append(f.v.a, node);
    }

    const Store = struct { list: bool, into: *IrNode, element: *IrNode };

    /// What `node` puts in a list or an alist, when it changes one in place.
    fn stored(node: *const IrNode) ?Store {
        if (node.* != .call or node.call.target.* != .intrinsic) return null;
        const operands = node.call.arguments.items;
        return switch (node.call.target.intrinsic.kind) {
            .push_back => if (operands.len == 2) .{ .list = true, .into = operands[0], .element = operands[1] } else null,
            // After the index, or the key.
            .nth_store => if (operands.len == 3) .{ .list = true, .into = operands[2], .element = operands[1] } else null,
            .alist_put => if (operands.len == 3) .{ .list = false, .into = operands[2], .element = operands[1] } else null,
            else => null,
        };
    }

    /// Whether `t` is of lists or pairs, and says more of what is in one than
    /// its base type. DFL checks no list for that where it is bound or given,
    /// and takes what is read from it to be so.
    fn refinesParts(t: *const EnvType) bool {
        return switch (t.*) {
            .apply => |apply| for (apply.args.items) |arg| {
                if (refines(arg)) break true;
            } else false,
            .trait => |trait| refinesParts(trait.arg_type),
            inline .type_union, .intersection => |of| for (of.parts.items) |part| {
                if (refinesParts(part)) break true;
            } else false,
            else => false,
        };
    }

    fn refines(t: *const EnvType) bool {
        return switch (t.*) {
            .trait, .intersection, .complement => true,
            .type_union => |either| for (either.parts.items) |part| {
                if (refines(part)) break true;
            } else false,
            else => refinesParts(t),
        };
    }

    /// Whether the type `t` says something of a value that the checker has no
    /// set of numbers or lengths for.
    fn isUndecided(f: *Faults, t: *EnvType) !bool {
        if (refinesParts(t)) return true;
        return switch (t.*) {
            .trait => |trait| try f.v.checker.traitAcceptance(t) == .opaque_trait or try f.isUndecided(trait.arg_type),
            .intersection => |both| both.opaque_type or for (both.parts.items) |part| {
                if (try f.isUndecided(part)) break true;
            } else false,
            .type_union => |either| for (either.parts.items) |part| {
                if (part.* == .trait or try f.isUndecided(part)) break true;
            } else false,
            .complement => true,
            else => false,
        };
    }

    /// Whether every value of the type `has` is one of `t`, by their names.
    fn holds(f: *Faults, has: *EnvType, t: *EnvType) error{OutOfMemory}!bool {
        if (has == t) return true;
        // A name's text is without its module.
        const root = f.v.resolver.root;
        if (Env.typeName(has) == Env.typeName(t) and std.mem.eql(u8, try root.typeText(has), try root.typeText(t))) return true;
        switch (has.*) {
            .type_union => |either| return for (either.parts.items) |part| {
                if (!try f.holds(part, t)) break false;
            } else true,
            .intersection => |both| for (both.parts.items) |part| if (try f.holds(part, t)) return true,
            .trait => |trait| if (try f.holds(trait.arg_type, t)) return true,
            else => {},
        }
        return switch (t.*) {
            .type_union => |either| for (either.parts.items) |part| {
                if (try f.holds(has, part)) break true;
            } else false,
            .intersection => |both| for (both.parts.items) |part| {
                if (!try f.holds(has, part)) break false;
            } else true,
            else => false,
        };
    }

    /// Whether `node` is a name that a trait, called on it, has shown to be of
    /// the type `t` on the path there.
    fn isTestedFor(f: *Faults, node: *IrNode, t: *EnvType) !bool {
        if (node.* != .ref) return false;
        var path = f.v.checker.strict_narrow.get(@intFromPtr(node)) orelse null;
        while (path) |test_| : (path = test_.parent) switch (test_.kind) {
            .trait => |trait| if (trait.positive and trait.obj == node.ref.target and try f.holds(trait.trait, t)) return true,
            else => {},
        };
        return false;
    }

    /// Whether `node` is the same for every input, and of the type `t`.
    fn isConstantOf(f: *Faults, node: *IrNode, t: *EnvType) !bool {
        const Float = struct {
            fn kind(context: *anyopaque, of: *IrNode) ?dfl.ComptimeEval.Evaluator.FloatKind {
                const checker: *Checker = @ptrCast(@alignCast(context));
                return checker.floatKind(of) catch .unknown;
            }
        };
        // As the program computes it, integers too.
        var evaluator: dfl.ComptimeEval.Evaluator = .initWithSymbols(f.v.a, &f.v.resolver.root.source.symbol_table);
        evaluator.track_inexact = true;
        evaluator.exact_integers = true;
        evaluator.float_test = .{ .context = f.v.checker, .floatKind = Float.kind };
        return try fits(&evaluator, evaluator.valueOf(node) orelse return false, t) and !evaluator.isInexact();
    }

    fn fits(evaluator: *dfl.ComptimeEval.Evaluator, value: dfl.ComptimeEval.Value, t: *EnvType) anyerror!bool {
        switch (t.*) {
            .primitive => |primitive| return (primitive.kind == .nil) == (value == .nil),
            .trait => |trait| {
                var fuel: u32 = dfl.ComptimeEval.default_fuel;
                return try fits(evaluator, value, trait.arg_type) and try evaluator.evalTrait(t, value, &fuel) == true;
            },
            .intersection => |both| {
                for (both.parts.items) |part| if (!try fits(evaluator, value, part)) return false;
                return true;
            },
            .type_union => |either| {
                for (either.parts.items) |part| if (try fits(evaluator, value, part)) return true;
                return false;
            },
            else => return false,
        }
    }
};

/// The binding `name` in the body of `function`.
fn bindingOf(function: *const EnvObject, name: u64) ?IrNode.LetBinding {
    var found: ?IrNode.LetBinding = null;
    _ = findBinding(function.function.body.items, .{ .name = name, .found = &found });
    return found;
}

fn findBinding(nodes: []const *IrNode, sought: struct { name: u64, found: *?IrNode.LetBinding }) bool {
    for (nodes) |node| {
        if (node.* == .let) for (node.let.bindings.items) |b| if (b.object.local.name == sought.name) {
            sought.found.* = b;
            return true;
        };
        if (handlers.anyPart(node, sought, findBinding)) return true;
    }
    return false;
}

/// Whether `sought` is one of `nodes`, or in one.
fn isAmong(nodes: []const *IrNode, sought: *const IrNode) bool {
    return for (nodes) |node| {
        if (node == sought or handlers.anyPart(node, sought, isAmong)) break true;
    } else false;
}
