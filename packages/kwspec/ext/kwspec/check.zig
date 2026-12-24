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

//! What a `check`'s report says of a value by its type (KWSPEC design §12.2):
//! the methods of the generics of src/kwspec/check.dfl that do something.
//!
//! A `check` may have a value in it that `~S` does not print (a record), or
//! that `kwspec:diff` does not compare, and must compile all the same. No
//! type of DFL's says which: the extension registers two kinds, which a
//! method's variable is of, and DFL asks here whether a type is in one. A
//! type that is in none is left to the generic's own method, which does
//! nothing.

const std = @import("std");
const dfl = @import("dfl");
const diff = @import("diff.zig");
const Extension = dfl.Extension;
const Checker = dfl.Typecheck.Checker;
const Environment = dfl.Resolver.Resolver.Environment;
const EnvType = Environment.EnvType;
const IrNode = dfl.Ir.IrNode;

/// No file has a kind of these names: `%` is what the extension's have.
const printed = "kwspec-printed%";
const compared = "kwspec-compared%";

pub fn registerKinds(pipeline: *Extension.Pipeline, extension: []const u8) !void {
    for ([_]Extension.Kind{
        .{ .name = printed, .extension = extension, .satisfies = hasPrintedForm },
        .{ .name = compared, .extension = extension, .satisfies = isComparedStruct },
    }) |kind| try pipeline.forms.registerKind(pipeline.allocator, kind);
}

/// The program's methods, and the two of these kinds, where the program has
/// their generics.
pub fn withMethods(a: std.mem.Allocator, module: *dfl.Resolver.PreparedModule, forms: *const Extension.FormRegistry) ![]dfl.Parser.MethodDefinitionNode {
    var methods: std.ArrayList(dfl.Parser.MethodDefinitionNode) = .empty;
    try methods.appendSlice(a, module.methods);
    for (module.generics) |g| {
        const name = module.function_table.get(g.name);
        const text = if (std.mem.eql(u8, name, "kwspec:printed-at"))
            "(defmethod kwspec:printed-at [[check--t " ++ printed ++ "]] ((m string) (x check--t))\n" ++
                "  \"X as `~S` prints it.\" (declare (ignore m)) (format \"~S\" x))"
        else if (std.mem.eql(u8, name, "kwspec:differences-at"))
            "(defmethod kwspec:differences-at [[check--t " ++ compared ++ "]] ((m string) (x check--t) (y check--t))\n" ++
                "  \"The lines of `diff`.\" (declare (ignore m)) (kwspec:diff x y))"
        else
            continue;
        try diff.appendMethods(a, module, &methods, text, "kwspec", g.loc, &.{}, forms);
    }
    return methods.items;
}

/// Whether `~S` prints a value of `t`.
fn hasPrintedForm(_: ?*anyopaque, checker: *Checker, _: []const *EnvType, t: *EnvType) anyerror!bool {
    return try checker.root.unprintedPart(t) == null;
}

/// Whether `t` is a struct, or one that may be nil, that `kwspec:diff` takes.
fn isComparedStruct(_: ?*anyopaque, checker: *Checker, _: []const *EnvType, t: *EnvType) anyerror!bool {
    const whole = (try checker.root.withoutNil(t)) orelse t;
    if (whole.* != .@"struct") return false;
    var seen: std.ArrayList(*const EnvType) = .empty;
    return hasDiff(checker, whole, &seen);
}

