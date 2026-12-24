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

//! What `kwspec:diff` compares the types of a program by (KWSPEC design
//! §12.2): a method of the generic `kwspec:diff-at` (src/kwspec/diff.dfl) for
//! each struct, enum and union.
//!
//! Each is written as DFL source, in the module of its type, and is a
//! pattern of one variable whose kind is the type, as std:json's encoders
//! are: DFL checks and emits it only where a program compares values of the
//! type, so a struct that has none to compare, one with a function in a
//! slot, is no error until then. What is reported of it is at the type's
//! definition.
//!
//! They are made before the program is type-checked (stage 1): a call that
//! only a method of stage 2 would serve is an error before there is one.

const std = @import("std");
const dfl = @import("dfl");
const Parser = dfl.Parser;
const Reader = dfl.Reader;
const Resolver = dfl.Resolver;

/// The generic, as the program names it.
pub const generic = "kwspec:diff-at";

/// The program's methods, and one for each of its types that has slots,
/// members or variants to compare; the program's alone in one without kwspec.
pub fn withMethods(a: std.mem.Allocator, module: *Resolver.PreparedModule) ![]Parser.MethodDefinitionNode {
    for (module.generics) |g| {
        if (std.mem.eql(u8, module.function_table.get(g.name), generic)) break;
    } else return module.methods;
    var w: Writer = .{ .a = a, .module = module, .variable = try unusedStart(a, &module.symbol_table) };
    try w.methods.appendSlice(a, module.methods);
    // The host has what is in a host's struct.
    for (module.structs) |s| if (s.host == null) try w.structMethod(s);
    for (module.enums) |e| try w.enumMethod(e);
    for (module.unions) |u| try w.unionMethod(u);
    return w.methods.items;
}

/// What no name of the program starts with, apart from its module's path. A
/// method's type variable may not have the name of a type that its module
/// sees: it would be an error, also in a program that compares nothing.
fn unusedStart(a: std.mem.Allocator, table: *const dfl.InternTable) ![]const u8 {
    var start: []const u8 = "diff--t";
    search: while (true) : (start = try a.print("{s}-", .{start})) {
        for (0..table.table.count()) |id| {
            if (std.mem.startsWith(u8, Resolver.lastComponent(table.get(id)), start)) continue :search;
        }
        return start;
    }
}

const Writer = struct {
    a: std.mem.Allocator,
    module: *Resolver.PreparedModule,
    /// The name of a method's type variable, and what each begins with
    /// where it has several (`unusedStart`).
    variable: []const u8,
    methods: std.ArrayList(Parser.MethodDefinitionNode) = .empty,
    /// The types that have one: DFL reports a second of a name.
    done: std.AutoHashMapUnmanaged(u64, void) = .empty,

    /// The name `id` as its module writes it.
    fn leaf(w: *const Writer, id: u64) []const u8 {
        const name = w.module.symbol_table.get(id);
        const owner = w.module.symbol_table.owner(id);
        return if (Resolver.beginsWithPath(owner, name)) name[owner.len + 1 ..] else name;
    }

    fn structMethod(w: *Writer, s: Parser.StructNode) !void {
        const name = w.leaf(s.name);
        var body: std.ArrayList(u8) = .empty;
        if (s.slots.len == 0) try body.appendSlice(w.a, "(declare (ignore diff--a diff--b diff--path)) ");
        try body.appendSlice(w.a, "(kwspec:joined");
        for (s.slots) |slot| try body.print(w.a, " (let ((diff--place string (concat diff--path \".{0s}\"))) (kwspec:diff-at (.{0s} diff--a) (.{0s} diff--b) diff--place))", .{w.leaf(slot.name)});
        try body.append(w.a, ')');

        const generic_struct = s.kinds orelse return w.method(s.name, s.loc, "", "", body.items);
        // Of each instantiation (NAME T...): a variable for each of the
        // struct's, of its kind. Not of its name, which may be a type's.
        var kinds: std.ArrayList(u8) = .empty;
        var of: std.ArrayList(u8) = .empty;
        for (0..generic_struct.params.len) |i| {
            try kinds.print(w.a, "[{s}{d} type]", .{ w.variable, i });
            try of.print(w.a, " {s}{d}", .{ w.variable, i });
        }
        const before = w.methods.items.len;
        try w.method(s.name, s.loc, kinds.items, try w.a.print("({s}{s})", .{ name, of.items }), body.items);
        if (w.methods.items.len == before) return;
        for (w.methods.items[before].kinds.?.params, generic_struct.params) |*param, given| param.kind = given.kind;
    }

    fn enumMethod(w: *Writer, e: Parser.EnumDefinitionNode) !void {
        try w.method(e.name, e.loc, "", "",
            \\(if (= diff--a diff--b)
            \\    (kwspec:joined)
            \\    (kwspec:line diff--path (format "~S" diff--a) (format "~S" diff--b)))
        );
    }

    /// Values of one variant are compared as its type's are. `~S` does not
    /// name a variant, so of two the line has the calls that make them:
    /// `(pay:cash 5)`.
    fn unionMethod(w: *Writer, u: Parser.UnionDefinitionNode) !void {
        var body: std.ArrayList(u8) = .empty;
        try body.appendSlice(w.a, "(if (= ");
        try w.eachVariant(u, "diff--a", &body, .number);
        try body.append(w.a, ' ');
        try w.eachVariant(u, "diff--b", &body, .number);
        try body.appendSlice(w.a, ") ");
        try w.eachVariant(u, "diff--a", &body, .diff);
        try body.appendSlice(w.a, " (kwspec:line diff--path ");
        try w.eachVariant(u, "diff--a", &body, .text);
        try body.append(w.a, ' ');
        try w.eachVariant(u, "diff--b", &body, .text);
        try body.appendSlice(w.a, "))");
        try w.method(u.name, u.loc, "", "", body.items);
    }

    /// Append the `typecase` of `value` whose value, for each variant of
    /// `u`, is its number; the call that makes `value`; or the lines for
    /// it and `diff--b`, a value of the same variant.
    fn eachVariant(w: *Writer, u: Parser.UnionDefinitionNode, value: []const u8, out: *std.ArrayList(u8), what: enum { number, text, diff }) !void {
        try out.print(w.a, "(typecase {s}", .{value});
        for (u.variants, 1..) |variant, i| {
            const variant_name = try w.a.print("{s}:{s}", .{ w.leaf(u.name), w.leaf(variant.name) });
            try out.print(w.a, " ({s} ", .{variant_name});
            switch (what) {
                .number => try out.print(w.a, "{d})", .{i}),
                .text => try out.print(w.a, "(format \"(~A ~S)\" \"{s}\" {s}))", .{ variant_name, value }),
                .diff => try out.print(w.a, "(typecase diff--b ({s} (kwspec:diff-at diff--a diff--b diff--path)) ((kwspec:joined))))", .{variant_name}),
            }
        }
        // A `typecase` has a default, which no value reaches here.
        try out.appendSlice(w.a, switch (what) {
            .number => " (0))",
            .text => " (\"\"))",
            .diff => " ((kwspec:joined)))",
        });
    }

    /// Add the method with `body` for the type `id`, defined at `loc`: for
    /// `of`, with the type variables `kinds`, or, when they are empty, for
    /// each type within it.
    fn method(w: *Writer, id: u64, loc: Parser.SrcLoc, kinds: []const u8, of: []const u8, body: []const u8) !void {
        if ((try w.done.getOrPut(w.a, id)).found_existing) return;
        const name = w.leaf(id);
        const own_kind = try w.a.print("[{s} {s}]", .{ w.variable, name });
        const text = try w.a.printSentinel(
            \\(defmethod kwspec:diff-at [{s}] ((diff--a {s}) (diff--b {s}) (diff--path string))
            \\  "The lines of kwspec:diff for two values of {s}: generated by kwspec."
            \\  {s})
        , .{
            if (of.len > 0) kinds else own_kind,
            if (of.len > 0) of else w.variable,
            if (of.len > 0) of else w.variable,
            name,
            body,
        }, 0);
        // A generic struct named as a type constructor of DFL's is the one its
        // module means.
        const shadowed: []const []const u8 = if (of.len > 0 and dfl.Builtins.type_constructors.has(name)) &.{name} else &.{};
        try appendMethods(w.a, w.module, &w.methods, text, w.module.symbol_table.owner(id), loc, shadowed, null);
    }
};

