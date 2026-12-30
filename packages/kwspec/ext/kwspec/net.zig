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

//! Refuses a spec whose body reaches `net` in another way than through
//! kwspec's externs that wait (KWSPEC design §3.2), at the call.
//!
//! Those externs declare `net`, and so each function that waits has it: the
//! effects DFL inferred do not say which `net` is the spec's own. They are
//! inferred here once more, as if the externs that wait had none; what still
//! has `net` then reaches it otherwise, by whatever name or function value.
//!
//! A function value has the effects its type says, and a type that is written
//! with `net` says so of a value that only waits. So where the program shows
//! which functions a value can be, a call of it is taken for a call of those
//! (`Values`).

const std = @import("std");
const dfl = @import("dfl");
const handlers = @import("handlers.zig");
const Types = @import("check.zig").Types;
const Checker = dfl.Typecheck.Checker;
const Effects = dfl.Builtins.Effects;
const EffectSet = dfl.Builtins.EffectSet;
const Environment = dfl.Resolver.Resolver.Environment;
const EnvObject = Environment.EnvObject;
const EnvType = Environment.EnvType;
const IrNode = dfl.Ir.IrNode;

/// The externs that wait (src/kwspec/host.dfl).
const waiting = [_][]const u8{ "kwspec:host:send", "kwspec:host:await", "kwspec:host:await-all", "kwspec:host:verify", "kwspec:host:end" };

/// Report each place in the bodies of `specs`, the functions of the specs of
/// the program, that reaches `net` but through `waiting`. DFL's check takes the
/// name of a function (`#'f`) for a call of it, its inference does not: a spec
/// that has no such `net` by the latter has no error.
pub fn check(pipeline: *dfl.Extension.Pipeline, specs: []const *EnvObject) !void {
    if (specs.len == 0) return;
    const resolver = pipeline.resolver orelse return;
    const checker = pipeline.checker orelse return;
    const a = pipeline.allocator;
    // The program is emitted by the code and the effects it has.
    const functions = checker.function_effects;
    const methods = checker.method_effects;
    const guarded = checker.guarded_function_effects;
    defer checker.function_effects = functions;
    defer checker.method_effects = methods;
    defer checker.guarded_function_effects = guarded;
    checker.function_effects = try functions.clone(checker.allocator);
    checker.method_effects = try methods.clone(checker.allocator);
    checker.guarded_function_effects = try guarded.clone(checker.allocator);
    var values: Values = .{ .a = a, .checker = checker, .types = .{ .a = a, .checker = checker }, .name = try resolver.source.function_table.add("a lambda") };
    defer values.restore();
    try values.follow(resolver);
    try inferWithoutWaiting(checker, resolver);
    try values.leaveOutGuarded();

    const allowed: EffectSet = .{ .effects = Effects.all.without(.{ .net = true }) };
    // Each is held to this itself: one that uses another says nothing of it.
    const names = try a.alloc(u64, specs.len);
    for (specs, names) |spec, *id| id.* = spec.function.name;
    for (specs) |spec| {
        if (!checker.effectsOf(spec).net) continue;
        _ = try checker.checkEffectsBeside(spec, allowed, "a spec's body may have net only through kwspec's forms that wait", &.{}, names, .effect_not_allowed);
    }
}

