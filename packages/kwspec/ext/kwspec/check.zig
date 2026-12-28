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

//! The values a failed `check` shows (KWSPEC design §12.2). DFL checks the
//! expression of a `check` as the user wrote it, with the marks of
//! src/kwspec/check.dfl beside it: a statement for each subexpression to
//! show, which names it by the way there. Once the program is checked and is
//! to be emitted, `instrument` moves each mark to its subexpression X:
//!
//!     (let ((v X)) (setf values% (note values% ... (format "~S" v))) v)
//!
//! So X is computed once, where it stands, and what DFL found of the
//! expression (its types, what it proved, what it refuses) is that of the
//! plain one. A name stays, with its mark before it. A constant is not
//! computed. A mark is where its X is, so it runs when X does: the operand an
//! `=` leaves out, as the other is nil, is not shown.
//!
//! DFL's Zig gives a binding a type, so `v` needs one: the parameter's X is
//! passed for (`v` is then converted as the argument was), else what X gives
//! (`Types`). A value with no printed form, or of which that is not known,
//! is not shown, and nothing changes there.
//!
//! Two structs that are not `=` are compared by `kwspec:diff`, whose methods
//! DFL makes for the calls it checks: `defineDifferences` adds a function
//! that calls it for each type a `check` compares, in stage 2, when the types
//! are known.

const std = @import("std");
const dfl = @import("dfl");
const diff = @import("diff.zig");
const Checker = dfl.Typecheck.Checker;
const Env = dfl.Resolver.Resolver.Environment;
const EnvObject = Env.EnvObject;
const EnvType = Env.EnvType;
const IrNode = dfl.Ir.IrNode;
const Node = dfl.Parser.Node;
const Pipeline = dfl.Extension.Pipeline;

const max_depth = Env.intrinsic_depth;

/// The functions of a `check`'s expansion.
const note_name = "kwspec:note";
const unshown_name = "kwspec:unshown";
const uncompared_name = "kwspec:uncompared";
/// `MODULE:kwspec-differences%N`, of two values of a type.
const differences_name = ":kwspec-differences%";

// -- The checks of a program --------------------------------------------------

/// The expansion of an EXPR of a `check`.
const Check = struct {
    /// The function it is in.
    function: *EnvObject,
    /// The forms of the `let` of `values%`: the marks, then the test.
    body: *std.ArrayList(*IrNode),
    /// Where the EXPR is.
    expression: **IrNode,
    root: Mark,
    /// `(setf differences% (uncompared))`, for an `=`.
    compared: ?*IrNode,
};

/// A subexpression, by the arguments from the EXPR to it.
const Mark = struct {
    /// The `setf`; null for the EXPR, and for a `+%`'s arithmetic.
    set: ?*IrNode = null,
    /// How many arguments the call has, and those with a mark.
    count: usize = 0,
    arguments: std.AutoArrayHashMapUnmanaged(usize, *Mark) = .empty,
};

const Finder = struct {
    a: std.mem.Allocator,
    checker: *Checker,
    function: *EnvObject,
    found: std.ArrayList(Check) = .empty,

    fn nodes(f: *Finder, items: []const *IrNode) anyerror!void {
        for (items) |n| try f.node(n);
    }

    fn node(f: *Finder, n: *IrNode) anyerror!void {
        switch (n.*) {
            .call => |c| try f.nodes(c.arguments.items),
            .keyword_arg => |k| try f.node(k.value),
            .narrow => |x| try f.node(x.value),
            .trait_test => |t| try f.node(t.value),
            .typecase => |tc| {
                try f.node(tc.subject);
                for (tc.clauses.items) |clause| try f.nodes(clause.body.items);
                if (tc.default_body) |d| try f.node(d);
            },
            .let => |*l| {
                for (l.bindings.items) |b| try f.node(b.init);
                try f.nodes(l.body.items);
                try f.nodes(l.cleanups.forms);
                try f.check(&l.body);
            },
            .foreach => |x| {
                try f.node(x.sequence);
                try f.nodes(x.body.items);
            },
            .@"while" => |w| {
                try f.node(w.condition);
                try f.nodes(w.body.items);
            },
            .cond => |c| for (c.clauses.items) |clause| {
                try f.node(clause.condition);
                try f.node(clause.value);
            },
            .@"catch" => |c| {
                try f.node(c.body);
                for (c.clauses.items) |clause| try f.node(clause.value);
            },
            .lambda => |l| try f.nodes(l.body.items),
            .block, .list => |b| try f.nodes(b.items),
            .assign => |x| try f.node(x.value),
            .struct_literal => |l| try f.nodes(l.fields.items),
            .ref, .func_ref, .anyint, .anyfloat, .string, .boolean, .nil => {},
        }
    }

    /// Add the check whose marks `body` starts with, when it is one's.
    fn check(f: *Finder, body: *std.ArrayList(*IrNode)) !void {
        var root: Mark = .{};
        var compared: ?*IrNode = null;
        for (body.items, 0..) |n, i| {
            if (n.* == .assign) {
                const value = n.assign.value;
                if (f.isCall(value, uncompared_name)) {
                    compared = n;
                    continue;
                }
                if (f.isCall(value, note_name)) {
                    const shown = value.call.arguments.items[4];
                    if (f.isCall(shown, unshown_name) and shown.call.arguments.items[0].* == .string) {
                        try f.add(&root, shown.call.arguments.items[0].string, n);
                        continue;
                    }
                }
            }
            if (i == 0) return;
            const expression = f.bounded(n) orelse return;
            try f.found.append(f.a, .{ .function = f.function, .body = body, .expression = expression, .root = root, .compared = compared });
            return;
        }
    }

    /// Note the mark `set` of the subexpression at `path`.
    fn add(f: *Finder, root: *Mark, path: []const u8, set: *IrNode) !void {
        var at = root;
        var steps = std.mem.tokenizeScalar(u8, path, ' ');
        while (steps.next()) |step| {
            const index, const count = std.mem.cutScalar(u8, step, '/').?;
            at.count = try std.fmt.parseInt(usize, count, 10);
            const gop = try at.arguments.getOrPut(f.a, try std.fmt.parseInt(usize, index, 10));
            if (!gop.found_existing) {
                gop.value_ptr.* = try f.a.create(Mark);
                gop.value_ptr.*.* = .{};
            }
            at = gop.value_ptr.*;
        }
        at.set = set;
    }

    fn isCall(f: *Finder, n: *const IrNode, name: []const u8) bool {
        return n.* == .call and n.call.target.* == .function and std.mem.eql(u8, f.checker.functionName(n.call.target), name);
    }

    /// The EXPR in the test `n`: that of its `with-effects`.
    fn bounded(f: *Finder, n: *IrNode) ?**IrNode {
        switch (n.*) {
            .block => |b| {
                if (b.items.len == 1 and f.checker.ctx.effect_bounds.contains(@intFromPtr(n))) return &b.items[0];
                for (b.items) |x| if (f.bounded(x)) |found| return found;
            },
            .cond => |c| for (c.clauses.items) |clause| {
                if (f.bounded(clause.condition)) |found| return found;
                if (f.bounded(clause.value)) |found| return found;
            },
            .call => |c| for (c.arguments.items) |x| if (f.bounded(x)) |found| return found,
            else => {},
        }
        return null;
    }
};

