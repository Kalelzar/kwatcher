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

//! What the form of a contract names (KWSPEC design §13.5): the hash of its
//! form does not tell when a type it names changes.
//!
//! `of` gives the BLAKE3 hash of every definition that the contract's types,
//! its PREDICATE and what it gives its state reach, and the modules these are
//! in. A definition is its normalized source (docs/dfl/spec/11 of DFL), so
//! spaces, comments and line ends change nothing; of a type also what it is
//! made of as DFL resolved it, as a version of a schema has no source of
//! DFL's. The modules are for the harness, which finds their packages in
//! pkgdfl.lock (host/kwspec/verified.zig): DFL does not tell an extension of
//! packages, and a package at a path has no hash there.
//!
//! kwspec's own definitions are not among them: they are the tool's.

const std = @import("std");
const dfl = @import("dfl");
const gen = @import("gen.zig");
const Checker = dfl.Typecheck.Checker;
const IrNode = dfl.Ir.IrNode;
const Parser = dfl.Parser;
const Node = Parser.Node;
const NormalForm = dfl.NormalForm;
const Resolver = dfl.Resolver;
const Env = Resolver.Resolver.Environment;
const EnvType = Env.EnvType;
const EnvObject = Env.EnvObject;

/// What the functions `roots` reach, a line each: the hash, in hexadecimal,
/// then the modules, sorted. The function named `generated` does not count: it
/// is made of the contract.
pub fn of(g: *gen.Generators, resolver: *Resolver.Resolver, roots: []const Node, generated: ?u64) ![]const u8 {
    var w: Walk = .{ .g = g, .resolver = resolver, .source = resolver.source, .generated = generated };
    for (roots) |root| {
        const name = root.function_definition.name;
        try w.body(resolver.root.lookupFn(name).?);
        // As it is in the program: `root` itself has no file, in which DFL
        // reads its names.
        try w.namesOf(.{ .function_definition = named(w.source.functions, name).? });
    }
    const definitions = sorted(&w.definitions);
    var hash: std.crypto.hash.Blake3 = .init(.{});
    for (definitions) |text| {
        var length: [8]u8 = undefined;
        std.mem.writeInt(u64, &length, text.len, .little);
        hash.update(&length);
        hash.update(text);
    }
    var digest: [std.crypto.hash.Blake3.digest_length]u8 = undefined;
    hash.final(&digest);
    var out: std.ArrayList(u8) = .empty;
    try out.print(g.a, "{x}", .{&digest});
    for (sorted(&w.modules)) |module| try out.print(g.a, "\n{s}", .{module});
    return out.items;
}

const Texts = std.StringArrayHashMapUnmanaged(void);