/// Infer the effects of each function again, as DFL's checker does (its
/// `inferEffects`): the least fixpoint, from no effect at all. One that has no
/// `net` by DFL may have it here: DFL knows no type of `(or f g)`, and so not
/// what a call of it does.
fn inferWithoutWaiting(checker: *Checker, resolver: *dfl.Resolver.Resolver) !void {
    const Again = struct {
        function: *const EnvObject,
        effects: *EffectSet,
        /// Set for the effects it has when the guards of those it declares,
        /// `(if p (net) ())`, hold or not as this says.
        filter: @FieldType(Checker, "effect_filter") = null,
    };
    var again: std.ArrayList(Again) = .empty;
    var by_signature: std.AutoHashMapUnmanaged(*const EnvType, *const EnvObject) = .empty;
    for (resolver.root.functions.items) |object| {
        if (object.* != .function) continue;
        try by_signature.put(checker.allocator, object.function.signature, object);
        const effects = checker.function_effects.getPtr(object.function.signature) orelse continue;
        if (object.function.extern_effects != null) {
            const name = resolver.source.function_table.get(object.function.name);
            for (waiting) |waits| if (std.mem.eql(u8, name, waits)) {
                effects.* = .{};
            };
            continue;
        }
        try again.append(checker.allocator, .{ .function = object, .effects = effects });
    }
    var methods = checker.method_effects.iterator();
    while (methods.next()) |method| try again.append(checker.allocator, .{ .function = method.key_ptr.*, .effects = method.value_ptr });
    var guarded = checker.guarded_function_effects.iterator();
    while (guarded.next()) |entry| {
        const function = entry.key_ptr.method orelse by_signature.get(entry.key_ptr.function) orelse continue;
        const guards = (checker.effect_guards.get(function) orelse continue) orelse continue;
        try again.append(checker.allocator, .{
            .function = function,
            .effects = entry.value_ptr,
            .filter = .{ .guards = guards, .valuation = entry.key_ptr.valuation },
        });
    }
    for (again.items) |one| one.effects.* = .{};
    defer checker.effect_filter = null;
    var changed = true;
    while (changed) {
        changed = false;
        for (again.items) |one| {
            checker.effect_filter = one.filter;
            var found = one.effects.*;
            for (one.function.function.body.items) |node| found = try .join(checker.allocator, found, try checker.nodeEffectSet(node));
            for (one.function.function.signature.function.args.items) |arg| {
                if (arg.default) |default| found = try .join(checker.allocator, found, try checker.nodeEffectSet(default));
            }
            if (found.eql(one.effects.*)) continue;
            one.effects.* = found;
            changed = true;
        }
    }
}