/// The checks of the program's functions.
fn checksOf(a: std.mem.Allocator, checker: *Checker) ![]Check {
    var finder: Finder = .{ .a = a, .checker = checker, .function = undefined };
    var seen: std.AutoHashMapUnmanaged(*EnvObject, void) = .empty;
    for (checker.root.functions.items) |o| if (o.* == .function) try seen.put(a, o, {});
    for (checker.root.functions.items) |o| if (o.* == .function) {
        finder.function = o;
        try finder.nodes(o.function.body.items);
    };
    for (checker.root.methods.items) |m| {
        if ((try seen.getOrPut(a, m.function)).found_existing) continue;
        finder.function = m.function;
        try finder.nodes(m.function.function.body.items);
    }
    return finder.found.items;
}

// -- Types ----------------------------------------------------------------------

/// What the forms of a checked program give, by the types DFL's Zig has for
/// them: null where that is not known here. An integer or a float of no type
/// is `.anyint` or `.anyfloat`.
pub const Types = struct {
    a: std.mem.Allocator,
    checker: *Checker,
    /// The functions whose body is being read.
    reading: std.AutoHashMapUnmanaged(*EnvObject, void) = .empty,

    fn root(t: *const Types) *Env {
        return t.checker.root;
    }

    fn primitive(t: *const Types, name: []const u8) !*EnvType {
        return t.root().bindType(try t.root().source.symbol_table.add(name));
    }

    fn integer(t: *const Types, int: dfl.Builtins.PrimitiveType.Int) !*EnvType {
        return t.primitive(try t.a.print("{c}{d}", .{ @as(u8, if (int.signed) 'i' else 'u'), int.bits }));
    }

    /// `x` without its nil, null when it has none. A refinement of an optional
    /// is one too, and an intersection what its first part is.
    fn withoutNil(t: *const Types, x: *EnvType) !?*EnvType {
        const of_type = base(x);
        if (of_type.* == .intersection) return t.withoutNil(of_type.intersection.parts.items[0]);
        return t.root().withoutNil(of_type);
    }

    /// `(or T nil)`; T when it holds nil.
    fn nilable(t: *const Types, x: *EnvType) !*EnvType {
        return if (try t.mayBeNil(x)) x else t.optional(x);
    }

    /// The type of Zig's `?T` of `x`: an optional in an optional, when `x` may
    /// be nil.
    fn optional(t: *const Types, x: *EnvType) !*EnvType {
        var parts: std.ArrayList(*EnvType) = .empty;
        try parts.appendSlice(t.a, &.{ x, try t.primitive("nil") });
        return t.root().makeType(.{ .type_union = .{ .parts = parts } });
    }

    /// `x` without nil, an optional's in an optional too.
    fn present(t: *const Types, x: *EnvType) !*EnvType {
        var out = x;
        while (try t.withoutNil(out)) |some| out = some;
        return out;
    }

    /// Whether a value of `x` is an optional in an optional: that of a
    /// `parameter`, or of an `nth` in a list whose elements may be nil. One
    /// whose inner optional is nil is there, to an `=`.
    fn nested(t: *const Types, x: *EnvType) !bool {
        return try t.mayBeNil(try t.withoutNil(x) orelse return false);
    }

    pub fn mayBeNil(t: *const Types, x: *EnvType) !bool {
        return isNil(x) or try t.withoutNil(x) != null;
    }

    fn last(t: *Types, nodes: []const *IrNode) anyerror!?*EnvType {
        return if (nodes.len == 0) null else t.of(nodes[nodes.len - 1]);
    }

    pub fn of(t: *Types, node: *IrNode) anyerror!?*EnvType {
        if (t.checker.refined_calls.get(node)) |refined| return refined.call_type;
        switch (node.*) {
            .anyint => return try t.root().makeType(.anyint),
            .anyfloat => return try t.root().makeType(.anyfloat),
            .keyword_arg => |k| return t.of(k.value),
            .ref => |r| {
                if (t.omittable(r.target)) return try t.parameter(r.target);
                // Past a test that it is not nil DFL has a name of its own for
                // a parameter, of its type without nil; what an optional in an
                // optional holds may be nil still.
                var object = r.target;
                while (t.checker.shadow_subjects.get(object)) |subject| object = subject;
                if (object != r.target and t.omittable(object) and try t.nested(try t.parameter(object))) return null;
            },
            .let => |l| return t.last(l.body.items),
            .block => |b| return t.last(b.items),
            .cond => {
                var all: Join = .{ .types = t };
                for (t.checker.loweredClauses(node)) |clause| {
                    try all.add(clause.value);
                    if (clause.condition.* == .boolean and clause.condition.boolean) break;
                }
                return all.type;
            },
            .typecase => |tc| {
                var all: Join = .{ .types = t };
                for (tc.clauses.items) |clause| if (clause.body.items.len > 0) try all.add(clause.body.items[clause.body.items.len - 1]);
                if (tc.default_body) |d| try all.add(d);
                return all.type;
            },
            .@"catch" => |c| {
                var all: Join = .{ .types = t };
                try all.add(c.body);
                for (c.clauses.items) |clause| try all.add(clause.value);
                return all.type;
            },
            .call => |c| switch (c.target.*) {
                .function => return t.returned(c.target),
                .intrinsic => |i| return t.computed(node, i.kind, c.arguments.items),
                else => {},
            },
            else => {},
        }
        return try t.checker.staticType(node) orelse try t.root().knownType(node, max_depth);
    }

    /// The type of `node` where Zig is told none, as an operand of an `=` is
    /// not. An `nth` is `if (...) ELEMENT else null` there: one optional, also
    /// of an element that may be nil. Where it is returned or passed on it has
    /// the type `of` gives, an optional in an optional.
    fn alone(t: *Types, node: *IrNode) !?*EnvType {
        const given = try t.of(node) orelse return null;
        var tail = node.valueTail();
        while (tail.* == .call and tail.call.target.* == .intrinsic) switch (tail.call.target.intrinsic.kind) {
            .id, .nothrow => tail = tail.call.arguments.items[0].valueTail(),
            .nth => return if (try t.nested(given)) try t.withoutNil(given) else given,
            else => break,
        };
        return given;
    }

    /// Whether `object` is an `&optional` or `&keyword` parameter that a call
    /// may leave out: with no default it is then nil, whatever its type says
    /// (DFL's `ZigBackend.ztypeOfObject`).
    fn omittable(t: *const Types, object: *EnvObject) bool {
        if (object.* != .argument) return false;
        const a = object.argument;
        if (a.default != null) return false;
        return a.kind == .optional or (a.kind == .keyword and !t.required(object));
    }

    /// The type of the `omittable` parameter `object`: an optional in an
    /// optional, when its own has nil.
    fn parameter(t: *const Types, object: *EnvObject) !*EnvType {
        return t.optional(object.argument.atype);
    }

    /// Whether the checker has every call pass `object`, a keyword parameter
    /// with no default, as it has for a struct's slots.
    fn required(t: *const Types, object: *EnvObject) bool {
        for (t.root().functions.items) |o| if (requiredOf(o, object)) return true;
        for (t.root().methods.items) |m| if (requiredOf(m.function, object)) return true;
        return false;
    }

    fn requiredOf(function: *const EnvObject, object: *EnvObject) bool {
        if (function.* != .function) return false;
        const calls = function.function.slot_call orelse return false;
        return calls.missing_keyword != null and std.mem.findScalar(*EnvObject, function.function.env.objects.items, object) != null;
    }

    /// What a call of `function` gives: what its `:returns` says, else what
    /// its body does, which its signature may have the first branch of only
    /// (DFL's `ZigBackend.fnReturnType`).
    fn returned(t: *Types, function: *EnvObject) anyerror!?*EnvType {
        if (Env.literalOf(function)) |s| return s;
        const f = function.function;
        const signature: ?*EnvType = if (settled(f.signature.function.return_type)) f.signature.function.return_type else null;
        if (t.checker.returnsPresent(function)) return if (signature) |s| try t.present(s) else null;
        const value = IrNode.bodyValue(f.body.items, f.result);
        if (f.extern_effects != null or value == null) return signature;
        const said = if (t.checker.ctx.defun_returns.contains(function)) signature else null;
        if ((try t.reading.getOrPut(t.a, function)).found_existing) return said;
        defer _ = t.reading.remove(function);
        const body = try t.of(value.?) orelse return said;
        // The body's, unless its signature has nil already.
        if (signature == null or !try t.mayBeNil(signature.?)) if (try t.nested(body)) return body;
        const nil = try t.mayBeNil(body) or (signature != null and try t.mayBeNil(signature.?));
        if (isNil(body)) return if (signature) |s| s else body;
        const given = switch ((try t.present(body)).*) {
            // A call is no constant.
            .anyint => try t.primitive("i64"),
            .anyfloat => try t.primitive("f64"),
            else => try t.present(body),
        };
        var of_value = if (signature) |s| if (isNil(s)) given else wider(try t.present(s), given) else given;
        if (numberOf(of_value)) |number| if (number == .int) if (t.checker.narrowedReturn(function)) |int| {
            of_value = try t.integer(int);
        };
        return if (nil) try t.nilable(of_value) else of_value;
    }

    /// `signature`, or `body` where that is of numbers `signature` does not
    /// hold.
    fn wider(signature: *EnvType, body: *EnvType) *EnvType {
        const want = numberOf(signature) orelse return signature;
        const have = numberOf(body) orelse return signature;
        return switch (want) {
            .int => |int| if (have == .int and within(have.int, int)) signature else body,
            .float => |width| if (have == .float and have.float > width) body else signature,
        };
    }

    /// What the call `node` of the intrinsic `kind` gives.
    fn computed(t: *Types, node: *IrNode, kind: dfl.Builtins.Intrinsic, arguments: []const *IrNode) anyerror!?*EnvType {
        switch (kind) {
            .eq, .lt, .gt, .le, .ge, .@"and", .not, .alist_has_key, .string_match => return try t.primitive("bool"),
            .format, .concat => return try t.primitive("string"),
            .string_to_u128 => return try t.nilable(try t.primitive("u128")),
            .id, .nothrow => if (arguments.len == 1) return t.of(arguments[0]),
            .nth => if (arguments.len == 2) {
                const sequence = try t.root().sequenceOf(try t.of(arguments[1]) orelse return null) orelse return null;
                return if (t.checker.indicesProved(node)) sequence.element else try t.optional(sequence.element);
            },
            .alist_get => if (arguments.len >= 2) {
                const map = try t.root().sequenceOf(try t.of(arguments[1]) orelse return null) orelse return null;
                if (map.kind != .alist) return null;
                const value = map.element.apply.args.items[1];
                return if (arguments.len == 3 or node.call.key_bound) value else try t.optional(value);
            },
            .@"or" => return t.either(arguments),
            .logand, .logior, .logxor, .lognot, .shl, .shr, .logcount => return t.bits(kind, arguments),
            .add, .sub, .mul, .div, .floor_div => {
                if (node.constIntValue() != null) return try t.root().makeType(.anyint);
                if (try t.checker.floatKind(node)) |float| return switch (float) {
                    .f32 => try t.primitive("f32"),
                    .f64 => try t.primitive("f64"),
                    .comptime_float => try t.root().makeType(.anyfloat),
                    .unknown => t.widestFloat(arguments),
                };
                const int = t.checker.arithInt(arguments) orelse return null;
                return try t.integer(int);
            },
            else => {},
        }
        if (try t.checker.staticType(node) orelse try t.root().knownType(node, max_depth)) |known| return known;
        return try t.integer(t.checker.intTypeOf(node) orelse return null);
    }

    /// An `or`: a bool, or the first of `arguments` that is not nil.
    fn either(t: *Types, arguments: []const *IrNode) !?*EnvType {
        var all: Join = .{ .types = t };
        for (arguments, 0..) |argument, i| {
            const one = try t.of(argument) orelse return null;
            if (i == 0 and one.* == .primitive and one.primitive.kind == .bool) return one;
            const always = !try t.mayBeNil(one);
            try all.join(if (always or i + 1 == arguments.len) one else try t.present(one));
            if (always) break;
        }
        return all.type;
    }

    /// The type of arithmetic of floats: the widest of those `arguments`
    /// have, no type for literals only; null when that of one is not known, or
    /// none has one.
    fn widestFloat(t: *Types, arguments: []const *IrNode) !?*EnvType {
        var widest: ?u16 = null;
        var literals: ?*EnvType = null;
        var integers = false;
        for (arguments) |argument| {
            const one = try t.of(argument) orelse return null;
            if (one.* == .anyfloat) literals = one;
            if (one.* == .anyint or one.* == .anyfloat) continue;
            switch (numberOf(one) orelse return null) {
                .float => |width| widest = @max(widest orelse 0, width),
                .int => integers = true,
            }
        }
        const width = widest orelse return if (integers) null else literals;
        return try t.primitive(if (width == 32) "f32" else "f64");
    }

    fn bits(t: *Types, kind: dfl.Builtins.Intrinsic, arguments: []const *IrNode) !?*EnvType {
        const ranges = try t.a.alloc(dfl.BitOps.Range, arguments.len);
        for (arguments, ranges) |argument, *range| {
            range.* = if (argument.constIntValue()) |v| .{ .lo = v, .hi = v } else range: {
                const number = numberOf(try t.of(argument) orelse return null) orelse return null;
                if (number != .int) return null;
                break :range rangeOf(number.int);
            };
        }
        const result = dfl.BitOps.resultRange(kind, ranges) orelse return null;
        for ([_]dfl.Builtins.PrimitiveType.Int{ .{ .bits = 128, .signed = true }, .{ .bits = 128, .signed = false } }) |int| {
            const all = rangeOf(int);
            if (all.lo <= result.lo and result.hi <= all.hi) return try t.integer(int);
        }
        return null;
    }
};

