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

//! The generators of the specs' arguments (KWSPEC design §7.1): one function
//! for each type an argument, a slot or an element has, made in stage 2 from
//! what the checker knows of the type, of the functions of
//! src/kwspec/gen.dfl. The rules are those of DFL's own property tests
//! (dataflow-lisp's src/generators.zig); the values are made as the harness
//! runs.
//!
//! A generator is, for a type T over the type B that it refines,
//!
//!   (defun SUITE%generator-K ((r std:random:rng) (w kwspec:gen:walk)) :returns T
//!     (let ((candidates (list B) nil) (pool (list B) nil) (found (list B) nil) (tries u64 0))
//!       (push-back candidates CANDIDATE)...
//!       (foreach candidates (let ((x B it)) (typecase x (T (push-back pool it)) (nil))))
//!       (unless (kwspec:gen:walks-p w (length pool))
//!         (while (and (= (length found) 0) (< tries kwspec:gen:attempts))
//!           (let ((drawn B DRAW) (x B drawn)) (typecase x (T (push-back found drawn)) (nil)))
//!           (setf tries (+| u64 tries 1))))
//!       (let ((x B (kwspec:gen:pick "T" w found pool)))
//!         (typecase x (T x) ((raise :no-candidate))))))
//!
//! so no value leaves it that a `typecase` did not take for a T: the checker
//! holds the last one to that, by the `:returns`. It never raises, as `pick`
//! gives a value the first ones took, or raises itself. The
//! CANDIDATEs are the ends of what T accepts, and DRAW is a random B within
//! them. A struct, a list and an `(or T nil)` are made of their parts'
//! generators; a refinement of one draws from the generator of what it
//! refines.
//!
//! The code is written as DFL text, with the names the merged program has. No
//! macro is expanded in it, so a lambda is a `$(...)`.

const std = @import("std");
const dfl = @import("dfl");
const diff = @import("diff.zig");
const form = @import("form.zig");
const Parser = dfl.Parser;
const Reader = dfl.Reader;
const Regex = dfl.Regex;
const Resolver = dfl.Resolver;
const StringModel = dfl.StringModel.StringModel;
const Module = Resolver.PreparedModule;
const Env = Resolver.Resolver.Environment;
const EnvType = Env.EnvType;
const EnvObject = Env.EnvObject;
const IntervalSet = dfl.IntervalSet.IntervalSet;
const Num = dfl.IntervalSet.Num;
const Int = dfl.Builtins.PrimitiveType.Int;

/// The modules whose functions the code made here calls.
pub const needed = [_][]const u8{ "kwspec", "kwspec:gen", "std:random" };
/// The externs it calls.
pub const externs = [_][]const u8{"std:random:make"};

/// The function the DFL text `text` defines, of the module `home`, each form
/// of it at `loc`. Its names are those of the program `module`.
pub fn definition(a: std.mem.Allocator, module: *Module, home: []const u8, text: []const u8, loc: Parser.SrcLoc) !Parser.FunctionDefinitionNode {
    const source = try a.dupeSentinel(u8, text, 0);
    const read = try Reader.read(a, 0, source);
    if (read.errors.len > 0) return error.GeneratedCodeUnreadable;
    var parser: Parser = .init(a, source);
    parser.source_name = loc.file;
    const span: Reader.Span = .{ .start = loc.start_byte, .end = loc.end_byte, .line = loc.line, .expansion = loc.expansion };
    parser.read_forms = try diff.placed(a, read.forms, span, "");
    var node = try parser.parseNext() orelse return error.GeneratedCodeUnreadable;
    if (node != .function_definition) return error.GeneratedCodeUnreadable;
    // The function is `home`'s, whatever other module has its spelling.
    _ = try module.function_table.addOwned(parser.function_intern_table.get(node.function_definition.name), home);
    try Resolver.translate(&module.symbol_table, &module.function_table, &parser.symbol_intern_table, &parser.function_intern_table, &node);
    return node.function_definition;
}

/// What runs a case of the spec `payload` (`kwspec:main:entry`), before the
/// types of its arguments are known; all of it for a spec without arguments.
pub fn provisionalCase(a: std.mem.Allocator, module: *Module, home: []const u8, payload: *const form.Payload, loc: Parser.SrcLoc) !Parser.FunctionDefinitionNode {
    const body = if (payload.what.spec.args.len > 0) "(kwspec:main:no-case c)" else no_arguments: {
        const name = module.function_table.get(payload.function.function_definition.name);
        break :no_arguments try a.print("(kwspec:main:run-case c #'{0s}%config #'{0s}%run)", .{name});
    };
    return definition(a, module, home, try a.print(
        \\(defun {s} ((c kwspec:main:case)) :returns u8
        \\  "Runs a case of {s}: generated by kwspec."
        \\  {s})
    , .{ payload.case, payload.name, body }), loc);
}

/// A name for the function `provisionalCase` and `Generators.case` make for
/// `payload`, of the suite's module `home`: `NAME%case`, with a number after
/// it when the program has the name.
pub fn caseName(a: std.mem.Allocator, module: *const Module, home: []const u8, payload: *const form.Payload) ![]const u8 {
    var name = try a.print("{s}:{s}%case", .{ home, payload.name });
    var n: usize = 0;
    while (module.function_table.table.getIndex(name) != null or module.symbol_table.table.getIndex(name) != null) : (n += 1)
        name = try a.print("{s}:{s}%case-{d}", .{ home, payload.name, n });
    return name;
}