/// Puts in each call through a function value the functions it can be, where
/// the program shows them: a `#'f` or a lambda, through the bindings that hold
/// it and the branches that give it, or by the type DFL inferred. Another value
/// keeps its type, and what that allows. `restore` puts back what was there.
const Values = struct {
    a: std.mem.Allocator,
    checker: *Checker,
    types: Types,
    /// The name of a lambda in the way to an effect.
    name: u64,
    /// What each binding that nothing assigns holds.
    held: std.AutoHashMapUnmanaged(*const EnvObject, *IrNode) = .empty,
    /// The calls of the program.
    calls: std.AutoArrayHashMapUnmanaged(*IrNode, void) = .empty,
    /// The function made of each lambda, and of each function that declares
    /// its effects, without that: DFL has them for the effects of its value.
    lambdas: std.AutoHashMapUnmanaged(*const IrNode, *EnvObject) = .empty,
    undeclared: std.AutoHashMapUnmanaged(*const EnvObject, *EnvObject) = .empty,
    /// What has a type DFL inferred (`identity`) but is another function: DFL
    /// lets a binding of the type of `#'f` be set to what does no more than f.
    others: std.AutoHashMapUnmanaged(usize, std.ArrayList(*IrNode)) = .empty,
    /// The types being gone through: one may hold itself.
    visiting: std.AutoHashMapUnmanaged(usize, void) = .empty,
    arguments: std.ArrayList(struct { at: **IrNode, was: *IrNode }) = .empty,
    targets: std.ArrayList(struct { call: *IrNode, was: *EnvObject }) = .empty,
    failed: ?anyerror = null,

    fn restore(v: *Values) void {
        for (v.arguments.items) |argument| argument.at.* = argument.was;
        for (v.targets.items) |target| target.call.call.target = target.was;
    }

    fn follow(v: *Values, resolver: *dfl.Resolver.Resolver) !void {
        var functions: std.ArrayList(*const EnvObject) = .empty;
        for (resolver.root.functions.items) |object| if (object.* == .function) try functions.append(v.a, object);
        var methods = v.checker.method_effects.keyIterator();
        while (methods.next()) |method| try functions.append(v.a, method.*);
        for (v.checker.fn_bound_values.keys(), v.checker.fn_bound_values.values()) |node, given| {
            if (given.ftype.* != .function) continue;
            const others = try v.others.getOrPutValue(v.a, identity(given.ftype) orelse continue, .empty);
            try others.value_ptr.append(v.a, node);
        }
        inline for (.{ bindingsIn, callsIn }) |walk| for (functions.items) |object| {
            _ = walk(object.function.body.items, v);
            for (object.function.signature.function.args.items) |arg| if (arg.default) |default| {
                _ = walk(&.{default}, v);
            };
            if (v.failed) |err| return err;
        };
    }

    /// Note what each binding in `nodes` holds. The name that a `typecase`
    /// tests is a binding of its own in each clause.
    fn bindingsIn(nodes: []const *IrNode, v: *Values) bool {
        for (nodes) |node| {
            v.bindings(node) catch |err| {
                v.failed = err;
                return true;
            };
            if (handlers.anyPart(node, v, bindingsIn)) return true;
        }
        return false;
    }

    fn bindings(v: *Values, node: *IrNode) !void {
        switch (node.*) {
            .let => |let| for (let.bindings.items) |binding| {
                if (!Environment.isAssignedLocal(binding.object)) try v.held.put(v.a, binding.object, binding.init);
            },
            .typecase => |typecase| if (typecase.subject_obj != null) {
                if (typecase.default_shadow) |shadow| try v.held.put(v.a, shadow, typecase.subject);
                for (typecase.clauses.items) |clause| if (clause.shadow) |shadow| try v.held.put(v.a, shadow, typecase.subject);
            },
            else => {},
        }
    }

    fn callsIn(nodes: []const *IrNode, v: *Values) bool {
        for (nodes) |node| {
            if (node.* == .call) v.call(node) catch |err| {
                v.failed = err;
                return true;
            };
            if (handlers.anyPart(node, v, callsIn)) return true;
        }
        return false;
    }

    fn call(v: *Values, node: *IrNode) !void {
        if ((try v.calls.getOrPut(v.a, node)).found_existing) return;
        const callable = Checker.calledCallable(node) orelse return;
        // The body of a lambda written in the call is in the caller's.
        if (callable.* == .lambda) return;
        // Evaluating the value has effects too, so it stays there.
        var forms: std.ArrayList(*IrNode) = .empty;
        try forms.appendSlice(v.a, &.{ callable, try v.known(callable) });
        const both = try v.make(.{ .block = forms });
        for (node.call.arguments.items) |*argument| if (argument.* == callable) {
            try v.arguments.append(v.a, .{ .at = argument, .was = callable });
            argument.* = both;
            return;
        };
    }

    /// A value that is the functions that the one of `node` can be.
    fn known(v: *Values, node: *IrNode) anyerror!*IrNode {
        const value = node.valueTail();
        switch (value.*) {
            .func_ref => |reference| return if (reference.target.* == .function) v.function(reference.target) else value,
            .lambda => return v.function(try v.lambda(value)),
            else => {},
        }
        const forms = try v.givers(value) orelse return v.ofType((try v.checker.fnTypeOf(value)) orelse return value);
        const any = try v.a.alloc(*IrNode, forms.len);
        for (forms, any) |form, *one| one.* = try v.known(form);
        return v.oneOf(any);
    }

    /// The forms one of which gives what `value` does, as it is. Null when the
    /// program shows none.
    fn givers(v: *Values, value: *IrNode) anyerror!?[]const *IrNode {
        var any: std.ArrayList(*IrNode) = .empty;
        switch (value.*) {
            .keyword_arg => |keyword| try any.append(v.a, keyword.value),
            .ref => |ref| try any.append(v.a, v.held.get(ref.target) orelse return null),
            .assign => |assign| try any.append(v.a, assign.value),
            .call => |c| switch (if (c.target.* == .intrinsic) c.target.intrinsic.kind else return null) {
                .id, .nothrow => try any.appendSlice(v.a, c.arguments.items),
                // None of those after one that is there.
                .@"or" => for (c.arguments.items) |operand| {
                    try any.append(v.a, operand);
                    if (!try v.mayBeNil(operand)) break;
                },
                else => return null,
            },
            .cond => |cond| for (cond.clauses.items) |clause| try any.append(v.a, clause.value),
            .typecase => |typecase| {
                for (typecase.clauses.items) |clause| try any.append(v.a, clause.body.getLastOrNull() orelse try v.make(.nil));
                if (typecase.default_body) |default| try any.append(v.a, default);
            },
            .@"catch" => |c| {
                try any.append(v.a, c.body);
                for (c.clauses.items) |clause| try any.append(v.a, clause.value);
            },
            else => return null,
        }
        return any.items;
    }

    /// Whether `node` may give nil: neither its type nor what the program
    /// shows of its value says that it does not.
    fn mayBeNil(v: *Values, node: *IrNode) anyerror!bool {
        const value = node.valueTail();
        if (value.* == .func_ref or value.* == .lambda or Environment.neverYields(value)) return false;
        if (try v.types.of(value)) |t| if (!try v.types.mayBeNil(t)) return false;
        const forms = try v.givers(value) orelse return true;
        // An `or` gives nil only where its last operand does.
        const is_or = value.* == .call and value.call.target.intrinsic.kind == .@"or";
        for (if (is_or) forms[forms.len -| 1..] else forms) |form| if (try v.mayBeNil(form)) return true;
        return false;
    }

    fn ofType(v: *Values, t: *EnvType) anyerror!*IrNode {
        const id = identity(t) orelse {
            const local = try v.a.create(EnvObject);
            local.* = .{ .local = .{ .name = v.name, .ltype = t } };
            return v.make(.{ .ref = .{ .target = local } });
        };
        if ((try v.visiting.getOrPut(v.a, id)).found_existing) return v.oneOf(&.{});
        defer _ = v.visiting.remove(id);
        var any: std.ArrayList(*IrNode) = .empty;
        switch (t.function.origin) {
            .none => unreachable,
            .definition => |definition| try any.append(v.a, try v.function(definition)),
            .lambda => |node| try any.append(v.a, try v.function(try v.lambda(node))),
            .join => |parts| for (parts) |part| try any.append(v.a, try v.ofType(part)),
        }
        if (v.others.get(id)) |others| for (others.items) |other| try any.append(v.a, try v.known(other));
        return v.oneOf(any.items);
    }

    /// What tells the function type `t`, which DFL inferred, from others: the
    /// functions it is of. Null for one that is written.
    fn identity(t: *const EnvType) ?usize {
        if (t.function.bound != null) return null;
        return switch (t.function.origin) {
            .none => null,
            .join => @intFromPtr(t),
            inline .definition, .lambda => |of| @intFromPtr(of),
        };
    }

    fn oneOf(v: *Values, values: []const *IrNode) !*IrNode {
        var clauses: std.ArrayList(IrNode.CondClause) = .empty;
        for (values) |value| try clauses.append(v.a, .{ .condition = try v.make(.nil), .value = value });
        return v.make(.{ .cond = .{ .clauses = clauses } });
    }

    /// A value of the type that only `definition` has.
    fn function(v: *Values, definition: *EnvObject) !*IrNode {
        var object = definition;
        if (definition.function.declared_effects != null) {
            const entry = try v.undeclared.getOrPut(v.a, definition);
            if (!entry.found_existing) {
                entry.value_ptr.* = try v.a.create(EnvObject);
                entry.value_ptr.*.* = definition.*;
                entry.value_ptr.*.function.declared_effects = null;
                if (v.checker.method_effects.get(definition)) |effects| try v.checker.method_effects.put(v.checker.allocator, entry.value_ptr.*, effects);
            }
            object = entry.value_ptr.*;
        }
        const t = try v.a.create(EnvType);
        t.* = definition.function.signature.*;
        t.function.bound = null;
        t.function.origin = .{ .definition = object };
        const local = try v.a.create(EnvObject);
        local.* = .{ .local = .{ .name = v.name, .ltype = t } };
        return v.make(.{ .ref = .{ .target = local } });
    }

    /// A function with the body of the lambda `node`. It is among the methods,
    /// which DFL tells apart by the object and not by the name;
    /// `inferWithoutWaiting` finds what it has.
    fn lambda(v: *Values, node: *IrNode) !*EnvObject {
        if (v.lambdas.get(node)) |object| return object;
        const l = node.lambda;
        const object = try v.a.create(EnvObject);
        object.* = .{ .function = .{ .name = v.name, .docstring = "", .signature = l.signature, .env = l.env, .body = l.body } };
        try v.lambdas.put(v.a, node, object);
        try v.checker.method_effects.put(v.checker.allocator, object, .{});
        // The one in a type may be a copy of the one in the program.
        if (bindingsIn(l.body.items, v) or callsIn(l.body.items, v)) return v.failed.?;
        return object;
    }

    /// Make each call that has no `net` by what is known of its function's
    /// guards one of an extern without it: the check would go into the
    /// function whatever they are.
    fn leaveOutGuarded(v: *Values) !void {
        for (v.calls.keys()) |node| {
            if (node.call.target.* != .function or !v.checker.call_guards.contains(node)) continue;
            const arguments = node.call.arguments;
            node.call.arguments = .empty;
            const reaches = v.checker.nodeEffects(node).net;
            node.call.arguments = arguments;
            if (reaches) continue;
            const object = try v.a.create(EnvObject);
            object.* = node.call.target.*;
            object.function.extern_effects = .{};
            try v.targets.append(v.a, .{ .call = node, .was = node.call.target });
            node.call.target = object;
        }
    }

    fn make(v: *Values, node: IrNode) !*IrNode {
        const made = try v.a.create(IrNode);
        made.* = node;
        return made;
    }
};