/// What one of several forms gives.
const Join = struct {
    types: *Types,
    type: ?*EnvType = null,
    unknown: bool = false,

    fn add(j: *Join, value: *IrNode) !void {
        if (Env.neverYields(value)) return;
        // What a function gives by calling itself its other branches do.
        if (value.* == .call and value.call.target.* == .function and j.types.reading.contains(value.call.target)) return;
        try j.join(try j.types.of(value));
    }

    fn join(j: *Join, other: ?*EnvType) !void {
        const t = j.types;
        const all = j.type;
        j.type = null;
        if (j.unknown) return;
        j.unknown = true;
        const y = other orelse return;
        j.type = if (all) |x| both: {
            // DFL has no type for these.
            if (try t.nested(x) or try t.nested(y)) return;
            const nil = try t.mayBeNil(x) or try t.mayBeNil(y);
            const value = if (isNil(x)) y else if (isNil(y)) x else try j.values(try t.present(x), try t.present(y)) orelse return;
            if (!nil) break :both value;
            break :both try t.nilable(if (value.* == .anyfloat) try t.primitive("f64") else value);
        } else y;
        j.unknown = false;
    }

    /// The type that holds the values of `x` and of `y`.
    fn values(j: *Join, x: *EnvType, y: *EnvType) !?*EnvType {
        const t = j.types;
        if (Env.sameType(x, y)) return x;
        if (x.* == .anyint and y.* == .anyint) return x;
        const float = x.* == .anyfloat or y.* == .anyfloat;
        if (float) return if ((x.* == .anyfloat or x.* == .anyint or numberOf(x) != null) and (y.* == .anyfloat or y.* == .anyint or numberOf(y) != null)) try t.primitive("f64") else null;
        const any: dfl.Builtins.PrimitiveType.Int = .{ .bits = 64, .signed = true };
        const a = numberOf(x) orelse if (x.* == .anyint) Number{ .int = any } else return null;
        const b = numberOf(y) orelse if (y.* == .anyint) Number{ .int = any } else return null;
        if (a == .int and b == .int) {
            if (x.* != .anyint and y.* != .anyint) {
                if (within(a.int, b.int)) return y;
                if (within(b.int, a.int)) return x;
            }
            const wide: dfl.Builtins.PrimitiveType.Int = .{ .bits = 128, .signed = true };
            return if (within(a.int, wide) and within(b.int, wide)) try t.integer(wide) else null;
        }
        return try t.primitive(if ((a == .float and a.float > 32) or (b == .float and b.float > 32)) "f64" else "f32");
    }
};