/// Whether a method of `kwspec:diff-at` takes two values of `t`, and one each
/// of what it holds: src/kwspec/diff.dfl and diff.zig say which there are.
fn hasDiff(checker: *Checker, t: *const EnvType, seen: *std.ArrayList(*const EnvType)) anyerror!bool {
    switch (t.*) {
        .primitive => |p| return switch (p.kind) {
            .int, .float, .bool, .nil, .string => true,
            else => false,
        },
        .type_union => |u| {
            // `(or T nil)`.
            var other: ?*const EnvType = null;
            for (u.parts.items) |part| {
                if (part.* == .primitive and part.primitive.kind == .nil) continue;
                if (other != null) return false;
                other = part;
            }
            return if (other) |o| hasDiff(checker, o, seen) else true;
        },
        .apply => |a| {
            if (a.constructor.* != .type_constructor) return false;
            const args = a.args.items;
            return switch (a.constructor.type_constructor.kind) {
                .list => try hasDiff(checker, args[0], seen),
                // The keys are printed.
                .alist => try checker.root.unprintedPart(args[0]) == null and try hasDiff(checker, args[1], seen),
                .pair => try hasDiff(checker, args[0], seen) and try hasDiff(checker, args[1], seen),
            };
        },
        // A refinement of a map or a pair has none, one of anything else what
        // its type has.
        .trait => |r| return !isMap(r.arg_type) and try hasDiff(checker, r.arg_type, seen),
        .@"struct", .@"enum", .@"union" => {
            for (seen.items) |s| if (s == t) return true;
            try seen.append(checker.allocator, t);
            if (!hasOwnMethod(checker, t)) return false;
            switch (t.*) {
                .@"struct" => |s| for (s.slots.items) |slot| if (!try hasDiff(checker, slot.slot_type, seen)) return false,
                .@"union" => |u| for (u.variants.items) |v| if (!try hasDiff(checker, v.payload, seen)) return false,
                else => {},
            }
            return true;
        },
        else => return false,
    }
}

fn isMap(t: *const EnvType) bool {
    return switch (t.*) {
        .trait => |r| isMap(r.arg_type),
        .apply => |a| a.constructor.* == .type_constructor and a.constructor.type_constructor.kind != .list,
        else => false,
    };
}

/// Whether diff.zig made a method for the struct, enum or union `t`: Zettel's
/// come after it ran.
fn hasOwnMethod(checker: *Checker, t: *const EnvType) bool {
    for (checker.root.methods.items) |m| {
        if (m.pattern != null or m.instantiation.len == 0) continue;
        const g = m.generic orelse continue;
        if (!std.mem.eql(u8, checker.source.function_table.get(g.name), diff.generic)) continue;
        const of = m.instantiation[0] orelse continue;
        const named = if (of.* == .type_param) of.type_param.kind orelse continue else of;
        if (std.meta.activeTag(named.*) != std.meta.activeTag(t.*)) continue;
        switch (t.*) {
            .@"struct" => |s| {
                const other = named.@"struct";
                if (s.instance) |instance| {
                    if (other.instance) |o| if (o.template == instance.template) return true;
                } else if (other.instance == null and other.name == s.name) return true;
            },
            inline .@"enum", .@"union" => |n, tag| if (@field(named.*, @tagName(tag)).name == n.name) return true,
            else => {},
        }
    }
    return false;
}

/// How src/kwspec/check.dfl starts the names it binds the values of calls to.
const bound_value = "kwspec-value%";

/// Give the bindings a `check` makes of the calls in it the types DFL has no
/// answer for: it wants one written where the function called returns what an
/// operator gives, `(or (= x 1) (= x 2))`, and a macro cannot tell which do.
pub fn typeBindings(resolver: *dfl.Resolver.Resolver) anyerror!void {
    const root = resolver.root;
    const pending = &resolver.ctx.pending_lets;
    var kept: usize = 0;
    for (pending.items) |let| {
        const name = dfl.Resolver.lastComponent(resolver.source.symbol_table.get(let.local.local.name));
        const type_given = if (std.mem.startsWith(u8, name, bound_value) and try root.knownType(let.init, Environment.intrinsic_depth) == null)
            try given(resolver, root, let.init, Environment.intrinsic_depth)
        else
            null;
        if (type_given) |g| if (g.type) |t| {
            let.local.local.ltype.* = if (!g.nilable) t.* else optional: {
                var parts: std.ArrayList(*EnvType) = .empty;
                try parts.appendSlice(resolver.allocator, &.{ t, try primitive(resolver, "nil") });
                break :optional .{ .type_union = .{ .parts = parts } };
            };
            continue;
        };
        pending.items[kept] = let;
        kept += 1;
    }
    pending.shrinkRetainingCapacity(kept);
}

fn primitive(resolver: *dfl.Resolver.Resolver, name: []const u8) !*EnvType {
    return resolver.root.makeType(.{ .primitive = .{
        .name = try resolver.source.symbol_table.add(name),
        .kind = dfl.Builtins.PrimitiveType.parse(name).?,
    } });
}