fn sorted(texts: *const Texts) []const []const u8 {
    const all = texts.keys();
    std.mem.sort([]const u8, all, {}, struct {
        fn before(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.before);
    return all;
}

const Walk = struct {
    g: *gen.Generators,
    resolver: *Resolver.Resolver,
    source: *const Resolver.PreparedModule,
    generated: ?u64,
    definitions: Texts = .empty,
    modules: Texts = .empty,
    /// The types, functions and values that are reached, as text.
    seen: Texts = .empty,
    /// The bindings of the bodies walked so far that have a type written.
    typed_bindings: std.AutoHashMapUnmanaged(Binding, void) = .empty,

    const Binding = struct {
        name: u64,
        file: [*]const u8,
        start: u32,
        expansion: u32,

        fn of(name: u64, loc: Parser.SrcLoc) Binding {
            return .{ .name = name, .file = loc.file.ptr, .start = loc.start_byte, .expansion = loc.expansion };
        }
    };

    fn first(w: *Walk, what: []const u8) !bool {
        return !(try w.seen.getOrPut(w.g.a, what)).found_existing;
    }

    /// Whether the definition named `name` counts; its module is then noted.
    fn counts(w: *Walk, name: []const u8) !bool {
        if (std.mem.eql(u8, name, "kwspec") or std.mem.startsWith(u8, name, "kwspec:")) return false;
        if (std.mem.cutScalarLast(u8, name, ':')) |parts| try w.modules.put(w.g.a, parts[0], {});
        return true;
    }

    /// Add the definition `node`, and what its types name. What DFL made of
    /// its code is walked before.
    fn definition(w: *Walk, node: Node) anyerror!void {
        const text = try NormalForm.alloc(w.g.a, .{ .symbols = &w.source.symbol_table, .functions = &w.source.function_table }, node);
        if ((try w.definitions.getOrPut(w.g.a, text)).found_existing) return;
        try w.namesOf(node);
    }

    fn namesOf(w: *Walk, node: Node) anyerror!void {
        const kinds: ?Parser.KindListNode = switch (node) {
            inline .function_definition, .method_definition, .struct_definition, .trait_definition => |x| x.kinds,
            else => null,
        };
        const names: Names = .{ .w = w, .file = Resolver.nodeLoc(&node).file, .kinds = if (kinds) |list| list.params else &.{} };
        try names.in(&node);
    }

    /// Reach what the function `o` is made of.
    fn body(w: *Walk, o: *const EnvObject) anyerror!void {
        try w.typed(o.function.signature);
        try Checker.walkFunction(o, Visitor{ .w = w });
    }

    fn typed(w: *Walk, t: *const EnvType) anyerror!void {
        switch (t.*) {
            .byname, .infer_fn, .unknown, .anyint, .anyfloat, .intrinsic_result, .primitive, .type_constructor => {},
            .apply => |x| for (x.args.items) |arg| try w.typed(arg),
            .enum_member_type => |x| try w.typed(x.owner),
            inline .intersection, .type_union => |x| for (x.parts.items) |part| try w.typed(part),
            .complement => |x| try w.typed(x.inner),
            .union_variant => |x| try w.typed(x.owner),
            .type_param => |x| if (x.kind) |kind| try w.typed(kind),
            .function => |x| {
                try w.typed(x.return_type);
                for (x.args.items) |arg| try w.typed(arg.arg_type);
            },
            .@"struct" => |x| {
                const name = if (x.instance) |instance| instance.template.name else x.name;
                const text = try w.textOf(t);
                if (!try w.counts(w.source.symbol_table.get(name)) or !try w.first(text)) return;
                var made: std.ArrayList(u8) = .empty;
                try made.print(w.g.a, "(struct {s}", .{text});
                for (x.slots.items) |slot| {
                    // That of a version's name and number is on the wire.
                    const constant = if (slot.default) |default| try w.literal(default) else "";
                    try made.print(w.g.a, " ({s} {s}{s})", .{ w.source.symbol_table.get(slot.slot_name), try w.textOf(slot.slot_type), constant });
                    try w.typed(slot.slot_type);
                    if (slot.default) |default| try w.nodes(default);
                }
                try made.append(w.g.a, ')');
                try w.definitions.put(w.g.a, made.items, {});
                if (x.instance) |instance| for (instance.args) |arg| try w.typed(arg);
                if (named(w.source.structs, name)) |node| try w.definition(.{ .struct_definition = node });
            },
            .@"enum" => |x| {
                const text = w.source.symbol_table.get(x.name);
                if (!try w.counts(text) or !try w.first(text)) return;
                if (named(w.source.enums, x.name)) |node| try w.definition(.{ .enum_definition = node });
                var made: std.ArrayList(u8) = .empty;
                try made.print(w.g.a, "(enum {s} {s}", .{ text, try w.textOf(x.backing) });
                for (x.values) |value| try made.print(w.g.a, " {s}", .{w.source.symbol_table.get(value)});
                try made.append(w.g.a, ')');
                try w.definitions.put(w.g.a, made.items, {});
            },
            .@"union" => |x| {
                const text = w.source.symbol_table.get(x.name);
                if (!try w.counts(text) or !try w.first(text)) return;
                if (named(w.source.unions, x.name)) |node| try w.definition(.{ .union_definition = node });
                var made: std.ArrayList(u8) = .empty;
                try made.print(w.g.a, "(union {s}", .{text});
                for (x.variants.items) |variant| {
                    try made.print(w.g.a, " ({s} {s})", .{ w.source.symbol_table.get(variant.tag), try w.textOf(variant.payload) });
                    try w.typed(variant.payload);
                }
                try made.append(w.g.a, ')');
                try w.definitions.put(w.g.a, made.items, {});
            },
            .trait => |x| {
                const name = if (x.instance) |instance| instance.template.name else x.name;
                const text = try w.textOf(t);
                if (!try w.counts(w.source.symbol_table.get(name)) or !try w.first(text)) return;
                try w.definitions.put(w.g.a, try w.g.a.print("(trait {s} {s})", .{ text, try w.textOf(x.arg_type) }), {});
                try w.typed(x.arg_type);
                try w.nodes(x.body);
                if (named(w.source.traits, name)) |node| try w.definition(.{ .trait_definition = node });
            },
        }
    }

    /// `t` with the names the program has.
    fn textOf(w: *Walk, t: *const EnvType) ![]const u8 {
        return w.g.typeText(t) catch |err| switch (err) {
            // Of a kind no contract has: only a function it calls does.
            error.Refused, error.GeneratedCodeUnreadable => w.resolver.root.typeText(t),
            else => err,
        };
    }

    /// A space and the literal `node`; "" when it is none.
    fn literal(w: *Walk, node: *const IrNode) error{OutOfMemory}![]const u8 {
        const a = w.g.a;
        return switch (node.*) {
            .string => |text| a.print(" {s}", .{try dfl.Tokenizer.quoteString(a, text)}),
            .anyint, .anyfloat => |text| a.print(" {s}", .{text}),
            .list => |items| {
                var out: std.ArrayList(u8) = .empty;
                try out.appendSlice(a, " (list");
                for (items.items) |item| try out.appendSlice(a, try w.literal(item));
                try out.append(a, ')');
                return out.items;
            },
            else => "",
        };
    }

    /// Reach what `node`, and each node in it, names.
    fn nodes(w: *Walk, node: *const IrNode) anyerror!void {
        try Checker.walkNodes(node, Visitor{ .w = w });
    }

    const Visitor = struct {
        w: *Walk,
        /// Also the clauses the checker found are never taken: which these
        /// are may go by the value of a constant.
        lowered_flow: bool = true,
        pub fn visit(v: Visitor, node: *const IrNode) anyerror!void {
            try v.w.one(node);
        }
    };

    /// `nodes`, but for the nodes in `node`.
    fn one(w: *Walk, node: *const IrNode) anyerror!void {
        switch (node.*) {
            .call => |x| {
                try w.object(x.target);
                if (x.instantiation) |types| for (types) |t| try w.typed(t);
            },
            .ref => |x| try w.object(x.target),
            .func_ref => |x| try w.object(x.target),
            .trait_test => |x| try w.typed(x.trait),
            .typecase => |x| for (x.clauses.items) |clause| try w.typed(clause.ctype),
            .let => |x| for (x.bindings.items) |binding| {
                const local = &binding.object.local;
                if (!local.inferred) try w.typed_bindings.put(w.g.a, .of(local.name, local.loc), {});
                try w.typed(local.ltype);
            },
            .lambda => |x| try w.typed(x.signature),
            .struct_literal => |x| try w.typed(x.stype),
            else => {},
        }
    }

    fn object(w: *Walk, o: *const EnvObject) anyerror!void {
        switch (o.*) {
            .variable, .constant => |x| {
                const name = w.source.symbol_table.get(x.name);
                if (!try w.counts(name) or !try w.first(name)) return;
                try w.typed(x.vartype);
                try w.nodes(x.body);
                if (named(w.source.constants, x.name)) |node| try w.definition(.{ .constant_declaration = node });
                if (named(w.source.variables, x.name)) |node| try w.definition(.{ .variable_declaration = node });
            },
            .function => |x| {
                if (x.name == w.generated) return;
                const name = w.source.function_table.get(x.name);
                // The methods of a generic have one name.
                if (!try w.counts(name) or !try w.first(try w.g.a.print("{s} {s}:{d}", .{ name, x.loc.file, x.loc.start_byte }))) return;
                try w.body(o);
                if (named(w.source.functions, x.name)) |node| try w.definition(.{ .function_definition = node });
                for (w.source.methods) |node| if (std.meta.eql(node.loc, x.loc)) try w.definition(.{ .method_definition = node });
            },
            .enum_member => |x| try w.typed(x.owner),
            .accessor => |x| try w.typed(x.owner),
            .variant_constructor => |x| try w.typed(x.owner),
            // Those of a function are in its signature and its `let`s.
            .argument, .local, .intrinsic, .deferred => {},
        }
    }
};

/// The aliases, the error sets and the constants that a definition names where
/// a type or a set of errors stands, however it spells them: DFL leaves no
/// trace of them in what it makes of these. A name in an expression is none of
/// them, though a binding may be spelled as one is: `Walk.one` sees what it is.
const Names = struct {
    w: *Walk,
    /// The definition's file, in which DFL reads its names.
    file: []const u8,
    /// Its type parameters.
    kinds: []const Parser.KindParamNode,

    /// Reach what the types in `part`, a part of the definition, name.
    fn in(n: Names, part: anytype) anyerror!void {
        const T = @TypeOf(part.*);
        switch (T) {
            Node => return switch (part.*) {
                .extension => {},
                .function_call => |*x| n.inCall(x),
                .let => |*x| {
                    // Whether the first form of a `var` is a type DFL tells.
                    if (x.var_form and n.w.typed_bindings.contains(.of(x.bindings[0].name, x.bindings[0].loc))) try n.types(x.bindings[0].value);
                    try n.in(x);
                },
                inline else => |*x| n.in(x),
            },
            Parser.SrcLoc => return,
            Parser.ArglistComponent => return if (part.tag == .arg) n.in(&part.value.arg),
            Parser.KindParamNode => return if (part.registered == null) {
                if (!part.top) try n.types(part.kind);
            } else if (part.kind.* == .function_call) n.types(&part.kind.function_call.params),
            Parser.RaisesItem => return if (part.* == .set) n.reach("error_sets", part.set.id),
            else => {},
        }
        switch (@typeInfo(T)) {
            .@"struct" => inline for (comptime std.meta.fieldNames(T)) |name| {
                const field = &@field(part.*, name);
                if (comptime isType(name, @TypeOf(field.*))) try n.types(field) else try n.in(field);
            },
            .optional => if (part.*) |*inner| try n.in(inner),
            .pointer => |p| switch (p.size) {
                .one => if (p.child == Node) try n.in(part.*),
                .slice => if (p.child != u8) for (part.*) |*item| try n.in(item),
                else => {},
            },
            else => {},
        }
    }

    /// Whether the field `name` of a node, a `T`, holds types.
    fn isType(name: []const u8, T: type) bool {
        if (T != *Node and T != ?*Node and T != ?[]Node) return false;
        for ([_][]const u8{ "type", "type_arg", "return_type", "instantiation" }) |of_type| if (std.mem.eql(u8, name, of_type)) return true;
        return false;
    }

    /// `in` of a call. The first argument of `wrap` and `clamp` is a type,
    /// also where a thread puts it there.
    fn inCall(n: Names, x: *const Parser.FunctionCallNode) anyerror!void {
        try n.types(&x.instantiation);
        const head = n.w.source.function_table.get(x.name);
        const narrows = isNarrow(head);
        const threaded = (std.mem.eql(u8, head, "-->") or std.mem.eql(u8, head, "thread-first")) and x.params.len > 1 and
            x.params[1] == .function_call and isNarrow(n.w.source.function_table.get(x.params[1].function_call.name));
        for (x.params, 0..) |*param, i| {
            if (i == 0 and (narrows or threaded))
                try n.types(param)
            else if (i == 1 and threaded)
                try n.in(&param.function_call.params)
            else
                try n.in(param);
        }
    }

    fn isNarrow(head: []const u8) bool {
        return std.mem.eql(u8, head, "wrap") or std.mem.eql(u8, head, "clamp");
    }

    /// Reach what `part`, a type or some, names.
    fn types(n: Names, part: anytype) anyerror!void {
        switch (@TypeOf(part.*)) {
            Node => {},
            *Node => return n.types(part.*),
            []Node => return for (part.*) |*node| try n.types(node),
            else => return if (part.*) |*inner| n.types(inner),
        }
        const node: *const Node = part;
        if (node.* == .ref) return n.alias(node.ref.symbol_id);
        if (node.* != .function_call) return;
        const x = &node.function_call;
        if (std.mem.eql(u8, n.w.source.function_table.get(x.name), "fn")) {
            // The list of its parameters' types is read as a call.
            if (x.params[0] == .function_call) {
                if (n.symbolOf(x.params[0].function_call.name)) |id| try n.alias(id);
                try n.types(&x.params[0].function_call.params);
            }
            try n.types(&x.params[1]);
            return if (x.fn_type) |options| n.in(options);
        }
        const head = n.symbolOf(x.name);
        if (head) |id| try n.alias(id);
        const trait = if (head) |id| for (n.readings(id)) |reading| {
            if (named(n.w.source.traits, reading orelse continue)) |trait| break trait;
        } else null else null;
        for (x.params, 0..) |*param, i| {
            if (trait == null or i == trait.?.subject_index)
                try n.types(param)
            else if (param.* == .ref)
                try n.reach("constants", param.ref.symbol_id);
        }
    }

    /// The name of a type that `id`, one of a function, is; null when the
    /// program has none.
    fn symbolOf(n: Names, id: u64) ?u64 {
        const functions = &n.w.source.function_table;
        return n.w.source.symbol_table.getOwned(functions.get(id), functions.owner(id));
    }

    fn readings(n: Names, id: u64) [2]?u64 {
        return n.w.resolver.ctx.readingsOf(n.w.source, .symbol, id, n.file);
    }

    fn alias(n: Names, id: u64) anyerror!void {
        const read = n.w.resolver.ctx.readingOf(.symbol, id, n.file);
        for (n.kinds) |param| if (param.name == read) return;
        try n.reach("aliases", id);
    }

    /// Reach that of the program's `what` which the name `id` is, if any.
    fn reach(n: Names, comptime what: []const u8, id: u64) anyerror!void {
        const w = n.w;
        for (n.readings(id)) |reading| {
            const name = reading orelse continue;
            const found = named(@field(w.source, what), name) orelse continue;
            if (comptime std.mem.eql(u8, what, "constants")) return w.object(w.resolver.root.lookup(name) orelse return);
            if (!try w.counts(w.source.symbol_table.get(name))) return;
            return w.definition(if (comptime std.mem.eql(u8, what, "aliases")) .{ .alias_definition = found } else .{ .error_set_definition = found });
        }
    }
};

/// That of `definitions` whose name is `name`.
fn named(definitions: anytype, name: u64) ?std.meta.Elem(@TypeOf(definitions)) {
    for (definitions) |d| if (d.name == name) return d;
    return null;
}