const Number = union(enum) { int: dfl.Builtins.PrimitiveType.Int, float: u16 };

/// The numbers of type `t`, a refinement's too.
fn numberOf(t: *const EnvType) ?Number {
    const of = base(@constCast(t));
    if (of.* != .primitive) return null;
    return switch (of.primitive.kind) {
        .int => |int| .{ .int = int },
        .float => |float| .{ .float = if (float == .f32) 32 else 64 },
        else => null,
    };
}

fn rangeOf(int: dfl.Builtins.PrimitiveType.Int) dfl.BitOps.Range {
    const one: i130 = 1;
    return if (int.signed)
        .{ .lo = @intCast(-(one << @intCast(int.bits - 1))), .hi = @intCast((one << @intCast(int.bits - 1)) - 1) }
    else
        .{ .lo = 0, .hi = @intCast((one << @intCast(int.bits)) - 1) };
}

fn within(inner: dfl.Builtins.PrimitiveType.Int, outer: dfl.Builtins.PrimitiveType.Int) bool {
    const a = rangeOf(inner);
    const b = rangeOf(outer);
    return b.lo <= a.lo and a.hi <= b.hi;
}

fn isNil(t: *const EnvType) bool {
    return t.* == .primitive and t.primitive.kind == .nil;
}

/// `t` without what refines it. A binding of a type that states something of
/// its values would vouch for them.
fn base(t: *EnvType) *EnvType {
    var out = t;
    while (true) out = switch (out.*) {
        .trait => |r| r.arg_type,
        .intersection => Env.opaqueInner(out) orelse return out,
        else => return out,
    };
}

/// Whether `t` is a type all of which is known.
fn settled(t: *const EnvType) bool {
    return switch (t.*) {
        .byname, .infer_fn, .unknown, .intrinsic_result, .type_param, .anyint, .anyfloat => false,
        .apply => |x| settled(x.constructor) and allSettled(x.args.items),
        .@"struct" => |s| if (s.instance) |instance| allSettled(instance.args) else true,
        .intersection => |x| allSettled(x.parts.items),
        .type_union => |x| allSettled(x.parts.items),
        .complement => |x| settled(x.inner),
        .trait => |x| settled(x.arg_type),
        .function => |x| settled(x.return_type),
        else => true,
    };
}

fn allSettled(types: []const *EnvType) bool {
    for (types) |t| if (!settled(t)) return false;
    return true;
}

// -- The values -----------------------------------------------------------------

/// Where an argument of a call is.
const Argument = struct {
    /// Each place that has it: DFL makes a call of a generic it dispatches as
    /// the program runs one call for each method.
    at: []const **IrNode,
    /// The parameter it is passed for, when the call is a function's.
    formal: ?Env.FnArg = null,
    /// It is a name the call reads first, by which DFL tells its method.
    first: bool = false,
};