/// What a form gives: a value of `type`, null when it is only ever nil, or
/// nil too when `nilable`.
const Given = struct {
    type: ?*EnvType,
    nilable: bool = false,

    /// What one of two forms gives; null when that is of no one type. Of two
    /// integers the widest, of which DFL proves what the binding holds.
    fn join(resolver: *dfl.Resolver.Resolver, a: Given, b: Given) !?Given {
        const nilable = a.nilable or b.nilable;
        const x = a.type orelse return .{ .type = b.type, .nilable = nilable };
        const y = b.type orelse return .{ .type = x, .nilable = nilable };
        if (Environment.sameType(x, y)) return .{ .type = x, .nilable = nilable };
        return if (isInteger(x) and isInteger(y)) .{ .type = try primitive(resolver, "i128"), .nilable = nilable } else null;
    }

    fn isInteger(t: *const EnvType) bool {
        return t.* == .primitive and t.primitive.kind == .int;
    }
};

/// What `node` gives, by the operators whose value it is; null for any other,
/// whose binding is left to DFL.
fn given(resolver: *dfl.Resolver.Resolver, root: *Environment, node: *IrNode, depth: usize) anyerror!?Given {
    if (depth == 0) return null;
    const tail = node.valueTail();
    switch (tail.*) {
        .boolean, .trait_test => return .{ .type = try primitive(resolver, "bool") },
        .anyint => return .{ .type = try primitive(resolver, "i128") },
        .anyfloat => return .{ .type = try primitive(resolver, "f64") },
        .nil => return .{ .type = null, .nilable = true },
        .cond => |c| {
            var all: ?Given = null;
            for (c.clauses.items) |clause| {
                if (Environment.neverYields(clause.value)) continue;
                const one = try given(resolver, root, clause.value, depth - 1) orelse return null;
                all = if (all) |a| try Given.join(resolver, a, one) orelse return null else one;
            }
            return all;
        },
        .call => |c| switch (c.target.*) {
            .function => |f| if (IrNode.bodyValue(f.body.items, f.result)) |value| {
                if (try given(resolver, f.env, value, depth - 1)) |g| return g;
                const last = value.valueTail();
                if (last.* == .call and last.call.target.* == .intrinsic and last.call.target.intrinsic.kind == .nth)
                    return found(f.env, last, depth - 1);
            },
            .intrinsic => |i| switch (i.kind) {
                .eq, .lt, .gt, .le, .ge, .@"and", .not, .alist_has_key, .string_match => return .{ .type = try primitive(resolver, "bool") },
                .logand, .logior, .logxor, .lognot, .shl, .shr, .logcount => return .{ .type = try primitive(resolver, "i128") },
                // DFL tells the type of integers' itself.
                .add, .sub, .mul, .div => {
                    var literal: ?Given = null;
                    for (c.arguments.items) |arg| {
                        const one = try given(resolver, root, arg, depth - 1) orelse continue;
                        const t = one.type orelse continue;
                        if (t.* != .primitive or t.primitive.kind != .float) continue;
                        if (arg.valueTail().* != .anyfloat) return one;
                        literal = one;
                    }
                    if (literal) |l| return l;
                },
                .string_to_u128 => return .{ .type = try primitive(resolver, "u128"), .nilable = true },
                // Its type is known where its key is known to be there.
                .alist_get => if (try root.knownType(tail, depth) == null) return found(root, tail, depth),
                .@"or" => {
                    var all: ?Given = null;
                    const args = c.arguments.items;
                    for (args, 1..) |arg, n| {
                        var one = try given(resolver, root, arg, depth - 1) orelse try found(root, arg, depth) orelse return null;
                        if (n < args.len) one.nilable = false;
                        all = if (all) |a| try Given.join(resolver, a, one) orelse return null else one;
                    }
                    return all;
                },
                else => {},
            },
            else => {},
        },
        else => {},
    }
    return ofType(root, try root.knownType(tail, depth) orelse return null);
}

/// What a lookup, `node`, that may find nothing gives.
fn found(root: *Environment, node: *IrNode, depth: usize) !?Given {
    var out = try ofType(root, try root.printedType(node, depth) orelse return null) orelse return null;
    out.nilable = true;
    return out;
}

/// A value of `t`.
fn ofType(root: *Environment, t: *EnvType) !?Given {
    const some = try root.withoutNil(t);
    const of = some orelse t;
    return if (of.* == .type_union or of.* == .intrinsic_result) null else .{ .type = of, .nilable = some != null };
}
