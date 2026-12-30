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

//! The generators and the shrinkers of the specs' arguments (KWSPEC design
//! §7.1, §7.3): a function of each for each type an argument, a slot or an
//! element has, made in stage 2 from what the checker knows of the type, of
//! the functions of src/kwspec/gen.dfl. The rules are those of DFL's own
//! property tests (dataflow-lisp's src/generators.zig); the values are made as
//! the harness runs.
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
//! them. A struct, a list, an `(or T nil)` and a union are made of their
//! parts' generators; a refinement of one draws from the generator of what it
//! refines.
//!
//! A shrinker gives the values one step smaller than one of T:
//!
//!   (defun SUITE%shrinker-K ((given T) (scalars bool)) :returns (list T)
//!     (let ((out (list T) nil) (v B given))
//!       (foreach SMALLER (let ((x B it)) (typecase x (T (push-back out x)) (nil))))
//!       out))
//!
//! with the same `typecase`s, so that it gives no value that is not a T
//! either. SCALARS says which: the numbers, bools, enums and strings in it
//! moved toward the first candidates of their types, or, without it, what
//! has fewer parts. Each is smaller by an order without an endless descent:
//! a list by its length, nil before all else, a number by its distance from
//! 0, an enum's member and a bool by their place among the candidates, a
//! union by its variant's place and then its payload (`smallerVariants`), a
//! string by its length and then whether it is a candidate.
//!
//! A live argument (`form.Live`) has neither: `kwspec:main:live` has its value
//! made, before any other argument of the case is, and nothing makes it smaller.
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
pub const needed = [_][]const u8{ "kwspec", "kwspec:gen", "kwspec:host", "std:random" };
/// The externs it calls.
/// What there are generators for, in the words of a refusal.
pub const generated = "integers, floats, bools, strings, enums, structs, unions, lists, and each of these or nil";