/// The arguments of `node`; null when it is no call.
fn argumentsOf(a: std.mem.Allocator, checker: *Checker, node: *IrNode) !?[]Argument {
    switch (node.*) {
        .call => |c| {
            const out = try a.alloc(Argument, c.arguments.items.len);
            const formals: []const Env.FnArg = if (c.target.* == .function) c.target.function.signature.function.args.items else &.{};
            var position: usize = 0;
            for (c.arguments.items, out) |*argument, *to| {
                if (argument.*.* == .keyword_arg) {
                    const k = &argument.*.keyword_arg;
                    to.* = .{ .at = try a.dupe(**IrNode, &.{&k.value}), .formal = for (formals) |f| {
                        if (f.kind == .keyword and sameName(checker, f.arg_name, k.keyword)) break f;
                    } else null };
                    continue;
                }
                while (position < formals.len and formals[position].kind == .keyword) position += 1;
                to.* = .{ .at = try a.dupe(**IrNode, &.{argument}), .formal = if (position < formals.len) formals[position] else null };
                if (position < formals.len and formals[position].kind != .rest) position += 1;
            }
            return out;
        },
        .narrow => |*n| return try a.dupe(Argument, &.{.{ .at = try a.dupe(**IrNode, &.{&n.value}) }}),
        .trait_test => |*t| return try a.dupe(Argument, &.{.{ .at = try a.dupe(**IrNode, &.{&t.value}) }}),
        .let => |*l| {
            if (!checker.refined_calls.contains(node)) return null;
            return dispatched(a, l.body.items[0], .{ .at = try a.dupe(**IrNode, &.{&l.bindings.items[0].init}) }, checker);
        },
        .typecase => |*tc| {
            if (!checker.refined_calls.contains(node)) return null;
            return dispatched(a, node, .{ .at = try a.dupe(**IrNode, &.{&tc.subject}), .first = true }, checker);
        },
        else => return null,
    }
}

/// The arguments of the call `typecase` stands for, of which `subject` is the
/// one that says the method.
fn dispatched(a: std.mem.Allocator, typecase: *IrNode, subject: Argument, checker: *Checker) anyerror!?[]Argument {
    if (typecase.* != .typecase) return null;
    var out: ?[]Argument = null;
    for (typecase.typecase.clauses.items) |clause| {
        if (clause.body.items.len != 1) return null;
        const one = try argumentsOf(a, checker, clause.body.items[0]) orelse return null;
        const all = out orelse {
            out = one;
            continue;
        };
        if (all.len != one.len) return null;
        for (all, one) |*to, from| to.at = try std.mem.concat(a, **IrNode, &.{ to.at, from.at });
    }
    // Each clause has the others, and the subject by a name of its own.
    for (out orelse return null) |*argument| {
        argument.formal = null;
        for (argument.at[1..]) |at| if (at.* != argument.at[0].*) {
            argument.* = subject;
            break;
        };
    }
    return out;
}

fn sameName(checker: *const Checker, x: u64, y: u64) bool {
    return x == y or std.mem.eql(u8, dfl.Resolver.lastComponent(checker.symName(x)), dfl.Resolver.lastComponent(checker.symName(y)));
}

/// What becomes of a subexpression, decided before any is changed.
const Plan = struct {
    at: []const **IrNode,
    node: *IrNode,
    set: *IrNode,
    how: union(enum) {
        /// A name: it stays, after its mark.
        name,
        /// A name the call `node` reads first: its mark comes before that.
        before: *IrNode,
        /// A value known now, printed so: it stays, after its mark.
        constant: []const u8,
        /// Arithmetic of literals, and a copy of it to print: it stays, after
        /// its mark. A binding would make a float of it an `f64`, which is
        /// not the `f32` it is compared with.
        literal: *IrNode,
        /// Bound to a name of this type.
        bind: *EnvType,
    },
};