/// Append the methods `text` defines to `out`, those of a file of the module
/// `owner` whose definition at `loc` they are reported at. `shadowed` are the
/// type constructors `owner` has a type of its own for; `forms` the kinds
/// `text` names.
pub fn appendMethods(
    a: std.mem.Allocator,
    module: *Resolver.PreparedModule,
    out: *std.ArrayList(Parser.MethodDefinitionNode),
    text: [:0]const u8,
    owner: []const u8,
    loc: Parser.SrcLoc,
    shadowed: []const []const u8,
    forms: ?*const dfl.Extension.FormRegistry,
) !void {
    const read = try Reader.read(a, 0, text);
    // A macro may make a name no file can have: its type has no method,
    // and comparing two values of it is an error.
    if (read.errors.len > 0) return;
    var parser: Parser = .init(a, text);
    parser.source_name = loc.file;
    parser.forms = forms;
    // In kwspec itself its functions have their bare names.
    const span: Reader.Span = .{ .start = loc.start_byte, .end = loc.end_byte, .line = loc.line, .expansion = loc.expansion };
    parser.read_forms = try placed(a, read.forms, span, if (std.mem.eql(u8, owner, "kwspec")) "kwspec:" else "");
    // Not by `Resolver.parseFile`, which takes what it reads for a file
    // of its own: DFL tells the module of a method by its file.
    var file: Resolver.ParsedFile = .{ .module_name = owner };
    while (try parser.parseNext()) |node| switch (node) {
        .method_definition => |m| try file.methods.append(a, m),
        else => return,
    };
    var made = try Resolver.finishFile(a, &parser, &file, try a.dupe([]const u8, &.{"kwspec"}), shadowed);
    for (made.methods) |m| {
        var node: Parser.Node = .{ .method_definition = m };
        try Resolver.translate(&module.symbol_table, &module.function_table, &made.symbol_table, &made.function_table, &node);
        try out.append(a, node.method_definition);
    }
}

/// `forms`, each form in them at `span`, and each symbol without `prefix`.
fn placed(a: std.mem.Allocator, forms: []const Reader.Form, span: Reader.Span, prefix: []const u8) error{OutOfMemory}![]Reader.Form {
    const out = try a.dupe(Reader.Form, forms);
    for (out) |*form| {
        form.span = span;
        switch (form.data) {
            .list => |*l| l.items = try placed(a, l.items, span, prefix),
            .bracket => |*items| items.* = try placed(a, items.*, span, prefix),
            .symbol => |*name| name.* = std.mem.cutPrefix(u8, name.*, prefix) orelse name.*,
            else => {},
        }
    }
    return out;
}