pub const externs = [_][]const u8{ "std:random:make", "kwspec:host:round-p" };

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
        break :no_arguments try a.print("(kwspec:main:run-once c #'{0s}%config #'{0s}%run)", .{name});
    };
    return definition(a, module, home, try a.print(
        \\(defun {s} ((c kwspec:main:case)) :returns kwspec:main:ending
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
    /// The functions that no one has emitted yet.
    new: std.ArrayList(Parser.FunctionDefinitionNode) = .empty,
    /// Of an `error.Refused`: what of the type is generated by nothing.
    why: []const u8 = "",
    /// The number the next function's name ends in.
    named: usize = 0,
    /// The number the next variable of a function ends in.
    next: usize = 0,
    /// What `fits` said.
    fitting: std.ArrayList(Fitting) = .empty,

    const Made = struct { type: *EnvType, within: ?IntervalSet, name: []const u8, shrinkers: std.ArrayList(Shrinker) = .empty };
    /// The shrinker of a type for its values inside one of each of `inside`.
    const Shrinker = struct { inside: []const *EnvType, name: []const u8 };
    const Fitting = struct { type: *EnvType, depth: u3, how: Certainty, fits: bool };
    const Text = std.ArrayList(u8);
    pub const Error = anyerror;

    /// The function `payload.case` names for the spec `payload`, whose
    /// arguments are the parameters `args` after the first. Each argument
    /// for which there is no generator is told to `refused`.
    pub fn case(g: *Generators, payload: *const form.Payload, args: []const Env.FnArg, within: []const ?IntervalSet, refused: anytype) Error!?Parser.FunctionDefinitionNode {
        const spec = g.module.function_table.get(payload.function.function_definition.name);
        var bindings: Text = .empty;
        // Those of the live ones, which are before the others.
        var lives: Text = .empty;
        var params: Text = .empty;
        var names: Text = .empty;
        var inputs: []const u8 = "c";
        var whole = true;
        for (payload.what.spec.args, args, within, 0..) |arg, param, set, i| {
            if (arg.live) |live| {
                try lives.print(g.a, " (a{d} string (kwspec:main:live c \"{s}\" \"{s}\" #'{s}))", .{ i, arg.name, live.gen, g.module.function_table.get(live.function.function_definition.name) });
                try params.print(g.a, " (a{d} string)", .{i});
                try names.print(g.a, " a{d}", .{i});
                inputs = try g.a.print("(kwspec:main:with-live {s} \"{s}\")", .{ inputs, arg.name });
                continue;
            }
            const generator = g.of(param.arg_type, set) catch |err| switch (err) {
                error.Refused => {
                    try refused.argument(arg, g.why);
                    whole = false;
                    continue;
                },
                else => |e| return e,
            };
            const start = try g.startOf(param.arg_type, try g.a.print("(kwspec:main:argument c {d})", .{i}));
            try bindings.print(g.a, " (a{d} {s} ({s} r {s}))", .{ i, try g.typeText(param.arg_type), generator, start });
            try params.print(g.a, " (a{d} {s})", .{ i, try g.typeText(param.arg_type) });
            try names.print(g.a, " a{d}", .{i});
            inputs = try g.a.print("(kwspec:main:with-input {s} \"{s}\" (format \"~S\" a{d}))", .{ inputs, arg.name, i });
        }
        if (!whole) return null;
        const run = try g.freeName(spec, "run");
        try g.new.append(g.a, try definition(g.a, g.module, g.home, try g.a.print(
            \\(defun {0s} ((c kwspec:main:case){1s}) :returns (or kwspec:host:outcome nil)
            \\  "Runs a case of {2s} with these inputs: generated by kwspec."
            \\  (kwspec:main:run-case {3s}
            \\    $(() ({4s}%config{5s}))
            \\    $(((ex kwspec:executor)) ({4s}%run ex{5s}))))
        , .{ run, params.items, payload.name, inputs, spec, names.items }), g.loc));
        // What has parts loses them before a number or a string is changed.
        var round: Text = .empty;
        for ([_]bool{ false, true }) |scalars| for (payload.what.spec.args, args, within, 0..) |arg, param, set, i| {
            if (arg.live != null) continue;
            if (!scalars and !try g.hasParts(param.arg_type)) continue;
            var others: Text = .empty;
            for (0..args.len) |j| if (j == i) try others.appendSlice(g.a, " x") else try others.print(g.a, " a{d}", .{j});
            try round.print(g.a, " (setf a{0d} (kwspec:main:shrunk [{1s}] s a{0d} {2s} #'{3s} $(((x {1s})) ({4s} c{5s}))))", .{
                i, try g.typeText(param.arg_type), if (scalars) "#t" else "#f", try g.shrinkerOf(param.arg_type, set, &.{}), run, others.items,
            });
        };
        const none_live = lives.items.len == 0;
        const none_generated = bindings.items.len == 0;
        return try definition(g.a, g.module, g.home, try g.a.print(
            \\(defun {0s} ((c kwspec:main:case)) :returns kwspec:main:ending
            \\  "Generates the inputs of a case of {1s}, and runs it: generated by kwspec."
            \\  (let ({7s})
            \\    (catch (let ({8s}{2s}
            \\                 (got (or kwspec:host:outcome nil) ({3s} c{4s}))
            \\                 (s kwspec:host:search (kwspec:main:begin {5s} got)))
            \\             (while (kwspec:host:round-p s){6s})
            \\             (kwspec:main:end {5s} s got $(() ({3s} c{4s}))))
            \\      {9s}{10s})))
        , .{
            payload.case,                                                                      payload.name,
            bindings.items,                                                                    run,
            names.items,                                                                       inputs,
            round.items,                                                                       if (none_generated) "" else "(r std:random:rng (std:random:make (kwspec:main:case-seed c)))",
            lives.items,                                                                       if (none_generated) "" else "(:no-candidate (kwspec:main:ungenerated c))",
            if (none_live) "" else "(:no-live-value (kwspec:main:no-environment))",
        }), g.loc);
    }

    /// Where the generator of `t`, an argument, starts, which is `at` for one
    /// that can hold no union.
    pub fn startOf(g: *Generators, t: *EnvType, at: []const u8) Error![]const u8 {
        return if (try g.mayHold(t, .any_union)) try g.a.print("(kwspec:gen:trial {s})", .{at}) else at;
    }

    /// The name of the generator of `t`, made when there is none yet; of its
    /// numbers in `within` alone, when that is given.
    pub fn of(g: *Generators, t: *EnvType, within: ?IntervalSet) Error![]const u8 {
        if (g.madeOf(t, within)) |made| return made.name;
        const name = try g.freeName(g.prefix, "generator");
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

    fn madeOf(g: *Generators, t: *const EnvType, within: ?IntervalSet) ?*Made {
        for (g.made.items) |*made| {
            if (!Env.sameType(made.type, t) or (made.within == null) != (within == null)) continue;
            if (within == null or within.?.eql(made.within.?)) return made;
        }
        return null;
    }

    /// A name `OF%WHAT-N` which no function of the program has.
    fn freeName(g: *Generators, of_what: []const u8, what: []const u8) Error![]const u8 {
        while (true) {
            const name = try g.a.print("{s}%{s}-{d}", .{ of_what, what, g.named });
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
            .@"struct", .apply, .type_union, .@"union" => {},
            .union_variant => return g.refuse(base, "one variant of a union"),
            .function => return g.refuse(base, "a function's type"),
            else => return g.refuse(base, "of no kind that has values to generate"),
        }
        // A refinement of a type made of parts: values of that type, until
        // one satisfies it.
        if (tests.items.len > 0) {
            const draw = try g.a.print("({s} r (kwspec:gen:again w tries))", .{try g.of(base, null)});
            const unsure = if (try g.mayHold(base, .any_union)) try g.whereUnsure(t) else null;
            const attempts = if (unsure) |there| try g.a.print("(kwspec:gen:attempts-at w {s})", .{there}) else every_attempt;
            return g.leafWithin(t, base, tests.items, null, "", draw, attempts);
        }
        return switch (base.*) {
            .@"struct" => g.structure(base),
            .type_union => |u| g.optional(base, u.parts.items),
            .@"union" => g.anyVariant(base),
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
        return g.leafWithin(t, base, tests, guard, push, draw, every_attempt);
    }
    const every_attempt = "kwspec:gen:attempts";

    /// `leaf`, which draws no more than `attempts` random ones.
    fn leafWithin(g: *Generators, t: *EnvType, base: *EnvType, tests: []const []const u8, guard: ?[]const u8, push: []const u8, draw: []const u8, attempts: []const u8) Error![]const u8 {
        return g.a.print(
            \\(let ((candidates (list {0s}) nil) (pool (list {0s}) nil) (found (list {0s}) nil) (tries u64 0))
            \\  {1s}
            \\  (foreach candidates (let ((x {0s} it)) (declare (ignorable x)) {2s}))
            \\  (unless (kwspec:gen:walks-p w (length pool))
            \\    (while (and (= (length found) 0) (< tries {7s}))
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
            attempts,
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

    /// The integers a generator and a shrinker of `t` give: in `ranges`, as
    /// far as the checker can tell, and with `x` such that `guard`.
    fn integers(g: *Generators, t: *EnvType, int: Int, within: ?IntervalSet) Error!struct { ranges: []const Range, guard: ?[]const u8 } {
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
        if (within == null or try accepted.subsetOf(g.a, within.?)) return .{ .ranges = ranges.items, .guard = null };
        // Where nothing is accepted, what is drawn is refused.
        const all: []const Range = if (ranges.items.len == 0) &.{range} else ranges.items;
        const parts = try g.a.alloc([]const u8, all.len);
        for (all, parts) |r, *part| part.* = try g.a.print("(and (>= x {d}) (<= x {d}))", .{ r.lo, r.hi });
        return .{ .ranges = ranges.items, .guard = try g.joined("or", parts) };
    }

    fn integer(g: *Generators, t: *EnvType, base: *EnvType, int: Int, tests: []const []const u8, within: ?IntervalSet) Error![]const u8 {
        const taken = try g.integers(t, int, within);
        // The ends of each interval, what is around 0, and the middles.
        var candidates: std.ArrayList(i129) = .empty;
        for (taken.ranges) |r| for ([_]i129{ r.lo, r.hi }) |end| try addOnce(g.a, &candidates, end);
        for ([_]i129{ 0, 1, -1 }) |n| {
            for (taken.ranges) |r| if (r.lo <= n and n <= r.hi) try addOnce(g.a, &candidates, n);
        }
        for (taken.ranges) |r| try addOnce(g.a, &candidates, r.lo + @divTrunc(r.hi - r.lo, 2));

        var push: Text = .empty;
        for (candidates.items) |n| try push.print(g.a, "(push-back candidates {d}) ", .{n});
        const ranges: []const Range = if (taken.ranges.len == 0) &.{.{ .lo = int.min(), .hi = int.max() }} else taken.ranges;
        const draws = try g.a.alloc([]const u8, ranges.len);
        for (ranges, draws) |r, *draw| {
            draw.* = try g.a.print("(wrap {s} (kwspec:gen:offset! r {d} {d}))", .{ try g.typeText(base), inTwos(r.lo), @as(u128, @intCast(r.hi - r.lo)) });
        }
        return g.leaf(t, base, tests, taken.guard, push.items, try g.choice(draws));
    }

    /// `n` in the two's complement of 128 bits.
    fn inTwos(n: i129) u128 {
        return @truncate(@as(u129, @bitCast(n)));
    }

    const Range = struct {
        lo: i129,
        hi: i129,

        /// The one of it nearest to 0.
        fn least(r: Range) i129 {
            return std.math.clamp(0, r.lo, r.hi);
        }
    };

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

    /// The floats a generator and a shrinker of `t` give: in `set`, as far as
    /// the checker can tell, and with `x` such that `guard`.
    fn floats(g: *Generators, t: *EnvType, within: ?IntervalSet) Error!struct { set: IntervalSet, guard: ?[]const u8 } {
        const accepted = try g.numbers(t);
        const w = within orelse return .{ .set = accepted, .guard = null };
        const set = try accepted.intersect(g.a, w);
        if (try accepted.subsetOf(g.a, w)) return .{ .set = set, .guard = null };
        const parts = try g.a.alloc([]const u8, set.intervals.len);
        for (set.intervals, parts) |interval, *part| part.* = try g.isWithin("x", interval);
        return .{ .set = set, .guard = try g.joined("or", parts) };
    }

    /// The test whether the float `name` is in `interval`.
    fn isWithin(g: *Generators, name: []const u8, interval: IntervalSet.Interval) Error![]const u8 {
        var ends: std.ArrayList([]const u8) = .empty;
        if (!interval.lo.value.isInf()) try ends.append(g.a, try g.a.print("({s} {s} {s})", .{ if (interval.lo.inclusive) ">=" else ">", name, try g.floatText(f64, interval.lo.value.toF64()) }));
        if (!interval.hi.value.isInf()) try ends.append(g.a, try g.a.print("({s} {s} {s})", .{ if (interval.hi.inclusive) "<=" else "<", name, try g.floatText(f64, interval.hi.value.toF64()) }));
        return g.joined("and", ends.items);
    }

    fn floating(g: *Generators, t: *EnvType, base: *EnvType, float: dfl.Builtins.PrimitiveType.Float, tests: []const []const u8, within: ?IntervalSet) Error![]const u8 {
        const taken = try g.floats(t, within);
        const set = taken.set;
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
        return g.leaf(t, base, tests, taken.guard, push.items, try g.choice(draws.items));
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

    /// What the traits of `t` say of a string.
    fn modelOf(g: *Generators, t: *EnvType) Error!StringModel {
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
        return g.combined(.{ .all = models.items });
    }

    /// The candidates for a string of `model`, each once.
    fn stringPool(g: *Generators, model: StringModel) Error![]const []const u8 {
        var pool: std.ArrayList([]const u8) = .empty;
        try g.matching(model, null, &pool);
        try dfl.StringModel.boundaryCandidates(g.a, model, &pool);
        try pool.appendSlice(g.a, &.{ "", "a", " " });
        var out: std.ArrayList([]const u8) = .empty;
        for (pool.items) |candidate| {
            for (out.items) |other| {
                if (std.mem.eql(u8, other, candidate)) break;
            } else try out.append(g.a, candidate);
        }
        return out.items;
    }

    fn string(g: *Generators, t: *EnvType, base: *EnvType, tests: []const []const u8) Error![]const u8 {
        const model = try g.modelOf(t);
        var push: Text = .empty;
        for (try g.stringPool(model)) |candidate| try push.print(g.a, "(push-back candidates {s}) ", .{try g.candidateText(candidate)});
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

    /// The start of a call that makes a `t`, a struct: `NAME` or `NAME [T]`.
    fn maker(g: *Generators, t: *EnvType) Error![]const u8 {
        const s = t.@"struct";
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
        return make.items;
    }

    /// The name of the slot, null for one whose value the type gives: the
    /// name and the version of a schema.
    fn slotName(g: *Generators, slots: anytype, slot: anytype) ?[]const u8 {
        if (dfl.Typecheck.Checker.isConstWireSlot(&g.module.symbol_table, slots, slot)) return null;
        return Resolver.lastComponent(g.module.symbol_table.get(slot.slot_name));
    }

    fn structure(g: *Generators, t: *EnvType) Error![]const u8 {
        const s = t.@"struct";
        if (s.host != null) return g.refuse(t, "a struct the host defines");
        const make = try g.maker(t);
        var bindings: Text = .empty;
        var slots: Text = .empty;
        for (s.slots.items, 0..) |slot, i| {
            const name = g.slotName(s.slots.items, slot) orelse continue;
            const generator = g.of(slot.slot_type, null) catch |err| {
                if (err == error.Refused) g.why = try g.a.print("in the slot `{s}` of {s}, {s}", .{ name, try g.env().typeText(t), g.why });
                return err;
            };
            try bindings.print(g.a, " (s{0d} {1s} ({2s} r (kwspec:gen:slot w {0d})))", .{ i, try g.typeText(slot.slot_type), generator });
            try slots.print(g.a, " :{s} s{d}", .{ name, i });
        }
        return g.a.print("(let ({s}) ({s}{s}))", .{ bindings.items, make, slots.items });
    }

    fn optional(g: *Generators, t: *EnvType, parts: []const *EnvType) Error![]const u8 {
        if (parts.len != 2) return g.refuse(t, "an `or` of more than a type and nil");
        const first_nil = isNil(parts[0]);
        if (first_nil == isNil(parts[1])) return g.refuse(t, "an `or` of more than a type and nil");
        const part = parts[@intFromBool(first_nil)];
        const generator = try g.of(part, null);
        const absent = if (try g.whereRoom(part, 0)) |there| try g.a.print("(or (not (kwspec:gen:room-p w {s})) (kwspec:gen:absent! r w))", .{there}) else "(kwspec:gen:absent! r w)";
        const of_part = try g.typeText(part);
        const unsure = try g.whereUnsure(part) orelse
            return g.a.print("(if {s} nil (let ((x {s} ({s} r (kwspec:gen:present w)))) x))", .{ absent, of_part, generator });
        return g.a.print(
            \\(let ((out (or {1s} nil) nil))
            \\  (unless {0s}
            \\    (let ((tried bool (kwspec:gen:unsure-p w {2s})) (here kwspec:gen:walk (kwspec:gen:present w)))
            \\      (catch (let ((x {1s} ({3s} r (if tried (kwspec:gen:trial here) here)))) (setf out x))
            \\        (:no-candidate (unless tried (raise :no-candidate))))))
            \\  (let ((v (or {1s} nil) out)) (typecase v (nil nil) ((let ((x {1s} v)) x)))))
        , .{ absent, of_part, unsure, generator });
    }

    /// The depths `deeper` lists below which `part` may have a value, as
    /// `kwspec:gen:flag-p` takes them; null when it is all of them.
    fn whereRoom(g: *Generators, part: *EnvType, deeper: u3) Error!?[]const u8 {
        // The last lists have no elements.
        var there: [depths]bool = @splat(true);
        for (there[0 .. depths - deeper], deeper..) |*flag, depth| flag.* = try g.fits(part, @intCast(depth), .possible);
        return if (std.mem.allEqual(bool, &there, true)) null else try g.flags(&there);
    }

    /// The depths at which `t` may have a value or none; null when there is
    /// no such.
    fn whereUnsure(g: *Generators, t: *EnvType) Error!?[]const u8 {
        var there: [depths]bool = undefined;
        for (&there, 0..) |*flag, depth| flag.* = try g.isUnsure(t, @intCast(depth));
        return if (std.mem.allEqual(bool, &there, false)) null else try g.flags(&there);
    }

    fn isUnsure(g: *Generators, t: *EnvType, depth: u3) Error!bool {
        return try g.fits(t, depth, .possible) and !try g.fits(t, depth, .sure);
    }

    /// A value of a variant of the union `t`, each equally likely of those
    /// that may have one where it is. When the one drawn turns out to have
    /// none, another is drawn of the rest; when all have none, any is, and
    /// its generator says so. So does that of a variant that has none
    /// anywhere, which is among them everywhere.
    fn anyVariant(g: *Generators, t: *EnvType) Error![]const u8 {
        const variants = t.@"union".variants.items;
        const generators = try g.a.alloc([]const u8, variants.len);
        var possible: std.ArrayList(bool) = .empty;
        var unsure: std.ArrayList(bool) = .empty;
        for (variants, generators) |variant, *generator| {
            if (!isNil(variant.payload)) generator.* = g.of(variant.payload, null) catch |err| {
                if (err == error.Refused) g.why = try g.a.print("in the variant `{s}` of {s}, {s}", .{ Resolver.lastComponent(g.module.symbol_table.get(variant.tag)), try g.env().typeText(t), g.why });
                return err;
            };
            const nowhere = try g.deepest(variant.payload, .possible) == null;
            for (0..depths) |at| {
                const depth: u3 = @intCast(at);
                try possible.append(g.a, nowhere or try g.fits(variant.payload, depth, .possible));
                try unsure.append(g.a, try g.isUnsure(variant.payload, depth));
            }
        }
        const is_sure = std.mem.allEqual(bool, unsure.items, false);
        var clauses: Text = .empty;
        for (variants, generators, 0..) |variant, generator, i| {
            const make = g.module.symbol_table.get(variant.name);
            if (isNil(variant.payload)) {
                try clauses.print(g.a, " ((= which {d}) ({s} nil))", .{ i, make });
                continue;
            }
            try clauses.print(g.a, " ((= which {d}) (let ((x {s} ({s} r {s}))) ({s} x)))", .{ i, try g.typeText(variant.payload), generator, if (is_sure) "w" else "here", make });
        }
        // Nothing reaches the last clause. It says that a generator may raise,
        // which the `catch` around it is to handle, also where no payload's does.
        const value = try g.a.print("(cond{s} (#t (raise :no-candidate)))", .{clauses.items});
        const all = try g.flags(possible.items);
        if (is_sure) return g.a.print("(let ((which u64 (kwspec:gen:variant! r w {s}))) {s})", .{ all, value });
        return g.a.print(
            \\(let ((out (list {0s}) nil) (left string {1s}))
            \\  (while (= (length out) 0)
            \\    (let ((which u64 (kwspec:gen:variant! r w left))
            \\          (tried bool (and (kwspec:gen:variant-p w which left) (kwspec:gen:variant-p w which {2s})))
            \\          (here kwspec:gen:walk (if tried (kwspec:gen:trial w) w)))
            \\      (catch (let ((made {0s} {3s})) (push-back out made))
            \\        (:no-candidate (if tried (setf left (kwspec:gen:without-variant which left)) (raise :no-candidate))))))
            \\  (kwspec:gen:at 0 out))
        , .{ try g.typeText(t), all, try g.flags(unsure.items), value });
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
        const item = apply.args.items[0];
        const generator = try g.of(item, null);
        const wanted = if (try g.whereRoom(item, 1)) |there| try g.a.print("(if (kwspec:gen:room-p w {s}) (kwspec:gen:length! r w) 0)", .{there}) else "(kwspec:gen:length! r w)";
        const of_item = try g.typeText(item);
        const unsure = try g.whereUnsure(item) orelse return g.a.print(
            \\(let ((out {s} nil) (wanted u64 {s}))
            \\  (while (< (length out) wanted)
            \\    (let ((x {s} ({s} r (kwspec:gen:element w (length out))))) (push-back out x)))
            \\  out)
        , .{ try g.typeText(t), wanted, of_item, generator });
        // It ends before an element that turns out to have no value.
        return g.a.print(
            \\(let ((out {s} nil) (wanted u64 {s}))
            \\  (while (< (length out) wanted)
            \\    (let ((here kwspec:gen:walk (kwspec:gen:element w (length out))) (tried bool (kwspec:gen:unsure-p here {s})))
            \\      (catch (let ((x {s} ({s} r (if tried (kwspec:gen:trial here) here)))) (push-back out x))
            \\        (:no-candidate (if tried (setf wanted 0) (raise :no-candidate))))))
            \\  out)
        , .{ try g.typeText(t), wanted, unsure, of_item, generator });
    }

    // -- Where a value has room -------------------------------------------

    /// How many depths there are, a depth being the number of lists that a
    /// value is in: at the last every list is empty (`kwspec:gen:length!`).
    const depths = 5;

    /// How certain it is that a type has a value at a depth, as far as the
    /// checker can tell. A list which may have no elements has one anywhere,
    /// and so has an `(or T nil)`.
    const Certainty = enum {
        /// Its generator finds one. A test of more than a length is taken for
        /// one that wants an element, when what it is of may have a list, and
        /// one of a union for one that may want any variant.
        sure,
        /// As `sure`, but a test of a union takes some variant that has a
        /// value there.
        likely,
        /// No length that a type states is more than a list has there: what a
        /// test wants is left open.
        possible,
    };

    /// The last depth at which `t` has a value, if any.
    fn deepest(g: *Generators, t: *EnvType, how: Certainty) Error!?u3 {
        var depth: u3 = depths;
        while (depth > 0) {
            depth -= 1;
            if (try g.fits(t, depth, how)) return depth;
        }
        return null;
    }

    /// Whether `t` has a value at `depth`.
    fn fits(g: *Generators, t: *EnvType, depth: u3, how: Certainty) Error!bool {
        for (g.fitting.items) |one| if (one.depth == depth and one.how == how and Env.sameType(one.type, t)) return one.fits;
        const at = g.fitting.items.len;
        // False meanwhile: only a type that no host can hold asks for itself.
        try g.fitting.append(g.a, .{ .type = t, .depth = depth, .how = how, .fits = false });
        const out = try g.hasRoom(t, depth, how);
        g.fitting.items[at].fits = out;
        return out;
    }

    fn hasRoom(g: *Generators, t: *EnvType, depth: u3, how: Certainty) Error!bool {
        var tests: std.ArrayList([]const u8) = .empty;
        // One is refused where it is made, if not yet.
        const base = g.layers(t, &tests) catch |err| return if (err == error.Refused) true else err;
        if (Env.isStringType(base)) return true;
        const refined = tests.items.len > 0;
        const most = @as(u8, 8) >> depth;
        if (base.* == .apply) {
            const least = if (refined) try g.fewest(t, how) else 0;
            return least == 0 or (least <= most and try g.fits(base.apply.args.items[0], depth + 1, how));
        }
        if (refined and how != .possible and most == 0 and try g.mayHold(base, .list)) return false;
        switch (base.*) {
            .@"struct" => |s| for (s.slots.items) |slot| {
                if (g.slotName(s.slots.items, slot) != null and !try g.fits(slot.slot_type, depth, how)) return false;
            },
            .@"union" => |u| {
                // Only `likely`, as a variant may hold a `t`. One that has no
                // value anywhere is not wanted.
                if (refined and how == .sure) for (u.variants.items) |variant| {
                    if (!try g.fits(variant.payload, depth, .likely) and try g.deepest(variant.payload, .likely) != null) return false;
                };
                return for (u.variants.items) |variant| {
                    if (try g.fits(variant.payload, depth, how)) break true;
                } else false;
            },
            // A test may want the other than nil.
            .type_union => |u| if (refined and how != .possible) for (u.parts.items) |part| {
                if (!try g.fits(part, depth, how)) return false;
            },
            else => {},
        }
        return true;
    }

    /// The fewest elements that a list of the type `t` may have.
    fn fewest(g: *Generators, t: *EnvType, how: Certainty) Error!i129 {
        const model = try g.modelOf(t);
        const exact = try g.lengthsOf(model);
        const set = exact orelse if (model == .all and model.all[0] == .length) model.all[0].length else (try g.lengthsOf(.always)).?;
        const wanted = @intFromBool(exact == null and how != .possible);
        for (set.intervals) |interval| {
            const least = @max(wanted, wholeAt(interval.lo, true) orelse 0);
            if (least <= wholeAt(interval.hi, false) orelse least) return least;
        }
        return std.math.maxInt(i129);
    }

    /// What `mayHold` looks for: a union, a list, or one type.
    const Held = union(enum) { any_union, list, one: *const EnvType };

    /// Whether a value of `t` may be `what`, or hold it.
    fn mayHold(g: *Generators, t: *EnvType, what: Held) Error!bool {
        var seen: std.ArrayList(*const EnvType) = .empty;
        return g.holds(t, what, &seen);
    }

    /// `mayHold`, but for the types `seen`, which were looked into.
    fn holds(g: *Generators, t: *EnvType, what: Held, seen: *std.ArrayList(*const EnvType)) Error!bool {
        var tests: std.ArrayList([]const u8) = .empty;
        // One is refused where it is made, if not yet.
        const base = g.layers(t, &tests) catch |err| return if (err == error.Refused) false else err;
        if (Env.isStringType(base)) return false;
        if (switch (what) {
            .any_union => base.* == .@"union",
            .list => base.* == .apply,
            .one => |one| Env.sameType(base, one),
        }) return true;
        for (seen.items) |one| if (Env.sameType(one, base)) return false;
        try seen.append(g.a, base);
        switch (base.*) {
            .@"struct" => |s| for (s.slots.items) |slot| if (try g.holds(slot.slot_type, what, seen)) return true,
            .@"union" => |u| for (u.variants.items) |variant| if (try g.holds(variant.payload, what, seen)) return true,
            .type_union => |u| for (u.parts.items) |part| if (try g.holds(part, what, seen)) return true,
            .apply => |a| for (a.args.items) |arg| if (try g.holds(arg, what, seen)) return true,
            else => {},
        }
        return false;
    }

    // -- Shrinkers --------------------------------------------------------

    /// The name of the shrinker of `t`, made when there is none yet. `t` has
    /// a generator, of the numbers in `within` alone when that is given. Its
    /// value is inside one of each of the unions `around`
    /// (`smallerVariants`).
    fn shrinkerOf(g: *Generators, t: *EnvType, within: ?IntervalSet, around: []const *EnvType) Error![]const u8 {
        // One that a `t` cannot hold makes no difference.
        var held: std.ArrayList(*EnvType) = .empty;
        for (around) |one| if (try g.mayHold(t, .{ .one = one })) try held.append(g.a, one);
        const inside = held.items;
        const made = g.madeOf(t, within).?;
        for (made.shrinkers.items) |shrinker| {
            if (shrinker.inside.len != inside.len) continue;
            for (shrinker.inside, inside) |x, y| {
                if (!Env.sameType(x, y)) break;
            } else return shrinker.name;
        }
        const name = try g.freeName(g.prefix, "shrinker");
        // Before its body, as in `of`.
        try made.shrinkers.append(g.a, .{ .inside = inside, .name = name });
        var tests: std.ArrayList([]const u8) = .empty;
        const base = try g.layers(t, &tests);
        try g.new.append(g.a, try definition(g.a, g.module, g.home, try g.a.print(
            \\(defun {0s} ((given {1s}) (scalars bool)) :returns (list {1s})
            \\  "What is one step smaller than GIVEN, of the type {2s}: generated by kwspec."
            \\  (declare (ignorable scalars))
            \\  (let ((out (list {1s}) nil) (v {3s} given))
            \\    (declare (ignorable v))
            \\    {4s}
            \\    out))
        , .{ name, try g.typeText(t), try g.shown(t), try g.typeText(base), try g.shrinking(t, base, tests.items, within, inside) }), g.loc));
        return name;
    }

    /// Whether a value of `t` has a part it may be without.
    fn hasParts(g: *Generators, t: *EnvType) Error!bool {
        var tests: std.ArrayList([]const u8) = .empty;
        const base = try g.layers(t, &tests);
        if (Env.isStringType(base)) return false;
        switch (base.*) {
            .@"struct" => |s| {
                for (s.slots.items) |slot| if (try g.hasParts(slot.slot_type)) return true;
                return false;
            },
            // A list, or an `(or T nil)`.
            .apply, .type_union => return true,
            // The variants before one are tried with the parts.
            .@"union" => |u| return u.variants.items.len > 1 or try g.hasParts(u.variants.items[0].payload),
            else => return false,
        }
    }

    /// What puts the values smaller than `v`, of the type `base`, that are of
    /// `t` in `out`.
    fn shrinking(g: *Generators, t: *EnvType, base: *EnvType, tests: []const []const u8, within: ?IntervalSet, inside: []const *EnvType) Error![]const u8 {
        if (Env.isStringType(base)) {
            var push: Text = .empty;
            const pool = try g.a.dupe([]const u8, try g.stringPool(try g.modelOf(t)));
            std.mem.sort([]const u8, pool, {}, struct {
                fn shorter(_: void, x: []const u8, y: []const u8) bool {
                    return x.len < y.len;
                }
            }.shorter);
            for (pool) |candidate| try push.print(g.a, "(push-back pool {s}) ", .{try g.candidateText(candidate)});
            return g.a.print("(when scalars (let ((pool (list string) nil)) {s}{s}))", .{
                push.items, try g.kept(base, tests, null, "(kwspec:gen:smaller-strings v pool)"),
            });
        }
        switch (base.*) {
            .primitive => |p| switch (p.kind) {
                .int => |int| return g.smallerIntegers(t, base, int, tests, within),
                .float => |float| return g.smallerFloats(t, base, float, tests, within),
                // A bool: #f, though it is the generator's second candidate.
                else => return g.a.print("(when (and scalars v) (let ((near (list bool) nil)) (push-back near #f) {s}))", .{try g.kept(base, tests, null, "near")}),
            },
            // The members before it.
            .@"enum" => |e| {
                var push: Text = .empty;
                for (e.values) |id| try push.print(g.a, "(when (= v {0s}) (setf before #f)) (when before (push-back near {0s})) ", .{g.module.symbol_table.get(id)});
                return g.a.print("(when scalars (let ((near (list {s}) nil) (before bool #t)) {s}{s}))", .{ try g.typeText(base), push.items, try g.kept(base, tests, null, "near") });
            },
            else => {},
        }
        if (tests.len > 0) return g.kept(base, tests, null, try g.a.print("({s} v scalars)", .{try g.shrinkerOf(base, null, inside)}));
        return switch (base.*) {
            .@"struct" => g.smallerStructs(base, inside),
            .type_union => |u| g.smallerOptional(u.parts.items, inside),
            .@"union" => g.smallerVariants(base, inside),
            else => g.smallerLists(base, inside),
        };
    }

    /// What puts those of the list `smaller` in `out` that pass `tests` and
    /// `guard`.
    fn kept(g: *Generators, base: *EnvType, tests: []const []const u8, guard: ?[]const u8, smaller: []const u8) Error![]const u8 {
        return g.a.print("(foreach {s} (let ((x {s} it)) {s}))", .{ smaller, try g.typeText(base), try g.tested(tests, guard, "(push-back out x)", "nil") });
    }

    /// The numbers nearest to 0 of each range; then, between that of its own
    /// range and `v`, those `kwspec:gen:steps` says, each the first that the
    /// type takes from there towards `v`, of 64.
    fn smallerIntegers(g: *Generators, t: *EnvType, base: *EnvType, int: Int, tests: []const []const u8, within: ?IntervalSet) Error![]const u8 {
        const taken = try g.integers(t, int, within);
        const of_base = try g.typeText(base);
        var least: std.ArrayList(i129) = .empty;
        for (taken.ranges) |r| try addOnce(g.a, &least, r.least());
        std.mem.sort(i129, least.items, {}, struct {
            fn nearer(_: void, x: i129, y: i129) bool {
                return @abs(x) < @abs(y);
            }
        }.nearer);
        var out: Text = .empty;
        try out.print(g.a, "(when scalars (let ((near (list {s}) nil))", .{of_base});
        for (least.items) |n| {
            // Whether `v` is further from 0, by the comparisons that a number
            // of its type may not all pass.
            var tests_of: std.ArrayList([]const u8) = .empty;
            const far: i129 = @intCast(@abs(n));
            if (far < int.max()) try tests_of.append(g.a, try g.a.print("(> v {d})", .{far}));
            if (-far > int.min()) try tests_of.append(g.a, try g.a.print("(< v {d})", .{-far}));
            try out.print(g.a, " (when {s} (push-back near {d}))", .{ try g.joined("or", tests_of.items), n });
        }
        try out.print(g.a, " {s}", .{try g.kept(base, tests, taken.guard, "near")});
        const keep = try g.tested(tests, taken.guard, "(progn (push-back out x) (setf found #t))", "nil");
        for (taken.ranges) |r| {
            var ends: std.ArrayList([]const u8) = .empty;
            if (r.lo > int.min()) try ends.append(g.a, try g.a.print("(>= v {d})", .{r.lo}));
            if (r.hi < int.max()) try ends.append(g.a, try g.a.print("(<= v {d})", .{r.hi}));
            const above = if (r.lo >= 0) "#t" else if (r.hi <= 0) "#f" else "(>= v 0)";
            const some = try g.a.print(
                \\(foreach (kwspec:gen:steps (kwspec:gen:distance (wrap u128 v) {0d} {1s}))
                \\  (let ((step u128 it) (away u128 it) (found bool #f))
                \\    (while (and (not found) (> away 0) (< (-| u128 step away) 64))
                \\      (let ((x {2s} (wrap {2s} (kwspec:gen:closer (wrap u128 v) away {1s})))) {3s})
                \\      (setf away (-| u128 away 1)))))
            , .{ inTwos(r.least()), above, of_base, keep });
            if (ends.items.len == 0) try out.print(g.a, " {s}", .{some}) else try out.print(g.a, " (when {s} {s})", .{ try g.joined("and", ends.items), some });
        }
        try out.appendSlice(g.a, "))");
        return out.items;
    }

    /// As `smallerIntegers`; `kwspec:gen:nearer-floats` says which are between.
    fn smallerFloats(g: *Generators, t: *EnvType, base: *EnvType, float: dfl.Builtins.PrimitiveType.Float, tests: []const []const u8, within: ?IntervalSet) Error![]const u8 {
        const taken = try g.floats(t, within);
        const intervals = taken.set.intervals;
        const least = try g.a.alloc(f64, intervals.len);
        for (intervals, least) |interval, *x| {
            x.* = if (interval.contains(.from(@as(f64, 0))))
                0
            else if (interval.lo.value.toF64() >= 0)
                floatAt(float, interval.lo.value.toF64(), interval.lo.inclusive, true)
            else
                floatAt(float, interval.hi.value.toF64(), interval.hi.inclusive, false);
        }
        const sorted = try g.a.dupe(f64, least);
        std.mem.sort(f64, sorted, {}, struct {
            fn nearer(_: void, x: f64, y: f64) bool {
                return @abs(x) < @abs(y);
            }
        }.nearer);
        var out: Text = .empty;
        try out.appendSlice(g.a, "(when scalars (let ((near (list f64) nil))");
        for (sorted) |x| try out.print(g.a, " (push-back near {s})", .{try g.floatText(f64, x)});
        for (intervals, least) |interval, x| {
            const some = try g.a.print("(foreach (kwspec:gen:nearer-floats v {s}) (push-back near it))", .{try g.floatText(f64, x)});
            if (interval.lo.value.isInf() and interval.hi.value.isInf()) try out.print(g.a, " {s}", .{some}) else try out.print(g.a, " (when {s} {s})", .{ try g.isWithin("v", interval), some });
        }
        // Tested as a number of its type, which rounding may have moved.
        const guard = if (taken.guard) |also| try g.a.print("(and (kwspec:gen:closer-p x v) {s})", .{also}) else "(kwspec:gen:closer-p x v)";
        try out.print(g.a, " {s}))", .{try g.kept(base, tests, guard, "near")});
        return out.items;
    }

    /// `v` with one slot smaller.
    fn smallerStructs(g: *Generators, t: *EnvType, inside: []const *EnvType) Error![]const u8 {
        const s = t.@"struct";
        const make = try g.maker(t);
        var bindings: Text = .empty;
        var out: Text = .empty;
        for (s.slots.items, 0..) |slot, i| {
            const name = g.slotName(s.slots.items, slot) orelse continue;
            const of_slot = try g.typeText(slot.slot_type);
            try bindings.print(g.a, " (s{d} {s} (.{s} v))", .{ i, of_slot, name });
            var slots: Text = .empty;
            for (s.slots.items, 0..) |other, j| {
                const of_other = g.slotName(s.slots.items, other) orelse continue;
                if (i == j) try slots.print(g.a, " :{s} y", .{of_other}) else try slots.print(g.a, " :{s} s{d}", .{ of_other, j });
            }
            try out.print(g.a, " (foreach ({s} s{d} scalars) (let ((y {s} it)) (push-back out ({s}{s}))))", .{ try g.shrinkerOf(slot.slot_type, null, inside), i, of_slot, make, slots.items });
        }
        // One without slots has nothing smaller.
        if (out.items.len == 0) return "nil";
        return g.a.print("(let ({s}){s})", .{ bindings.items, out.items });
    }

    /// Nil, or a smaller value of the other of `parts`.
    fn smallerOptional(g: *Generators, parts: []const *EnvType, inside: []const *EnvType) Error![]const u8 {
        const part = parts[@intFromBool(isNil(parts[0]))];
        return g.a.print("(typecase v (nil nil) ((let ((x {0s} v)) (unless scalars (push-back out nil)) (foreach ({1s} x scalars) (let ((y {0s} it)) (push-back out y))))))", .{ try g.typeText(part), try g.shrinkerOf(part, null, inside) });
    }

    /// Values of the variants before that of `v`, in the order declared, then
    /// `v` with a smaller payload. Of a variant whose payload is of the type
    /// of `v`'s there is one with `v`'s, and of each the first three values of
    /// its generator, whose draws are the same each time; of one that may hold
    /// a `t` itself the first alone, at the last depth it has a value at,
    /// where its lists are the shortest.
    ///
    /// When that is the last of all, the value holds no `t`. Else it may, and
    /// the search could go on in that one for ever: `t` is then one of
    /// `inside` for the shrinkers of its payloads, and in it no such value is
    /// tried.
    fn smallerVariants(g: *Generators, t: *EnvType, inside: []const *EnvType) Error![]const u8 {
        const variants = t.@"union".variants.items;
        const symbols = &g.module.symbol_table;
        const in_itself = for (inside) |one| {
            if (Env.sameType(one, t)) break true;
        } else false;
        var around = inside;
        // What gives the first values of each but the last, if some are tried.
        const firsts = try g.a.alloc(?[]const u8, variants.len - 1);
        for (variants[0..firsts.len], firsts) |variant, *first| {
            first.* = null;
            if (isNil(variant.payload)) continue;
            const holds_one = try g.mayHold(variant.payload, .{ .one = t });
            const depth = if (holds_one) try g.deepest(variant.payload, .sure) orelse try g.deepest(variant.payload, .possible) orelse continue else 0;
            if (holds_one and depth < depths - 1) {
                if (in_itself) continue;
                around = try std.mem.concat(g.a, *EnvType, &.{ inside, &.{t} });
            }
            first.* = try g.a.print("(kwspec:gen:firsts [{0s}] $(((i u64)) (let ((r std:random:rng (std:random:make 0)) (x {0s} ({1s} r (kwspec:gen:make-walk :index i :place 0 :depth {2d} :trials 1)))) x)) {3d})", .{
                try g.typeText(variant.payload), g.madeOf(variant.payload, null).?.name, depth, @as(u8, if (holds_one) 1 else 3),
            });
        }
        var out: Text = .empty;
        try out.appendSlice(g.a, "(typecase v");
        for (variants, 0..) |variant, i| {
            try out.print(g.a, " ({s}", .{symbols.get(variant.name)});
            for (variants[0..i], firsts[0..i]) |before, first| {
                const make = symbols.get(before.name);
                if (isNil(before.payload)) {
                    try out.print(g.a, " (unless scalars (push-back out ({s} nil)))", .{make});
                    continue;
                }
                const of_before = try g.typeText(before.payload);
                if (Env.sameType(before.payload, variant.payload)) try out.print(g.a, " (unless scalars (let ((x {s} v)) (push-back out ({s} x))))", .{ of_before, make });
                if (first) |values| try out.print(g.a, " (unless scalars (foreach {s} (let ((x {s} it)) (push-back out ({s} x)))))", .{ values, of_before, make });
            }
            if (!isNil(variant.payload)) {
                const of_payload = try g.typeText(variant.payload);
                try out.print(g.a, " (let ((x {0s} v)) (foreach ({1s} x scalars) (let ((y {0s} it)) (push-back out ({2s} y)))))", .{ of_payload, try g.shrinkerOf(variant.payload, null, around), symbols.get(variant.name) });
            }
            try out.appendSlice(g.a, " nil)");
        }
        // A `typecase` has a default, which no value reaches here.
        try out.appendSlice(g.a, " (nil))");
        return out.items;
    }

    /// `v` without some elements, or with one of them smaller.
    fn smallerLists(g: *Generators, t: *EnvType, inside: []const *EnvType) Error![]const u8 {
        const element = t.apply.args.items[0];
        return g.a.print(
            \\(unless scalars (foreach (kwspec:gen:cuts (length v)) (push-back out (kwspec:gen:without [{0s}] v it))))
            \\(let ((i u64 0))
            \\  (foreach v
            \\    (let ((old {0s} it))
            \\      (foreach ({1s} old scalars) (let ((y {0s} it)) (push-back out (kwspec:gen:replaced [{0s}] v i y)))))
            \\    (setf i (+| u64 i 1))))
        , .{ try g.typeText(element), try g.shrinkerOf(element, null, inside) });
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
    pub fn typeText(g: *Generators, t: *const EnvType) Error![]const u8 {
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