const Writer = struct {
    a: std.mem.Allocator,
    checker: *Checker,
    types: Types,
    plans: std.ArrayList(Plan) = .empty,
    /// The operands DFL's Zig may leave out, each with its `=`.
    left_out: std.ArrayList(struct { equal: *IrNode, operand: *IrNode }) = .empty,
    names: usize = 0,
    /// The EXPR, when it is an `=` of two structs: what notes their
    /// differences, the function that tells them, and what becomes of the
    /// operands (`compareStructs`).
    compared: ?struct { equal: *IrNode, set: *IrNode, function: *EnvObject, operands: [2]?Plan = .{ null, null } } = null,

    fn ir(w: *Writer, value: IrNode) !*IrNode {
        return w.checker.root.makeIr(value);
    }

    fn ref(w: *Writer, target: *EnvObject) !*IrNode {
        return w.ir(.{ .ref = .{ .target = target } });
    }

    fn list(w: *Writer, nodes: []const *IrNode) !std.ArrayList(*IrNode) {
        var out: std.ArrayList(*IrNode) = .empty;
        try out.appendSlice(w.a, nodes);
        return out;
    }

    fn intrinsic(w: *Writer, name: []const u8, arguments: []const *IrNode) !*IrNode {
        const root = w.checker.root;
        return w.ir(.{ .call = .{ .target = root.lookupFn(try root.source.function_table.add(name)).?, .arguments = try w.list(arguments) } });
    }

    /// A new local of type `t`.
    fn local(w: *Writer, env: *Env, t: *EnvType) !*EnvObject {
        w.names += 1;
        const out = try env.makeObject(.{ .local = .{
            .name = try w.checker.root.source.symbol_table.add(try w.a.print("kwspec-value%{d}", .{w.names})),
            .ltype = t,
            .inferred = true,
        } });
        try env.objects.append(w.a, out);
        return out;
    }

    /// Decide what becomes of the arguments of `node` that `mark` has marks
    /// for, and of those in them.
    fn plan(w: *Writer, node: *IrNode, mark: *const Mark) anyerror!void {
        const arguments = try argumentsOf(w.a, w.checker, node) orelse return;
        // Not the call the macro read: DFL made it another.
        if (arguments.len != mark.count) return;
        const evaluated = if (isEqual(node)) try w.evaluatedOperands(node.call.arguments.items) else null;
        if (evaluated) |operands| for (operands, node.call.arguments.items) |is_evaluated, operand| {
            if (!is_evaluated and operand.* != .nil) try w.left_out.append(w.a, .{ .equal = node, .operand = operand });
        };
        for (mark.arguments.keys(), mark.arguments.values()) |index, inner| {
            if (evaluated) |operands| if (!operands[index]) continue;
            const argument = arguments[index];
            const value = argument.at[0].*;
            if (w.checker.unreached_nils.contains(value)) continue;
            try w.plan(value, inner);
            const set = inner.set orelse continue;
            // It is computed as part of the conversion, exactly, and has no
            // type of its own to hold every value of it.
            if (node.* == .narrow and Checker.fixedTypeArith(node.narrow.policy, value)) continue;
            const how = try w.howShown(node, argument, value) orelse continue;
            const p: Plan = .{ .at = argument.at, .node = value, .set = set, .how = how };
            if (w.compared != null and w.compared.?.equal == node) w.compared.?.operands[index] = p else try w.plans.append(w.a, p);
        }
    }

    /// Which operands of an `=` DFL's Zig evaluates (`emitCall` of its
    /// `ZigBackend`), if only when the other is there: with one that is nil
    /// by its type, the other when that may be nil, and else neither, as the
    /// answer is known. A mark in what is left out would leave `values%` a
    /// `var` nothing assigns, which Zig refuses; so where the type of an
    /// operand is not known, neither is said to be.
    fn evaluatedOperands(w: *Writer, operands: []const *IrNode) ![2]bool {
        var nil: [2]bool = undefined;
        var optional: [2]bool = undefined;
        for (operands, &nil, &optional) |operand, *is_nil, *may_be| {
            const t = try w.types.of(operand) orelse return .{ false, false };
            is_nil.* = isNil(t);
            // DFL may have `nil` for a value of which that is one branch's.
            if (is_nil.* and !try w.givesNil(operand)) return .{ false, false };
            may_be.* = !is_nil.* and try w.types.mayBeNil(t);
        }
        if (!nil[0] and !nil[1]) return .{ true, true };
        return optional;
    }

    /// How the value `value`, the argument `argument` of `call`, is shown;
    /// null when it is not.
    fn howShown(w: *Writer, call: *IrNode, argument: Argument, value: *IrNode) !?@FieldType(Plan, "how") {
        const given = try w.types.of(value) orelse return null;
        if (value.constIntValue()) |n| return .{ .constant = try w.a.print("{d}", .{n}) };
        // DFL may have `nil` for a value of which that is one branch's.
        if (isNil(given)) return if (try w.givesNil(value)) .{ .constant = "nil" } else null;
        if (given.* == .anyfloat and argument.formal == null and isLiteral(value))
            return if (try w.copyLiteral(value)) |copy| .{ .literal = copy } else null;
        const shown = switch (given.*) {
            .anyint => try w.types.primitive("i128"),
            .anyfloat => try w.types.primitive("f64"),
            else => given,
        };
        if (!settled(shown) or try w.checker.root.unprintedPart(shown) != null) return null;
        if (value.* == .ref) return if (argument.first) .{ .before = call } else .name;
        return .{ .bind = try w.typeFor(call, argument, value, shown) orelse return null };
    }

    /// A copy of `node`, a literal or arithmetic of literals; null for a form
    /// that does more.
    fn copyLiteral(w: *Writer, node: *IrNode) anyerror!?*IrNode {
        if (node.* == .anyint or node.* == .anyfloat) return node;
        if (node.* != .call) return null;
        var copy = node.*;
        copy.call.arguments = .empty;
        for (node.call.arguments.items) |argument| try copy.call.arguments.append(w.a, try w.copyLiteral(argument) orelse return null);
        const out = try w.ir(copy);
        try w.keepFacts(node, out);
        return out;
    }

    /// Whether all `node` can give is nil.
    fn givesNil(w: *Writer, node: *IrNode) anyerror!bool {
        return switch (node.*) {
            .nil => true,
            .keyword_arg => |k| w.givesNil(k.value),
            .let => |l| l.body.items.len > 0 and try w.givesNil(l.body.items[l.body.items.len - 1]),
            .block => |b| b.items.len > 0 and try w.givesNil(b.items[b.items.len - 1]),
            .cond => {
                const clauses = w.checker.loweredClauses(node);
                for (clauses) |clause| if (!try w.givesNil(clause.value)) return false;
                return clauses.len > 0;
            },
            .call => |c| {
                const value = if (c.target.* == .function) IrNode.bodyValue(c.target.function.body.items, c.target.function.result) else null;
                // A function's own calls are in a branch, which are no nil.
                const seen = try w.types.reading.getOrPut(w.a, c.target);
                if (seen.found_existing) return false;
                defer _ = w.types.reading.remove(c.target);
                return value != null and try w.givesNil(value.?);
            },
            else => false,
        };
    }

    /// `t` without its refinements, nil kept, and an optional in an optional:
    /// as one, a value whose inner optional is nil would be nil, and an `=`
    /// would leave the other operand out.
    fn whole(w: *Writer, t: *EnvType) !*EnvType {
        return if (try w.types.withoutNil(t)) |some| try w.types.optional(try w.whole(some)) else base(t);
    }

    /// The type of the binding of `value`, which gives a `given`.
    fn typeFor(w: *Writer, call: *IrNode, argument: Argument, value: *IrNode, given: *EnvType) !?*EnvType {
        const root = w.checker.root;
        if (argument.formal) |formal| if (settled(formal.arg_type)) {
            // As the argument is converted. An omitted `&optional` or
            // `&keyword` one is nil, so one that is passed may be.
            const t = base(formal.arg_type);
            if (try root.unprintedPart(t) != null) return null;
            const optional = formal.kind == .optional or formal.kind == .keyword;
            if (optional and formal.default == null and try w.types.nested(given)) return try w.types.optional(t);
            return if (optional and try w.types.mayBeNil(given)) try w.types.nilable(t) else t;
        };
        const all = try w.whole(if (try w.types.nested(given)) (try w.types.alone(value)).? else given);
        if (call.* != .call or call.call.target.* != .intrinsic) return if (isPair(value)) null else all;
        const kind = call.call.target.intrinsic.kind;
        switch (kind) {
            // Arithmetic computes in the type of its first operand that has
            // one, which this may not have.
            .add, .sub, .mul, .div, .floor_div => {
                const number = numberOf(all) orelse return all;
                if (number != .int or try w.checker.floatKind(call) != null) return all;
                return try w.types.integer(w.checker.intTypeOf(value) orelse w.checker.arithInt(call.call.arguments.items) orelse return null);
            },
            // Zig compares an integer with a float that may be nil as they are,
            // but none of the 128 bits that bit operators are given here. Nor
            // does it compare those with an optional in an optional.
            .eq => {
                if (numberOf(all)) |number| if (number == .int and number.int.bits == 128) for (call.call.arguments.items) |operand| {
                    const other = try w.types.alone(operand) orelse continue;
                    if (!try w.types.mayBeNil(other)) continue;
                    if (try w.types.nested(other)) return null;
                    if (numberOf(try w.types.present(other))) |n| if (n == .float) return null;
                };
                return all;
            },
            .car, .cdr, .pair_key, .pair_value => return all,
            // The parts of a pair are converted to those of the type it goes
            // to, which is not known here.
            else => return if (isPair(value)) null else all,
        }
    }

    // -- Changing the expression --------------------------------------------------

    /// `set`, for the value `printed` prints.
    fn note(set: *IrNode, printed: *IrNode) *IrNode {
        set.assign.value.call.arguments.items[4] = printed;
        return set;
    }

    fn print(w: *Writer, set: *IrNode, target: *EnvObject) !*IrNode {
        return note(set, try w.intrinsic("format", &.{ try w.ir(.{ .string = "~S" }), try w.ref(target) }));
    }

    /// What the backend knows of the operand `from`, of `to`.
    fn keepFacts(w: *Writer, from: *IrNode, to: *IrNode) !void {
        const c = w.checker;
        if (c.nonempty_operands.get(from)) |v| try c.nonempty_operands.put(c.allocator, to, v);
        if (c.runtime_checks.get(from)) |v| try c.runtime_checks.put(c.allocator, to, v);
        if (c.stored_lengths.get(from)) |v| try c.stored_lengths.put(c.allocator, to, v);
    }

    fn apply(w: *Writer, scope: *Env) !void {
        // Those in an argument come before it.
        for (w.plans.items) |p| {
            const to = switch (p.how) {
                .name => try w.ir(.{ .block = try w.list(&.{ try w.print(p.set, p.node.ref.target), p.node }) }),
                .before => |call| {
                    // DFL knows the call by its node.
                    const c = w.checker;
                    const moved = try w.ir(call.*);
                    try c.refined_calls.put(c.allocator, moved, c.refined_calls.get(call).?);
                    _ = c.refined_calls.remove(call);
                    call.* = .{ .block = try w.list(&.{ try w.print(p.set, p.node.ref.target), moved }) };
                    continue;
                },
                .constant => |text| try w.ir(.{ .block = try w.list(&.{ note(p.set, try w.ir(.{ .string = text })), p.node }) }),
                .literal => |copy| try w.ir(.{ .block = try w.list(&.{ try w.bound(scope, p.set, copy, try w.types.primitive("f64")), p.node }) }),
                .bind => |t| try w.bound(scope, p.set, p.node, t),
            };
            try w.keepFacts(p.node, to);
            for (p.at) |at| at.* = to;
        }
        if (w.compared != null) try w.compareStructs(scope);
        for (w.left_out.items) |x| try w.mention(x.operand, x.equal);
    }

    /// `(let ((v T VALUE)) SET v)`, SET printing v.
    fn bound(w: *Writer, scope: *Env, set: *IrNode, value: *IrNode, t: *EnvType) !*IrNode {
        const env = try scope.childNamed("(check)");
        const v = try w.local(env, t);
        var bindings: std.ArrayList(IrNode.LetBinding) = .empty;
        try bindings.append(w.a, .{ .object = v, .init = value });
        return w.ir(.{ .let = .{ .env = env, .bindings = bindings, .body = try w.list(&.{ try w.print(set, v), try w.ref(v) }) } });
    }

    /// Name `operand` before `equal`, in code that never runs:
    ///
    ///     (progn (cond (#f OPERAND) (#t nil)) EQUAL)
    ///
    /// Zig refuses a parameter or a `var` that only what is left out uses.
    fn mention(w: *Writer, operand: *IrNode, equal: *IrNode) !void {
        var clauses: std.ArrayList(IrNode.CondClause) = .empty;
        try clauses.append(w.a, .{ .condition = try w.ir(.{ .boolean = false }), .value = operand });
        try clauses.append(w.a, .{ .condition = try w.ir(.{ .boolean = true }), .value = try w.ir(.nil) });
        const forms = try w.list(&.{ try w.ir(.{ .cond = .{ .clauses = clauses } }), try w.ir(equal.*) });
        equal.* = .{ .block = forms };
    }

    /// Bind the two structs a check compares before the `=`, and note their
    /// differences when they are not equal:
    ///
    ///     (let ((v X)) MARK (let ((w Y)) MARK (cond ((= v w) #t) (#t SET #f))))
    ///
    /// They are evaluated as DFL's Zig does for a plain `=`: where one of the
    /// two may be nil that one is first, and the other is left out when it is.
    fn compareStructs(w: *Writer, scope: *Env) !void {
        const c = w.compared.?;
        const operands = c.equal.call.arguments.items;
        var optional: [2]bool = undefined;
        var types: [2]*EnvType = undefined;
        for (c.operands, &optional, &types) |p, *may_be, *t| {
            t.* = try w.whole((try w.types.alone(p.?.node)).?);
            may_be.* = try w.types.mayBeNil(t.*);
        }
        var envs: [2]*Env = undefined;
        var values: [2]*EnvObject = undefined;
        for (types, &envs, &values) |t, *env, *value| {
            env.* = try scope.childNamed("(check)");
            value.* = try w.local(env.*, t);
        }
        const refs = [2]*IrNode{ try w.ref(values[0]), try w.ref(values[1]) };
        c.set.assign.value = try w.ir(.{ .call = .{ .target = c.function, .arguments = try w.list(&refs) } });
        var body = try w.either(
            try w.ir(.{ .call = .{ .target = c.equal.call.target, .arguments = try w.list(&.{ try w.ref(values[0]), try w.ref(values[1]) }) } }),
            true,
            try w.ir(.{ .block = try w.list(&.{ c.set, try w.ir(.{ .boolean = false }) }) }),
        );
        const first: usize = if (optional[1] and !optional[0]) 1 else 0;
        for ([_]usize{ 1 - first, first }) |i| {
            if (i == first and optional[0] != optional[1]) {
                const absent = try w.ir(.{ .call = .{ .target = c.equal.call.target, .arguments = try w.list(&.{ try w.ref(values[i]), try w.ir(.nil) }) } });
                body = try w.either(absent, false, body);
            }
            var bindings: std.ArrayList(IrNode.LetBinding) = .empty;
            try bindings.append(w.a, .{ .object = values[i], .init = operands[i] });
            body = try w.ir(.{ .let = .{ .env = envs[i], .bindings = bindings, .body = try w.list(&.{ try w.print(c.operands[i].?.set, values[i]), body }) } });
        }
        c.equal.* = body.*;
    }

    /// `(cond (CONDITION SAYS) (#t OTHER))`.
    fn either(w: *Writer, condition: *IrNode, says: bool, other: *IrNode) !*IrNode {
        var clauses: std.ArrayList(IrNode.CondClause) = .empty;
        try clauses.append(w.a, .{ .condition = condition, .value = try w.ir(.{ .boolean = says }) });
        try clauses.append(w.a, .{ .condition = try w.ir(.{ .boolean = true }), .value = other });
        return w.ir(.{ .cond = .{ .clauses = clauses } });
    }
};