pub const Generators = struct {
    a: std.mem.Allocator,
    module: *Module,
    checker: *dfl.Typecheck.Checker,
    /// The module they are in, and what their names start with.
    home: []const u8,
    prefix: []const u8,
    /// Where the spec that needs them is.
    loc: Parser.SrcLoc,
    made: std.ArrayList(Made) = .empty,
    /// The generators that no one has emitted yet.
    new: std.ArrayList(Parser.FunctionDefinitionNode) = .empty,
    /// Of an `error.Refused`: what of the type is generated by nothing.
    why: []const u8 = "",
    /// The number the next generator's name ends in.
    named: usize = 0,
    /// The number the next variable of a generator ends in.
    next: usize = 0,

    const Made = struct { type: *EnvType, within: ?IntervalSet, name: []const u8 };
    const Text = std.ArrayList(u8);
    pub const Error = anyerror;

    /// The function `payload.case` names for the spec `payload`, whose
    /// arguments are the parameters `args` after the first. Each argument
    /// for which there is no generator is told to `refused`.
    pub fn case(g: *Generators, payload: *const form.Payload, args: []const Env.FnArg, within: []const ?IntervalSet, refused: anytype) Error!?Parser.FunctionDefinitionNode {
        const spec = g.module.function_table.get(payload.function.function_definition.name);
        var bindings: Text = .empty;
        var names: Text = .empty;
        var inputs: []const u8 = "c";
        var whole = true;
        for (payload.what.spec.args, args, within, 0..) |arg, param, set, i| {
            const generator = g.of(param.arg_type, set) catch |err| switch (err) {
                error.Refused => {
                    try refused.argument(arg, g.why);
                    whole = false;
                    continue;
                },
                else => |e| return e,
            };
            try bindings.print(g.a, " (a{0d} {1s} ({2s} r (kwspec:main:argument c {0d})))", .{ i, try g.typeText(param.arg_type), generator });
            try names.print(g.a, " a{d}", .{i});
            inputs = try g.a.print("(kwspec:main:with-input {s} \"{s}\" (format \"~S\" a{d}))", .{ inputs, arg.name, i });
        }
        if (!whole) return null;
        return try definition(g.a, g.module, g.home, try g.a.print(
            \\(defun {0s} ((c kwspec:main:case)) :returns u8
            \\  "Generates the inputs of a case of {1s}, and runs it: generated by kwspec."
            \\  (let ((r std:random:rng (std:random:make (kwspec:main:case-seed c))))
            \\    (catch (let ({2s})
            \\             (kwspec:main:run-case {3s}
            \\               $(() ({4s}%config{5s}))
            \\               $(((ex kwspec:executor)) ({4s}%run ex{5s}))))
            \\      (:no-candidate (kwspec:main:ungenerated c)))))
        , .{ payload.case, payload.name, bindings.items, inputs, spec, names.items }), g.loc);
    }

    /// The name of the generator of `t`, made when there is none yet; of its
    /// numbers in `within` alone, when that is given.
    fn of(g: *Generators, t: *EnvType, within: ?IntervalSet) Error![]const u8 {
        for (g.made.items) |made| {
            if (!Env.sameType(made.type, t) or (made.within == null) != (within == null)) continue;
            if (within == null or within.?.eql(made.within.?)) return made.name;
        }
        const name = try g.freeName();
        // Before its body: a struct may hold a list of itself.
        try g.made.append(g.a, .{ .type = t, .within = within, .name = name });
        errdefer g.forget(t);
        const body = try g.bodyOf(t, within);
        try g.new.append(g.a, try definition(g.a, g.module, g.home, try g.a.print(
            \\(defun {s} ((r std:random:rng) (w kwspec:gen:walk)) :returns {s}
            \\  "A value of the type {s}: generated by kwspec."
            \\  (declare (ignorable r w))
            \\  {s})
        , .{ name, try g.typeText(t), try g.shown(t), body }), g.loc));
        return name;
    }

    /// A name for a generator, which no function of the program has.
    fn freeName(g: *Generators) Error![]const u8 {
        while (true) {
            const name = try g.a.print("{s}%generator-{d}", .{ g.prefix, g.named });
            g.named += 1;
            const id = try g.module.function_table.add(name);
            if (g.checker.root.lookupFn(id) == null and g.checker.root.lookupGeneric(id) == null) return name;
        }
    }

    /// Take back that `t` has a generator: it is refused, and is to be again
    /// where another argument has it. The names of those made after it stay.
    fn forget(g: *Generators, t: *const EnvType) void {
        for (g.made.items) |*made| {
            if (made.type == t) made.type = @constCast(&none);
        }
    }
    const none: EnvType = .unknown;

    fn refuse(g: *Generators, t: *const EnvType, comptime what: []const u8) Error {
        const text = g.env().typeText(t) catch |err| return err;
        g.why = g.a.print("{s} is " ++ what, .{text}) catch |err| return err;
        return error.Refused;
    }

    fn env(g: *const Generators) *const Env {
        return g.checker.root;
    }

    fn bodyOf(g: *Generators, t: *EnvType, within: ?IntervalSet) Error![]const u8 {
        var tests: std.ArrayList([]const u8) = .empty;
        const base = try g.layers(t, &tests);
        if (Env.isStringType(base)) return g.string(t, base, tests.items);
        switch (base.*) {
            .primitive => |p| switch (p.kind) {
                .int => |int| return g.integer(t, base, int, tests.items, within),
                .float => |float| return g.floating(t, base, float, tests.items, within),
                .bool => return g.leaf(t, base, tests.items, null, "(push-back candidates #t) (push-back candidates #f)", "(kwspec:gen:any! r candidates)"),
                .nil => return g.refuse(base, "no type of an input: it has one value"),
                .string => unreachable, // `isStringType`
                .bytes, .mut_bytes, .reader, .writer => return g.refuse(base, "a view of bytes or a stream, which the host holds"),
            },
            .@"enum" => |e| {
                var members: Text = .empty;
                for (e.values) |id| try members.print(g.a, "(push-back candidates {s}) ", .{g.module.symbol_table.get(id)});
                return g.leaf(t, base, tests.items, null, members.items, "(kwspec:gen:any! r candidates)");
            },
            .@"struct", .apply, .type_union => {},
            .@"union", .union_variant => return g.refuse(base, "a union"),
            .function => return g.refuse(base, "a function's type"),
            else => return g.refuse(base, "of no kind that has values to generate"),
        }
        // A refinement of a type made of parts: values of that type, until
        // one satisfies it.
        if (tests.items.len > 0) return g.leaf(t, base, tests.items, null, "", try g.a.print("({s} r (kwspec:gen:again w tries))", .{try g.of(base, null)}));
        return switch (base.*) {
            .@"struct" => g.structure(base),
            .type_union => |u| g.optional(base, u.parts.items),
            else => g.list(base),
        };
    }

    /// The type `t` refines, which has no refinement around it. `tests` gets
    /// the types, as text, that a `typecase` each is to test a value of it
    /// for, the last of them `t`: a trait may be tested only where the
    /// clauses before say that the value is of the type it is over (DFL's
    /// spec, §7.7).
    fn layers(g: *Generators, t: *EnvType, tests: *std.ArrayList([]const u8)) Error!*EnvType {
        const refined = switch (t.*) {
            .trait => |tr| tr.arg_type,
            .complement => |c| if (c.inner.* == .trait) c.inner.trait.arg_type else return g.refuse(t, "a `not` of no trait"),
            .intersection => |i| {
                // `(opaque T)` is T where a value is tested.
                if (i.opaque_type) return g.layers(i.parts.items[0], tests);
                return g.shared(t, i.parts.items, tests);
            },
            else => return t,
        };
        const base = try g.layers(refined, tests);
        const trait = if (t.* == .trait) t else t.complement.inner;
        if (g.checker.traitEffects(trait).alloc) return g.refuse(trait, "a trait whose test allocates, which no typecase takes");
        try tests.append(g.a, try g.typeText(t));
        return base;
    }

    /// `layers` of `t`, the `and` of `parts`: the first tests of all of them
    /// are one, `(and TEST...)`, as are the second, and so on to `t`.
    fn shared(g: *Generators, t: *EnvType, parts: []const *EnvType, tests: *std.ArrayList([]const u8)) Error!*EnvType {
        const of_parts = try g.a.alloc([]const []const u8, parts.len);
        var most: usize = 1;
        // DFL holds a number of an `and` as one of its first part.
        var base: *EnvType = undefined;
        for (parts, of_parts, 0..) |part, *of_part, i| {
            var out: std.ArrayList([]const u8) = .empty;
            const under = try g.layers(part, &out);
            if (i == 0) base = under;
            if (!Env.sameType(base, under)) {
                // DFL tests no float for a trait over an integer type.
                if (!isNumber(base) or !isNumber(under) or (base.primitive.kind == .float and under.primitive.kind == .int)) return g.refuse(t, "an `and` of refinements of more than one type");
                // A trait takes no number that the type it is over has not.
                if (base.primitive.kind == .int and under.primitive.kind == .int) {
                    const held = base.primitive.kind.int;
                    const taken = under.primitive.kind.int;
                    if (held.min() < taken.min() or held.max() > taken.max()) try out.insert(g.a, 0, try g.typeText(under));
                }
            }
            if (out.items.len == 0) try out.append(g.a, try g.typeText(part));
            most = @max(most, out.items.len);
            of_part.* = out.items;
        }
        for (0..most) |n| {
            var out: Text = .empty;
            try out.appendSlice(g.a, "(and");
            for (of_parts) |of_part| try out.print(g.a, " {s}", .{of_part[@min(n, of_part.len - 1)]});
            try out.append(g.a, ')');
            try tests.append(g.a, out.items);
        }
        return base;
    }

    fn isNumber(t: *const EnvType) bool {
        return t.* == .primitive and (t.primitive.kind == .int or t.primitive.kind == .float);
    }

    /// Append to `out` the traits, and the `not`s of one, that `t` is made
    /// of.
    fn refinements(g: *Generators, t: *EnvType, out: *std.ArrayList(*EnvType)) Error!void {
        switch (t.*) {
            .trait => |tr| try g.refinements(tr.arg_type, out),
            .complement => |c| try g.refinements(c.inner.trait.arg_type, out),
            .intersection => |i| return for (i.parts.items) |part| try g.refinements(part, out),
            else => return,
        }
        try out.append(g.a, t);
    }

    /// `then` where `x`, a value of the type below `tests`, is of each
    /// and satisfies `guard`; `otherwise` where it is not of one of `tests`.
    fn tested(g: *Generators, tests: []const []const u8, guard: ?[]const u8, then: []const u8, otherwise: []const u8) Error![]const u8 {
        var out = then;
        if (guard) |test_text| out = try g.a.print("(when {s} {s})", .{ test_text, out });
        var i = tests.len;
        while (i > 0) {
            i -= 1;
            out = try g.a.print("(typecase x ({s} {s}) ({s}))", .{ tests[i], out, otherwise });
        }
        return out;
    }

    /// The body of a generator that tests what it takes: `push` puts its
    /// candidates in `candidates`, and `draw` is a random one.
    fn leaf(g: *Generators, t: *EnvType, base: *EnvType, tests: []const []const u8, guard: ?[]const u8, push: []const u8, draw: []const u8) Error![]const u8 {
        return g.a.print(
            \\(let ((candidates (list {0s}) nil) (pool (list {0s}) nil) (found (list {0s}) nil) (tries u64 0))
            \\  {1s}
            \\  (foreach candidates (let ((x {0s} it)) (declare (ignorable x)) {2s}))
            \\  (unless (kwspec:gen:walks-p w (length pool))
            \\    (while (and (= (length found) 0) (< tries kwspec:gen:attempts))
            \\      (let ((drawn {0s} {3s}) (x {0s} drawn)) (declare (ignorable x)) {4s})
            \\      (setf tries (+| u64 tries 1))))
            \\  (let ((x {0s} (kwspec:gen:pick {5s} w found pool))) {6s}))
        , .{
            try g.typeText(base),
            push,
            try g.tested(tests, guard, "(push-back pool it)", "nil"),
            draw,
            try g.tested(tests, guard, "(push-back found drawn)", "nil"),
            try g.literal(try g.env().typeText(t)),
            try g.tested(tests, null, "x", "(raise :no-candidate)"),
        });
    }

    // -- Numbers ----------------------------------------------------------

    /// The numbers `t` accepts, as far as the checker can tell from its
    /// traits; all of them where it cannot.
    fn numbers(g: *Generators, t: *EnvType) Error!IntervalSet {
        switch (t.*) {
            .primitive => |p| switch (p.kind) {
                .int => |int| return .fromRange(g.a, int.min(), int.max()),
                else => return IntervalSet.full_set,
            },
            .trait => |tr| {
                const below = try g.numbers(tr.arg_type);
                return switch (try g.checker.traitAcceptance(t)) {
                    .numeric => |set| below.intersect(g.a, set),
                    else => below,
                };
            },
            .intersection => |i| {
                var set = IntervalSet.full_set;
                for (i.parts.items) |part| set = try set.intersect(g.a, try g.numbers(part));
                return set;
            },
            .complement => |c| {
                const below = try g.numbers(c.inner.trait.arg_type);
                return switch (try g.checker.traitAcceptance(c.inner)) {
                    .numeric => |set| below.intersect(g.a, try set.complement(g.a)),
                    else => below,
                };
            },
            else => return IntervalSet.full_set,
        }
    }

    fn integer(g: *Generators, t: *EnvType, base: *EnvType, int: Int, tests: []const []const u8, within: ?IntervalSet) Error![]const u8 {
        const range: Range = .{ .lo = int.min(), .hi = int.max() };
        var ranges: std.ArrayList(Range) = .empty;
        const accepted = try g.numbers(t);
        const set = if (within) |w| try accepted.intersect(g.a, w) else accepted;
        for (set.intervals) |interval| {
            const whole: Range = .{
                .lo = @max(range.lo, wholeAt(interval.lo, true) orelse range.lo),
                .hi = @min(range.hi, wholeAt(interval.hi, false) orelse range.hi),
            };
            if (whole.lo <= whole.hi) try ranges.append(g.a, whole);
        }

        // The ends of each interval, what is around 0, and the middles.
        var candidates: std.ArrayList(i129) = .empty;
        for (ranges.items) |r| for ([_]i129{ r.lo, r.hi }) |end| try addOnce(g.a, &candidates, end);
        for ([_]i129{ 0, 1, -1 }) |n| {
            for (ranges.items) |r| if (r.lo <= n and n <= r.hi) try addOnce(g.a, &candidates, n);
        }
        for (ranges.items) |r| try addOnce(g.a, &candidates, r.lo + @divTrunc(r.hi - r.lo, 2));

        var push: Text = .empty;
        for (candidates.items) |n| try push.print(g.a, "(push-back candidates {d}) ", .{n});
        // Where nothing is accepted, what is drawn is refused.
        if (ranges.items.len == 0) try ranges.append(g.a, range);
        const draws = try g.a.alloc([]const u8, ranges.items.len);
        for (ranges.items, draws) |r, *draw| {
            const low: u129 = @bitCast(r.lo);
            draw.* = try g.a.print("(wrap {s} (kwspec:gen:offset! r {d} {d}))", .{ try g.typeText(base), @as(u128, @truncate(low)), @as(u128, @intCast(r.hi - r.lo)) });
        }
        var guard: ?[]const u8 = null;
        if (within != null and !try accepted.subsetOf(g.a, within.?)) {
            const parts = try g.a.alloc([]const u8, ranges.items.len);
            for (ranges.items, parts) |r, *part| part.* = try g.a.print("(and (>= x {d}) (<= x {d}))", .{ r.lo, r.hi });
            guard = try g.joined("or", parts);
        }
        return g.leaf(t, base, tests, guard, push.items, try g.choice(draws));
    }

    const Range = struct { lo: i129, hi: i129 };

    /// The test `(OP PART...)`, OP `and` or `or`.
    fn joined(g: *Generators, comptime op: []const u8, parts: []const []const u8) Error![]const u8 {
        return switch (parts.len) {
            0 => if (comptime std.mem.eql(u8, op, "and")) "#t" else "#f",
            1 => parts[0],
            else => g.a.print("(" ++ op ++ " {s})", .{try std.mem.join(g.a, " ", parts)}),
        };
    }

    fn addOnce(a: std.mem.Allocator, out: *std.ArrayList(i129), n: i129) !void {
        if (std.mem.findScalar(i129, out.items, n) == null) try out.append(a, n);
    }

    /// The first whole number from the lower end `bound` of an interval on,
    /// or the last up to its higher end; null for an infinite end.
    fn wholeAt(bound: IntervalSet.Bound, low: bool) ?i129 {
        switch (bound.value) {
            .neg_inf, .pos_inf => return null,
            .int => |n| {
                if (bound.inclusive) return n;
                return if (low) n +| 1 else n -| 1;
            },
            // No whole number: those are `.int`.
            .float => |x| return dfl.IntervalSet.f64ToI129(if (low) @ceil(x) else @floor(x)),
        }
    }

    fn floating(g: *Generators, t: *EnvType, base: *EnvType, float: dfl.Builtins.PrimitiveType.Float, tests: []const []const u8, within: ?IntervalSet) Error![]const u8 {
        const accepted = try g.numbers(t);
        const set = if (within) |w| try accepted.intersect(g.a, w) else accepted;
        var push: Text = .empty;
        var draws: std.ArrayList([]const u8) = .empty;
        if (set.isFull()) {
            for ([_]f64{ -float_window, -1, 0, 1, float_window }) |x| try g.pushFloat(&push, float, x);
        } else for (set.intervals) |interval| {
            const lo = interval.lo.value.toF64();
            const hi = interval.hi.value.toF64();
            if (std.math.isFinite(lo)) try g.pushFloat(&push, float, floatAt(float, lo, interval.lo.inclusive, true));
            if (std.math.isFinite(hi)) try g.pushFloat(&push, float, floatAt(float, hi, interval.hi.inclusive, false));
            if (interval.contains(.from(@as(f64, 0)))) try g.pushFloat(&push, float, 0);
            if (std.math.isFinite(lo) and std.math.isFinite(hi)) try g.pushFloat(&push, float, lo / 2 + hi / 2);
        }
        for (set.intervals) |interval| {
            // What of it is within the window; all of it when nothing is.
            var lo = @max(interval.lo.value.toF64(), -float_window);
            var hi = @min(interval.hi.value.toF64(), float_window);
            if (lo > hi) {
                lo = if (std.math.isFinite(interval.lo.value.toF64())) interval.lo.value.toF64() else interval.hi.value.toF64();
                hi = if (std.math.isFinite(interval.hi.value.toF64())) interval.hi.value.toF64() else interval.lo.value.toF64();
            }
            try draws.append(g.a, try g.a.print("(kwspec:gen:float! r {s} {s})", .{ try g.floatText(f64, lo), try g.floatText(f64, hi) }));
        }
        if (draws.items.len == 0) try draws.append(g.a, "0.0");
        var guard: ?[]const u8 = null;
        if (within != null and !try accepted.subsetOf(g.a, within.?)) {
            const parts = try g.a.alloc([]const u8, set.intervals.len);
            for (set.intervals, parts) |interval, *part| {
                var ends: std.ArrayList([]const u8) = .empty;
                if (!interval.lo.value.isInf()) try ends.append(g.a, try g.a.print("({s} x {s})", .{ if (interval.lo.inclusive) ">=" else ">", try g.floatText(f64, interval.lo.value.toF64()) }));
                if (!interval.hi.value.isInf()) try ends.append(g.a, try g.a.print("({s} x {s})", .{ if (interval.hi.inclusive) "<=" else "<", try g.floatText(f64, interval.hi.value.toF64()) }));
                part.* = try g.joined("and", ends.items);
            }
            guard = try g.joined("or", parts);
        }
        return g.leaf(t, base, tests, guard, push.items, try g.choice(draws.items));
    }

    /// Random floats lie within it of 0, as whole numbers beyond it are not
    /// all floats: 2^53.
    const float_window: f64 = 9007199254740992;

    /// The float of the type `float` nearest to the end `x` of an interval,
    /// from inside it.
    fn floatAt(float: dfl.Builtins.PrimitiveType.Float, x: f64, inclusive: bool, low: bool) f64 {
        switch (float) {
            inline else => |tag| {
                const F = if (tag == .f32) f32 else f64;
                const near: F = @floatCast(x);
                const inside = if (low) near > x or (inclusive and near == x) else near < x or (inclusive and near == x);
                if (inside) return near;
                return std.math.nextAfter(F, near, if (low) std.math.inf(F) else -std.math.inf(F));
            },
        }
    }

    fn pushFloat(g: *Generators, out: *Text, float: dfl.Builtins.PrimitiveType.Float, x: f64) Error!void {
        const text = switch (float) {
            .f32 => try g.floatText(f32, @floatCast(x)),
            .f64 => try g.floatText(f64, x),
        };
        try out.print(g.a, "(push-back candidates {s}) ", .{text});
    }

    /// `x` as a DFL literal, which has a point and no exponent.
    fn floatText(g: *Generators, comptime F: type, x: F) Error![]const u8 {
        const text = try g.a.print("{d}", .{x});
        return if (std.mem.findScalar(u8, text, '.') != null) text else g.a.print("{s}.0", .{text});
    }

    // -- Strings ----------------------------------------------------------

    fn string(g: *Generators, t: *EnvType, base: *EnvType, tests: []const []const u8) Error![]const u8 {
        const lengths = try g.checker.typeLengths(t);
        var models: std.ArrayList(StringModel) = .empty;
        // The lengths first, as they stand for the traits that they decide.
        if (lengths) |set| try models.append(g.a, .{ .length = set });
        var traits: std.ArrayList(*EnvType) = .empty;
        try g.refinements(t, &traits);
        for (traits.items) |refinement| try models.append(g.a, switch (refinement.*) {
            .trait => if (lengths != null and (try g.checker.traitAcceptance(refinement)) == .length) continue else try g.checker.stringModel(refinement),
            .complement => |c| complement: {
                const inner = try g.a.create(StringModel);
                inner.* = try g.checker.stringModel(c.inner);
                break :complement .{ .not = inner };
            },
            else => unreachable, // `refinements`
        });
        const model = try g.combined(.{ .all = models.items });

        var pool: std.ArrayList([]const u8) = .empty;
        try g.matching(model, null, &pool);
        try dfl.StringModel.boundaryCandidates(g.a, model, &pool);
        try pool.appendSlice(g.a, &.{ "", "a", " " });
        var push: Text = .empty;
        for (pool.items, 0..) |candidate, i| {
            for (pool.items[0..i]) |other| {
                if (std.mem.eql(u8, other, candidate)) break;
            } else try push.print(g.a, "(push-back candidates {s}) ", .{try g.candidateText(candidate)});
        }
        return g.leaf(t, base, tests, null, push.items, try g.sample(model, null));
    }

    /// `model` without an `all` in an `all`, and with the lengths that an
    /// `all` says as one set, its first part, unless they are every length.
    fn combined(g: *Generators, model: StringModel) Error!StringModel {
        switch (model) {
            .all => |parts| {
                var out: std.ArrayList(StringModel) = .empty;
                const every = (try g.lengthsOf(.always)).?;
                var lengths = every;
                for (parts) |part| {
                    const inner = try g.combined(part);
                    const ones: []const StringModel = if (inner == .all) inner.all else &.{inner};
                    for (ones) |one| {
                        if (try g.lengthsOf(one)) |set| lengths = try lengths.intersect(g.a, set) else try out.append(g.a, one);
                    }
                }
                if (out.items.len == 0 or !lengths.eql(every)) try out.insert(g.a, 0, .{ .length = lengths });
                return if (out.items.len == 1) out.items[0] else .{ .all = out.items };
            },
            .any => |parts| {
                const out = try g.a.alloc(StringModel, parts.len);
                for (parts, out) |part, *to| to.* = try g.combined(part);
                return .{ .any = out };
            },
            else => return model,
        }
    }

    /// The lengths of the strings of `model`, when it says nothing else.
    fn lengthsOf(g: *Generators, model: StringModel) Error!?IntervalSet {
        const every = try IntervalSet.fromInterval(g.a, .{ .lo = .incl(0), .hi = .pos_inf });
        switch (model) {
            .always => return every,
            .length => |set| return set,
            .not => |inner| {
                const set = try g.lengthsOf(inner.*) orelse return null;
                return try every.intersect(g.a, try set.complement(g.a));
            },
            .any => |parts| {
                var out = IntervalSet.empty_set;
                for (parts) |part| out = try out.unionWith(g.a, try g.lengthsOf(part) orelse return null);
                return out;
            },
            else => return null,
        }
    }

    /// Append to `out` strings of each pattern of `model`, a `combined`
    /// one, at the ends and in the middle of the lengths they are to have:
    /// `lengths`, and those said beside the pattern. None of a pattern with
    /// no lengths.
    fn matching(g: *Generators, model: StringModel, lengths: ?IntervalSet, out: *std.ArrayList([]const u8)) Error!void {
        switch (model) {
            .regex => |ast| {
                const set = lengths orelse return;
                const ways = try g.waysOf(ast);
                for (try g.spansOf(ways, set, ways.next.len)) |span| {
                    try out.append(g.a, try g.firstOf(ways, span.least));
                    if (span.greatest == span.least) continue;
                    try out.append(g.a, try g.firstOf(ways, span.greatest));
                    var middle = span.least + (span.greatest - span.least) / 2;
                    while (!ways.may(middle, 0)) middle += 1;
                    if (middle != span.least and middle != span.greatest) try out.append(g.a, try g.firstOf(ways, middle));
                }
            },
            .all => |parts| for (parts) |part| try g.matching(part, try g.lengthsBeside(parts, lengths), out),
            .any => |parts| for (parts) |part| try g.matching(part, lengths, out),
            else => {},
        }
    }

    /// `lengths`, within those that `parts`, of a `combined` `all`, say.
    fn lengthsBeside(g: *Generators, parts: []const StringModel, lengths: ?IntervalSet) Error!?IntervalSet {
        if (parts[0] != .length) return lengths;
        return if (lengths) |set| try set.intersect(g.a, parts[0].length) else parts[0].length;
    }

    /// The ways through a pattern, by the places in it: 0 is before the first
    /// byte, and each other is after a byte that a class of the pattern took.
    const Ways = struct {
        /// The class of each place but 0.
        classes: []const Regex.Class,
        /// The places the next byte may lead to from each.
        next: []const []const usize,
        /// For each number of bytes still to come, whether so many may end
        /// the string from each place. After the last of them, those from
        /// `turn` on come again.
        ends: []const []const bool,
        turn: usize,

        fn may(w: Ways, count: usize, place: usize) bool {
            const n = if (count < w.ends.len) count else w.turn + (count - w.turn) % (w.ends.len - w.turn);
            return w.ends[n][place];
        }
    };

    /// The ways through `ast`, for strings of up to `max_length` bytes.
    fn waysOf(g: *Generators, ast: *const Regex.Node) Error!Ways {
        const program = try Regex.compile(g.a, ast);
        // The place after each class that takes some byte.
        const places = try g.a.alloc(usize, program.len);
        var starts: std.ArrayList(usize) = .empty;
        var classes: std.ArrayList(Regex.Class) = .empty;
        try starts.append(g.a, 0);
        try classes.append(g.a, Regex.classEmpty());
        for (program, places, 0..) |inst, *place, at| {
            if (inst != .class or Regex.classRepresentative(inst.class) == null) continue;
            place.* = starts.items.len;
            try starts.append(g.a, at + 1);
            try classes.append(g.a, inst.class);
        }
        const next = try g.a.alloc([]const usize, starts.items.len);
        var row = try g.a.alloc(bool, starts.items.len);
        for (starts.items, next, row) |start, *follow, *end| {
            const seen = try g.a.alloc(bool, program.len);
            @memset(seen, false);
            var found: std.ArrayList(usize) = .empty;
            var open: std.ArrayList(usize) = .empty;
            try open.append(g.a, start);
            while (open.pop()) |at| {
                if (seen[at]) continue;
                seen[at] = true;
                switch (program[at]) {
                    .class => |class| if (Regex.classRepresentative(class) != null) try found.append(g.a, places[at]),
                    .split => |split| try open.appendSlice(g.a, &.{ split.b, split.a }),
                    .jmp => |to| try open.append(g.a, to),
                    .match => {},
                }
            }
            follow.* = found.items;
            end.* = seen[program.len - 1];
        }
        // A row depends on the one before it alone, so one that was there
        // before has the same after it.
        var ends: std.ArrayList([]const bool) = .empty;
        var known: std.StringHashMapUnmanaged(usize) = .empty;
        var turn: usize = 0;
        while (ends.items.len <= dfl.StringModel.max_length) {
            const entry = try known.getOrPut(g.a, std.mem.sliceAsBytes(row));
            if (entry.found_existing) {
                turn = entry.value_ptr.*;
                break;
            }
            entry.value_ptr.* = ends.items.len;
            try ends.append(g.a, row);
            const fewer = row;
            row = try g.a.alloc(bool, fewer.len);
            for (next, row) |follow, *may| may.* = for (follow) |place| {
                if (fewer[place]) break true;
            } else false;
        }
        return .{ .classes = classes.items, .next = next, .ends = ends.items, .turn = turn };
    }

    /// Of an interval of lengths, the least and the greatest that some string
    /// of a pattern has; not every length between them need be one.
    const Span = struct { least: usize, greatest: usize };

    /// For each interval of `lengths`, the least and the greatest of it that
    /// strings of `ways` have, when some do; none is above `max_length`. An
    /// interval without an end goes on for `more` bytes: the least length is
    /// within as many as there are places, as a longer way comes to one of
    /// them twice.
    fn spansOf(g: *Generators, ways: Ways, lengths: IntervalSet, more: usize) Error![]const Span {
        const most = dfl.StringModel.max_length;
        var out: std.ArrayList(Span) = .empty;
        for (lengths.intervals) |interval| {
            const lo = @max(0, wholeAt(interval.lo, true) orelse 0);
            if (lo > most) break;
            const hi: usize = @intCast(@min(most, wholeAt(interval.hi, false) orelse lo + @as(i129, @intCast(more))));
            var least: usize = @intCast(lo);
            while (least <= hi and !ways.may(least, 0)) least += 1;
            if (least > hi) continue;
            var greatest = hi;
            while (!ways.may(greatest, 0)) greatest -= 1;
            try out.append(g.a, .{ .least = least, .greatest = greatest });
        }
        return out.items;
    }

    /// The string of `length` bytes, which some of `ways` has, that goes the
    /// first way there is at each place.
    fn firstOf(g: *Generators, ways: Ways, length: usize) Error![]const u8 {
        const text = try g.a.alloc(u8, length);
        var place: usize = 0;
        for (text, 1..) |*byte, n| {
            place = for (ways.next[place]) |to| {
                if (ways.may(length - n, to)) break to;
            } else unreachable;
            byte.* = Regex.classRepresentative(ways.classes[place]).?;
        }
        return text;
    }

    /// `s` as an expression: a long run of one byte is made as it runs.
    fn candidateText(g: *Generators, s: []const u8) Error![]const u8 {
        if (s.len > 64 and std.mem.allEqual(u8, s, s[0])) return g.a.print("(kwspec:gen:repeated {d} {d})", .{ s[0], s.len });
        return g.literal(s);
    }

    fn literal(g: *Generators, s: []const u8) Error![]const u8 {
        return dfl.Tokenizer.quoteString(g.a, s);
    }

    /// An expression whose value is a random string of `model`, a `combined`
    /// one, as `StringModel.sampleModel` draws one, and of the `lengths`
    /// beside it; the generator tests it.
    fn sample(g: *Generators, model: StringModel, lengths: ?IntervalSet) Error![]const u8 {
        const any_text = "(kwspec:gen:text! r 0 7)";
        switch (model) {
            .always, .never, .opaque_model => return if (lengths) |set| g.sample(.{ .length = set }, null) else any_text,
            // They are the first candidates.
            .one_of => return "(kwspec:gen:any! r candidates)",
            .regex => |ast| return if (lengths) |set| g.walked(ast, set) else g.pattern(ast),
            .length => |own| {
                const set = if (lengths) |beside| try own.intersect(g.a, beside) else own;
                var draws: std.ArrayList([]const u8) = .empty;
                for (set.intervals) |interval| {
                    const most = dfl.StringModel.max_length;
                    const lo = @max(0, wholeAt(interval.lo, true) orelse 0);
                    if (lo > most) break;
                    const hi = @min(most, wholeAt(interval.hi, false) orelse lo + 8);
                    try draws.append(g.a, try g.a.print("(kwspec:gen:text! r {d} {d})", .{ lo, hi }));
                }
                return if (draws.items.len == 0) any_text else g.choice(draws.items);
            },
            .any => |parts| {
                const draws = try g.a.alloc([]const u8, parts.len);
                for (parts, draws) |part, *draw| draw.* = try g.sample(part, lengths);
                return if (draws.len == 0) any_text else g.choice(draws);
            },
            .all => |parts| {
                // The one that says most.
                var best: StringModel = .opaque_model;
                for (parts) |part| {
                    if (rankOf(part) > rankOf(best)) best = part;
                }
                return g.sample(best, try g.lengthsBeside(parts, lengths));
            },
            .not => |inner| return g.choice(&.{
                try g.a.print("(concat {s} \"!\")", .{try g.sample(inner.*, lengths)}),
                try g.sample(.always, lengths),
            }),
        }
    }

    /// How much `model` says: of alternatives, what the best of them does,
    /// as patterns say more than the lengths beside them.
    fn rankOf(model: StringModel) u8 {
        var best = model.rank();
        if (model == .any) for (model.any) |part| {
            best = @max(best, rankOf(part));
        };
        return best;
    }

    /// An expression whose value is a random string that matches `ast`, of a
    /// length in `lengths`: any that there is up to `max_length`, or, where
    /// `lengths` has no end, up to `more_lengths` past its last start.
    fn walked(g: *Generators, ast: *const Regex.Node, lengths: IntervalSet) Error![]const u8 {
        const ways = try g.waysOf(ast);
        const spans = try g.spansOf(ways, lengths, @max(more_lengths, ways.next.len));
        // No string does, and what is drawn is refused.
        if (spans.len == 0) return g.pattern(ast);
        const places = try g.variable("places");
        const ends = try g.variable("ends");
        var push: Text = .empty;
        for (ways.classes, ways.next) |class, next| {
            const leads = try g.a.alloc(bool, ways.next.len);
            @memset(leads, false);
            for (next) |to| leads[to] = true;
            try push.print(g.a, " (push-back {s} (kwspec:gen:make-place :members {s} :next {s}))", .{ places, try g.literal(try g.membersOf(class)), try g.flags(leads) });
        }
        // Those that the longest string needs.
        for (ways.ends[0..@min(ways.ends.len, spans[spans.len - 1].greatest + 1)]) |row| try push.print(g.a, " (push-back {s} {s})", .{ ends, try g.flags(row) });
        const draws = try g.a.alloc([]const u8, spans.len);
        for (spans, draws) |span, *draw| draw.* = try g.a.print("(kwspec:gen:matching! r {d} {d} {s} {s} {d})", .{ span.least, span.greatest, places, ends, ways.turn });
        return g.a.print("(let (({s} (list kwspec:gen:place) nil) ({s} (list string) nil)){s} {s})", .{ places, ends, push.items, try g.choice(draws) });
    }

    const more_lengths = 64;

    /// A literal with a 1 for each true one of `all`, and a 0 for the others.
    fn flags(g: *Generators, all: []const bool) Error![]const u8 {
        const text = try g.a.alloc(u8, all.len);
        for (all, text) |flag, *byte| byte.* = if (flag) '1' else '0';
        return g.literal(text);
    }

    /// The bytes of `class`: the printable ones, where it has some, as a
    /// report shows them, and they are UTF-8.
    fn membersOf(g: *Generators, class: Regex.Class) Error![]const u8 {
        var members: Text = .empty;
        for (0x20..0x7f) |byte| if (Regex.classHas(class, @intCast(byte))) try members.append(g.a, @intCast(byte));
        if (members.items.len == 0) for (0..256) |byte| {
            if (Regex.classHas(class, @intCast(byte))) try members.append(g.a, @intCast(byte));
        };
        return members.items;
    }

    /// An expression whose value is a random string that matches `ast`,
    /// whose every `*` or `+` repeats at most 4 times.
    fn pattern(g: *Generators, ast: *const Regex.Node) Error![]const u8 {
        switch (ast.*) {
            .empty => return "\"\"",
            .class => |class| {
                const members = try g.membersOf(class);
                if (members.len < 2) return g.literal(members);
                return g.a.print("(kwspec:gen:repeated (kwspec:gen:byte! r {s}) 1)", .{try g.literal(members)});
            },
            .concat => |parts| {
                // One after the other, as each draws.
                const out = try g.variable("out");
                var body: Text = .empty;
                for (parts) |part| try body.print(g.a, " (setf {0s} (concat {0s} {1s}))", .{ out, try g.pattern(part) });
                return g.a.print("(let (({0s} string \"\")){1s} {0s})", .{ out, body.items });
            },
            .alt => |branches| {
                const draws = try g.a.alloc([]const u8, branches.len);
                for (branches, draws) |branch, *draw| draw.* = try g.pattern(branch);
                return g.choice(draws);
            },
            .repeat => |r| {
                const out = try g.variable("out");
                const left = try g.variable("left");
                return g.a.print(
                    "(let (({0s} string \"\") ({1s} u64 (kwspec:gen:between! r {2d} {3d}))) (while (> {1s} 0) (setf {0s} (concat {0s} {4s})) (setf {1s} (-| u64 {1s} 1))) {0s})",
                    .{ out, left, @as(u64, if (r.optional) 0 else 1), @as(u64, if (r.many) 4 else 1), try g.pattern(r.node) },
                );
            },
        }
    }

    /// An expression whose value is that of one of `draws`, at random.
    fn choice(g: *Generators, draws: []const []const u8) Error![]const u8 {
        if (draws.len == 1) return draws[0];
        const which = try g.variable("which");
        var clauses: Text = .empty;
        for (draws, 0..) |draw, i| {
            if (i + 1 < draws.len)
                try clauses.print(g.a, " ((= {s} {d}) {s})", .{ which, i, draw })
            else
                try clauses.print(g.a, " (#t {s})", .{draw});
        }
        return g.a.print("(let (({s} u64 (kwspec:gen:between! r 0 {d}))) (cond{s}))", .{ which, draws.len - 1, clauses.items });
    }

    fn variable(g: *Generators, name: []const u8) Error![]const u8 {
        g.next += 1;
        return g.a.print("{s}-{d}", .{ name, g.next });
    }

    // -- Types made of parts ----------------------------------------------

    fn structure(g: *Generators, t: *EnvType) Error![]const u8 {
        const s = t.@"struct";
        if (s.host != null) return g.refuse(t, "a struct the host defines");
        const functions = &g.module.function_table;
        var make: Text = .empty;
        if (s.instance) |instance| {
            // The constructor of an instantiation is given its types.
            try make.print(g.a, "{s} [", .{functions.get(instance.template.constructor)});
            for (instance.args, 0..) |arg, i| try make.print(g.a, "{s}{s}", .{ if (i == 0) "" else " ", try g.typeText(arg) });
            try make.append(g.a, ']');
        } else for (g.checker.root.functions.items) |object| {
            // `make-NAME`, or `NAME:make` of a version of a Zettel schema,
            // which is a struct: a call of either is a `t` of its slots.
            if (object.* != .function) continue;
            const made = (object.function.slot_call orelse continue).literal orelse continue;
            if (!Env.sameType(made, t)) continue;
            try make.appendSlice(g.a, functions.get(object.function.name));
            break;
        } else return g.refuse(t, "a struct without a constructor");
        var bindings: Text = .empty;
        var slots: Text = .empty;
        for (s.slots.items, 0..) |slot, i| {
            // The name and the version of a schema have one value each.
            if (dfl.Typecheck.Checker.isConstWireSlot(&g.module.symbol_table, s.slots.items, slot)) continue;
            const name = Resolver.lastComponent(g.module.symbol_table.get(slot.slot_name));
            const generator = g.of(slot.slot_type, null) catch |err| {
                if (err == error.Refused) g.why = try g.a.print("in the slot `{s}` of {s}, {s}", .{ name, try g.env().typeText(t), g.why });
                return err;
            };
            try bindings.print(g.a, " (s{0d} {1s} ({2s} r (kwspec:gen:slot w {0d})))", .{ i, try g.typeText(slot.slot_type), generator });
            try slots.print(g.a, " :{s} s{d}", .{ name, i });
        }
        return g.a.print("(let ({s}) ({s}{s}))", .{ bindings.items, make.items, slots.items });
    }

    fn optional(g: *Generators, t: *EnvType, parts: []const *EnvType) Error![]const u8 {
        if (parts.len != 2) return g.refuse(t, "an `or` of more than a type and nil");
        const first_nil = isNil(parts[0]);
        if (first_nil == isNil(parts[1])) return g.refuse(t, "an `or` of more than a type and nil");
        const part = parts[@intFromBool(first_nil)];
        return g.a.print("(if (kwspec:gen:absent! r w) nil (let ((x {s} ({s} r (kwspec:gen:present w)))) x))", .{ try g.typeText(part), try g.of(part, null) });
    }

    fn isNil(t: *const EnvType) bool {
        return t.* == .primitive and t.primitive.kind == .nil;
    }

    fn list(g: *Generators, t: *EnvType) Error![]const u8 {
        const apply = t.apply;
        if (apply.constructor.* != .type_constructor) return g.refuse(t, "of no kind that has values to generate");
        switch (apply.constructor.type_constructor.kind) {
            .list => {},
            .alist => return g.refuse(t, "an association map"),
            .pair => return g.refuse(t, "a pair"),
        }
        return g.a.print(
            \\(let ((out {s} nil) (wanted u64 (kwspec:gen:length! r w)))
            \\  (while (< (length out) wanted) (let ((x {s} ({s} r (kwspec:gen:element w (length out))))) (push-back out x)))
            \\  out)
        , .{ try g.typeText(t), try g.typeText(apply.args.items[0]), try g.of(apply.args.items[0], null) });
    }

    // -- Types as text ----------------------------------------------------

    /// What a generator's docstring calls `t`.
    fn shown(g: *Generators, t: *const EnvType) Error![]const u8 {
        const quoted = try g.literal(try g.env().typeText(t));
        return quoted[1 .. quoted.len - 1];
    }

    /// `t` as DFL writes it, with the names the merged program has: what
    /// `Environment.typeText` writes, for the types `layers` and `bodyOf`
    /// take.
    fn typeText(g: *Generators, t: *const EnvType) Error![]const u8 {
        const symbols = &g.module.symbol_table;
        switch (t.*) {
            .trait => |tr| if (tr.instance) |instance| {
                var out: Text = .empty;
                try out.print(g.a, "({s}", .{symbols.get(instance.template.name)});
                const subject = instance.template.node.subject_index;
                for (0..instance.values.len + 1) |i| {
                    try out.append(g.a, ' ');
                    if (i == subject) {
                        try out.appendSlice(g.a, try g.typeText(tr.arg_type));
                        continue;
                    }
                    switch (instance.values[if (i < subject) i else i - 1].value.*) {
                        .anyint, .anyfloat => |text| try out.appendSlice(g.a, text),
                        .string => |text| try out.appendSlice(g.a, try g.literal(text)),
                        .boolean => |b| try out.appendSlice(g.a, if (b) "#t" else "#f"),
                        else => return error.GeneratedCodeUnreadable,
                    }
                }
                try out.append(g.a, ')');
                return out.items;
            },
            .@"struct" => |s| if (s.instance) |instance| return g.applied(symbols.get(instance.template.name), instance.args),
            .apply => |a| return g.applied(try g.typeText(a.constructor), a.args.items),
            .intersection => |i| return g.applied(if (i.opaque_type) "opaque" else "and", i.parts.items),
            .type_union => |u| return g.applied("or", u.parts.items),
            .complement => |c| return g.applied("not", &.{c.inner}),
            else => {},
        }
        return symbols.get(Env.typeName(t) orelse return g.refuse(t, "of no kind that has values to generate"));
    }

    fn applied(g: *Generators, head: []const u8, args: []const *EnvType) Error![]const u8 {
        var out: Text = .empty;
        try out.print(g.a, "({s}", .{head});
        for (args) |arg| try out.print(g.a, " {s}", .{try g.typeText(arg)});
        try out.append(g.a, ')');
        return out.items;
    }
};