fn isEqual(node: *const IrNode) bool {
    return node.* == .call and node.call.target.* == .intrinsic and node.call.target.intrinsic.kind == .eq and node.call.arguments.items.len == 2;
}

/// Whether the Zig of `node` is a literal, or what Zig computes of literals
/// (DFL's `ZigBackend.emitsComptime`).
fn isLiteral(node: *const IrNode) bool {
    return switch (node.*) {
        .anyint, .anyfloat => true,
        .keyword_arg => |k| isLiteral(k.value),
        .let => |l| l.body.items.len > 0 and isLiteral(l.body.items[l.body.items.len - 1]),
        .block => |b| b.items.len > 0 and isLiteral(b.items[b.items.len - 1]),
        .call => |c| {
            if (c.target.* != .intrinsic or c.arguments.items.len == 0) return false;
            switch (c.target.intrinsic.kind) {
                .id, .add, .sub, .mul, .div, .floor_div => {},
                else => return false,
            }
            for (c.arguments.items) |argument| if (!isLiteral(argument)) return false;
            return true;
        },
        else => false,
    };
}

/// Whether `node` gives the pair a `cons` makes.
fn isPair(node: *IrNode) bool {
    const tail = node.valueTail();
    return tail.* == .call and tail.call.target.* == .intrinsic and tail.call.target.intrinsic.kind == .cons;
}

/// Write the values of the checks of the program in `pipeline`, which is
/// checked and about to be emitted.
pub fn instrument(pipeline: *Pipeline) !void {
    const checker = pipeline.checker orelse return;
    const a = pipeline.allocator;
    for (try checksOf(a, checker)) |check| {
        var w: Writer = .{ .a = a, .checker = checker, .types = .{ .a = a, .checker = checker } };
        const expression = check.expression.*;
        const structs = try comparedStructs(&w.types, check);
        if (structs) |s| if (try differencesFunction(checker, s)) |function| {
            w.compared = .{ .equal = expression, .set = check.compared.?, .function = function };
        };
        try w.plan(expression, &check.root);
        // Both are shown or their differences are not: `hasDiff` takes a type
        // only if each part of it is printed.
        if (w.compared) |c| if (c.operands[0] == null or c.operands[1] == null) {
            for (c.operands) |operand| if (operand) |p| try w.plans.append(a, p);
            w.compared = null;
        };
        // Each mark goes to its subexpression, or away.
        check.body.items[0] = check.body.items[check.body.items.len - 1];
        check.body.shrinkRetainingCapacity(1);
        try w.apply(check.function.function.env);
    }
}

// -- The differences of two structs ----------------------------------------------

/// Two structs a `check` compares.
const Compared = struct { module: []const u8, type: *EnvType };

/// What the `=` that is the EXPR of `check` compares: two values of one
/// struct, or that may be nil, that `kwspec:diff` takes; null for others.
fn comparedStructs(types: *Types, check: Check) !?Compared {
    if (check.compared == null or !isEqual(check.expression.*)) return null;
    const operands = check.expression.*.call.arguments.items;
    const x = try types.of(operands[0]) orelse return null;
    const y = try types.of(operands[1]) orelse return null;
    const s = base(try types.present(x));
    if (s.* != .@"struct" or !Env.sameType(s, base(try types.present(y)))) return null;
    var seen: std.ArrayList(*const EnvType) = .empty;
    if (!try hasDiff(types.checker, s, &seen)) return null;
    return .{
        .module = types.checker.definingModule(check.function),
        .type = if (try types.mayBeNil(x) or try types.mayBeNil(y)) try types.nilable(s) else s,
    };
}

/// The function `defineDifferences` added for `of`.
fn differencesFunction(checker: *Checker, of: Compared) !?*EnvObject {
    for (checker.root.functions.items) |o| {
        if (o.* != .function) continue;
        const name = checker.functionName(o);
        if (!std.mem.startsWith(u8, name, of.module) or !std.mem.startsWith(u8, name[of.module.len..], differences_name)) continue;
        if (Env.sameType(o.function.signature.function.args.items[0].arg_type, of.type)) return o;
    }
    return null;
}

/// Add, for each type of struct the checks of a module compare,
///
///     (defun MODULE:kwspec-differences%N ((x TYPE) (y TYPE)) (kwspec:diff x y))
///
/// This is stage 2: the program is checked, and has no error.
pub fn defineDifferences(pipeline: *Pipeline) !void {
    const checker = pipeline.checker orelse return;
    const module = pipeline.module orelse return;
    const a = pipeline.allocator;
    var types: Types = .{ .a = a, .checker = checker };
    var made: std.ArrayList(Compared) = .empty;
    for (try checksOf(a, checker)) |check| {
        const compared = try comparedStructs(&types, check) orelse continue;
        for (made.items) |m| {
            if (std.mem.eql(u8, m.module, compared.module) and Env.sameType(m.type, compared.type)) break;
        } else {
            try made.append(a, compared);
            const loc = check.function.function.loc;
            var parameters: [2]dfl.Parser.ArglistComponent = undefined;
            var arguments: [2]Node = undefined;
            for ([_][]const u8{ "x", "y" }, &parameters, &arguments) |name, *parameter, *argument| {
                const id = try module.symbol_table.add(try a.print("{s}:{s}%", .{ compared.module, name }));
                const written = try a.create(Node);
                written.* = try typeNode(a, checker, module, compared.type, loc);
                parameter.* = .{ .tag = .arg, .value = .{ .arg = .{ .loc = loc, .name = id, .type = written } } };
                argument.* = .{ .ref = .{ .loc = loc, .symbol_id = id } };
            }
            const call: Node = .{ .function_call = .{ .loc = loc, .name = try module.function_table.add("kwspec:diff"), .params = try a.dupe(Node, &arguments) } };
            try pipeline.emit(.{ .loc = loc, .head = "check", .extension = "kwspec", .payload = @ptrCast(checker) }, "", .{ .function_definition = .{
                .loc = loc,
                .name = try module.function_table.add(try a.print("{s}{s}{d}", .{ compared.module, differences_name, made.items.len })),
                .docstring = "Where two values a `check` compares differ.",
                .arglist = .{ .loc = loc, .arg = try a.dupe(dfl.Parser.ArglistComponent, &parameters) },
                .body = try a.dupe(Node, &.{call}),
            } });
        }
    }
}

/// `t`, a type `hasDiff` takes, as a type expression.
fn typeNode(a: std.mem.Allocator, checker: *Checker, module: *dfl.Resolver.PreparedModule, t: *const EnvType, loc: dfl.Parser.SrcLoc) !Node {
    const Call = struct {
        fn of(b: std.mem.Allocator, c: *Checker, m: *dfl.Resolver.PreparedModule, head: []const u8, parts: []const *EnvType, at: dfl.Parser.SrcLoc) anyerror!Node {
            const params = try b.alloc(Node, parts.len);
            for (parts, params) |part, *param| param.* = try typeNode(b, c, m, part, at);
            return .{ .function_call = .{ .loc = at, .name = try m.function_table.add(head), .params = params } };
        }
    };
    switch (t.*) {
        .type_union => |u| return Call.of(a, checker, module, "or", u.parts.items, loc),
        .apply => |x| return Call.of(a, checker, module, checker.symName(Env.typeName(x.constructor).?), x.args.items, loc),
        .@"struct" => |s| if (s.instance) |instance| return Call.of(a, checker, module, checker.symName(instance.template.name), instance.args, loc),
        // What it refines has the same places to differ in.
        .trait => |r| return typeNode(a, checker, module, r.arg_type, loc),
        else => {},
    }
    if (isNil(t)) return .{ .nil = .{} };
    return .{ .ref = .{ .loc = loc, .symbol_id = Env.typeName(t).? } };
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
