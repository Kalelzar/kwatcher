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

//! The parsers of KWSPEC's top-level forms (KWSPEC design §4.1 to §4.3,
//! §4.8), and the functions each stands for:
//!
//!   (defspec NAME ((ARG TYPE)...) ((PATH VALUE)...) "DOC" FORM...)
//!   (defsuite NAME ((CHANNEL BINDING [:driver D] [:mount "M"] [:upstream URL])...) "DOC" OPTION...)
//!   (definvariant NAME "DOC" FORM)
//!
//! A `defspec` is the function NAME, and for the registry NAME%run, which
//! runs it, and NAME%config, its CONFIG; each takes the spec's arguments,
//! whose values are generated (gen.zig). A `defsuite` is the function NAME
//! (its channels), NAME%config and the program's `main`. The %settings
//! functions NAME%config calls are made in registry.zig, as their names are
//! those of no module's `require`. A `definvariant` is the function NAME and
//! NAME%run, as a spec's.
//!
//! An error is reported at the item it is about, or at the `)` of the list
//! an item is missing from. The forms and options of later phases are known
//! and refused, saying so.

const std = @import("std");
const dfl = @import("dfl");
const Rewriter = @import("invariant.zig").Rewriter;
const Extension = dfl.Extension;
const FormParser = dfl.FormParser;
const Node = dfl.Parser.Node;
const Form = dfl.Reader.Form;
const Span = dfl.Reader.Span;

/// What a form is read as, the payload of its `extension` node.
pub const Payload = struct {
    /// As written, without its module.
    name: []const u8,
    /// The module of its file.
    module: []const u8,
    /// Its file, as `dfull:location` names it in the body forms' places.
    file: []const u8,
    /// The function it stands for, a `function_definition`.
    function: Node,
    /// `NAME%config`, what NAME%settings gives, or nil when that raised. An
    /// invariant has none: `.nil`.
    configure: Node,
    /// `NAME%run`; a suite's `main`, whose body registry.zig writes.
    entry: Node,
    /// The name of the function that runs a case of a spec (gen.zig), once
    /// the program it is in is known.
    case: []const u8 = "",
    what: union(enum) { spec: Spec, suite: Suite, invariant },
    /// What the program it is in makes of it (extension.zig, `lower`).
    problem: ?Problem = null,
    /// What its body forms may not say: an `on` in a lambda (handlers.zig),
    /// what is not of the suite's channels (channels.zig).
    refused: []const Refused = &.{},
    /// What is refused only if `handlers.endsEarly`, by number, from 1.
    refused_early: []const Refused = &.{},
    /// What its `use`s give a CONFIG and may not (use.zig).
    refused_late: []const Late = &.{},
    /// The specs its `use`s name (use.zig).
    uses: []const *Payload = &.{},
    defined: bool = false,

    pub fn config(p: *Payload) []Setting {
        return switch (p.what) {
            .invariant => &.{},
            inline else => |w| w.config,
        };
    }
};

pub const Problem = struct {
    kind: dfl.Resolver.Diagnostic.Kind,
    name: []const u8,
    detail: []const u8,
};

/// A problem of a form inside a spec or an invariant, at its place.
pub const Refused = struct { loc: dfl.Parser.SrcLoc, problem: Problem };

pub const Spec = struct { config: []Setting, args: []const Arg };

/// What is refused only if the value of the binding `given`, in the function,
/// reads what is bound there (`handlers.readsLocal`): whether the form after
/// the name of a `var` is its type or its value, only DFL can tell.
pub const Late = struct { given: u64, refused: Refused };

/// An argument of a spec, `(NAME TYPE)`; its type is that of the parameter
/// of `Payload.function` after `ex`.
pub const Arg = struct {
    name: []const u8,
    loc: dfl.Parser.SrcLoc,
    /// One of a used spec, `SPEC.ARG`, that the `use` does not give.
    of_use: bool = false,
};

pub const Suite = struct {
    channels: []const Channel = &.{},
    config: []Setting = &.{},
    holdout: bool = false,
    integration: bool = false,
    cases: ?u32 = null,
    /// What the implementer is shown (§2.3), of a hold-out suite and of an
    /// integration suite.
    report_holdout: ?ReportHoldout = null,
    report_integration: ?ReportIntegration = null,

    /// How many cases a spec with arguments has (§7.4): each has a SUT of
    /// its own, and one of an `:integration` suite costs more.
    pub fn casesOfSpec(s: Suite) u32 {
        return s.cases orelse if (s.integration) 5 else 10;
    }
};

pub const ReportHoldout = enum { count, none };
pub const ReportIntegration = enum { full, count, none };

/// A `(PATH VALUE)` of a CONFIG, VALUE an expression of the form's module.
pub const Setting = struct {
    path: []const u8,
    value: Node,
    /// Where VALUE is written: an error about it is there.
    loc: dfl.Parser.SrcLoc,
    /// Of a setting a `use` brings (use.zig): the spec whose CONFIG has it,
    /// the VALUE there, and whether that takes an argument.
    of: []const u8 = "",
    origin: ?*const Node = null,
    of_arguments: bool = false,
    /// The values that `use` gives which it takes (start.zig).
    takes: []const Taken = &.{},
};

/// A value a `use` gives a CONFIG: the binding `given` of the function with
/// the setting's VALUE and of that of the spec, for the argument `arg` of the
/// used spec, `loc` in the `use`. `detail`: what the CONFIG does with it.
pub const Taken = struct { given: u64, arg: []const u8, loc: dfl.Parser.SrcLoc, detail: []const u8 };

/// A channel a suite binds (§4.3).
pub const Channel = struct {
    name: []const u8,
    driver: Driver,
    mount: []const u8,
    /// The origin of its upstream (§10.1), "" for none, and where its
    /// `:upstream` is.
    upstream: []const u8 = "",
    upstream_at: ?Span = null,
};

const Binding = enum { real, inverted, injected };

/// The drivers, each with the one binding it takes (§5.2).
pub const Driver = enum {
    http,
    @"http-client",
    amqp,
    cron,

    fn binding(d: Driver) Binding {
        return switch (d) {
            .http => .real,
            .@"http-client", .amqp => .inverted,
            .cron => .injected,
        };
    }
};
const driver_names = "http, http-client, amqp or cron";

const Head = struct {
    name: []const u8,
    parse: Extension.FormParser,
    /// Which positions are code, where macros expand: the VALUEs of a
    /// CONFIG and the body of a spec or an invariant, and nothing else
    /// (dfull design §6).
    syntax: Extension.Syntax,
};

pub const heads = [_]Head{
    .{ .name = "defspec", .parse = parseSpec, .syntax = .{ .list = &.{
        .items = &.{ .raw, .raw, .raw, config_syntax, .raw },
        .rest = .code,
    } } },
    .{ .name = "defsuite", .parse = parseSuite, .syntax = .{ .list = &.{
        .items = &.{ .raw, .raw, .raw, .raw },
        .keywords = &.{.{ .name = "config", .value = config_syntax }},
    } } },
    .{ .name = "definvariant", .parse = parseInvariant, .syntax = .{ .list = &.{
        .items = &.{ .raw, .raw, .raw },
        .rest = .code,
    } } },
    .{ .name = "defcontract", .parse = parseLater, .syntax = .raw },
    .{ .name = "defstate", .parse = parseLater, .syntax = .raw },
};

/// A CONFIG. DFL reads a PATH with dots in it as several symbols
/// (`pathLength`), so what is code in a `(PATH VALUE)` is all but the first:
/// those after it start with a dot, and name no macro. That leaves the
/// `(PATH VALUE)` itself code, a call of what PATH names: `code` says it is
/// none.
const config_syntax: Extension.Syntax = .{ .list = &.{ .rest = .{ .list = &.{ .items = &.{.raw}, .rest = .code } } } };

/// The forms in `top`, a top-level form, where macros expand, when it is one
/// of `heads`; else null. They are the code positions of `heads`, told one by
/// one, as a `Syntax` cannot say that a list with code in it is no call. A
/// form of a later phase has none.
pub fn code(a: std.mem.Allocator, top: *const Form) error{OutOfMemory}!?[]const *const Form {
    const items = FormParser.plainList(top) orelse return null;
    var out: std.ArrayList(*const Form) = .empty;
    if (isHead(items, "defspec")) {
        if (items.len > 3) try appendValues(a, &items[3], &out);
        if (items.len > 5) for (items[5..]) |*item| try out.append(a, item);
    } else if (isHead(items, "defsuite")) {
        if (items.len > 4) for (items[4 .. items.len - 1], items[5..]) |*option, *value| {
            if (option.data == .keyword and std.mem.eql(u8, option.data.keyword, "config")) try appendValues(a, value, &out);
        };
    } else if (isHead(items, "definvariant")) {
        if (items.len > 3) for (items[3..]) |*item| try out.append(a, item);
    } else if (!isHead(items, "defcontract") and !isHead(items, "defstate")) return null;
    return out.items;
}

/// Whether `items`, those of a list, start with the symbol `name`, which may
/// be a word of DFL's own.
pub fn isHead(items: []const Form, name: []const u8) bool {
    return items.len > 0 and items[0].data == .symbol and std.mem.eql(u8, items[0].data.symbol, name);
}

/// The items after the head of `form`, when it is a list headed by `head`.
pub fn partsOf(form: *const Form, head: []const u8) ?[]const Form {
    const items = FormParser.plainList(form) orelse return null;
    return if (isHead(items, head)) items[1..] else null;
}

/// Whether `x` and `y` may be what two expansions of one macro call gave:
/// they are the same but for their spans, their literals and the number a
/// name ends with. dfull numbers the names it makes (`gensym`), and a macro
/// may write the place of its call, which is not the same in both.
pub fn same(x: *const Form, y: *const Form) bool {
    if (std.meta.activeTag(x.data) != std.meta.activeTag(y.data)) return false;
    const xs, const ys = switch (x.data) {
        .symbol => |name| return std.mem.eql(u8, std.mem.trimEnd(u8, name, digits), std.mem.trimEnd(u8, y.data.symbol, digits)),
        .keyword => |name| return std.mem.eql(u8, name, y.data.keyword),
        .list => |l| lists: {
            const other = y.data.list;
            if (l.sugar != other.sugar or !std.mem.eql(u8, l.prefix, other.prefix)) return false;
            break :lists .{ l.items, other.items };
        },
        .bracket => |items| .{ items, y.data.bracket },
        else => return true,
    };
    if (xs.len != ys.len) return false;
    for (xs, ys) |*a, *b| if (!same(a, b)) return false;
    return true;
}

const digits = "0123456789";

/// Append to `out` the VALUEs of `config`, a CONFIG.
fn appendValues(a: std.mem.Allocator, config: *const Form, out: *std.ArrayList(*const Form)) !void {
    for (FormParser.plainList(config) orelse return) |*entry| {
        const parts = FormParser.plainList(entry) orelse continue;
        for (parts[pathLength(parts)..]) |*part| try out.append(a, part);
    }
}

/// `form`, one of `heads` in a `progn` a macro made, with all of it that is
/// no code (`code`) wrapped, whatever is wrong with it: the parser tells
/// that. Null when it is wrapped. There DFL walks the whole form as code, as
/// it asks for the raw positions of a top-level form alone; `Reading` takes
/// the wrapping off.
pub fn wrapRaw(a: std.mem.Allocator, form: *const Form) error{OutOfMemory}!?Form {
    const items = FormParser.plainList(form) orelse return null;
    if (items.len < 2 or isWrapped(&items[1])) return null;
    const parts = (try code(a, form)) orelse return null;
    const out = try a.dupe(Form, items);
    for (items[1..], out[1..]) |*item, *to| to.* = try wrapped(a, item, parts);
    var copy = form.*;
    copy.data.list.items = out;
    return copy;
}

/// `form` with each largest form in it that holds none of `parts` wrapped.
fn wrapped(a: std.mem.Allocator, form: *const Form, parts: []const *const Form) error{OutOfMemory}!Form {
    for (parts) |part| if (part == form) return form.*;
    const items = FormParser.plainList(form) orelse return wrap(a, form);
    const out = try a.alloc(Form, items.len);
    var raw = true;
    for (items, out) |*item, *to| {
        to.* = try wrapped(a, item, parts);
        raw = raw and isWrapped(to);
    }
    if (raw) return wrap(a, form);
    var copy = form.*;
    copy.data.list.items = out;
    return copy;
}

/// A keyword no file can have: it has a space. Behind it brackets are no
/// type's either, so what is wrapped never reads as a call's.
const wrapping = "raw syntax";

/// `form` in brackets, which hold no code, behind the keyword `wrapping`.
fn wrap(a: std.mem.Allocator, form: *const Form) !Form {
    const mark: Form = .{ .span = form.span, .data = .{ .keyword = wrapping } };
    return .{ .span = form.span, .data = .{ .bracket = try a.dupe(Form, &.{ mark, form.* }) } };
}

fn isWrapped(form: *const Form) bool {
    if (form.data != .bracket or form.data.bracket.len == 0) return false;
    const mark = form.data.bracket[0];
    return mark.data == .keyword and std.mem.eql(u8, mark.data.keyword, wrapping);
}

/// `form` without the wrappings in it.
fn unwrapped(a: std.mem.Allocator, form: *const Form) error{OutOfMemory}!Form {
    if (isWrapped(form)) return form.data.bracket[1];
    const items = FormParser.plainList(form) orelse return form.*;
    const out = try a.alloc(Form, items.len);
    for (items, out) |*item, *to| to.* = try unwrapped(a, item);
    var copy = form.*;
    copy.data.list.items = out;
    return copy;
}

/// How many of `parts`, the items of a `(PATH VALUE)`, are its PATH: a
/// symbol, a word of DFL's own such as `when` too, and each `.NAME` after it,
/// which DFL reads as a symbol of its own; no VALUE is one. 0 when there is
/// no PATH.
fn pathLength(parts: []const Form) usize {
    var n: usize = 0;
    while (n < parts.len and parts[n].data == .symbol and (parts[n].data.symbol[0] == '.') == (n > 0)) n += 1;
    return n;
}

/// A top-level form of a later phase (§13).
fn parseLater(_: ?*anyopaque, p: *FormParser, form: *const Form) error{OutOfMemory}!Extension.ParsedForm {
    return .{ .err = try report(p, FormParser.headSpan(form), "`{s}` comes with KWSPEC's phase 2d", .{headOf(form)}) };
}

/// Report an error at `span`; its node. `FormParser.report` leaves out a
/// second error at one span, and all that a macro made has its call's.
fn report(p: *FormParser, span: Span, comptime fmt: []const u8, args: anytype) !Node {
    try p.errors.append(p.allocator, .{ .span = span, .message = try p.allocator.print(fmt, args) });
    return lastError(p);
}

fn lastError(p: *const FormParser) Node {
    const last = p.errors.items[p.errors.items.len - 1];
    return .{ .err = .{ .msg = last.message, .start = last.span.start, .end = last.span.end } };
}

fn parseSpec(_: ?*anyopaque, p: *FormParser, form: *const Form) error{OutOfMemory}!Extension.ParsedForm {
    var r: Reading = try .init(p, form);
    const spec = r.spec() catch |err| switch (err) {
        error.Refused => return .{ .err = lastError(r.p) },
        error.OutOfMemory => |e| return e,
    };
    return r.payload(spec);
}

fn parseSuite(_: ?*anyopaque, p: *FormParser, form: *const Form) error{OutOfMemory}!Extension.ParsedForm {
    var r: Reading = try .init(p, form);
    const suite = r.suite() catch |err| switch (err) {
        error.Refused => return .{ .err = lastError(r.p) },
        error.OutOfMemory => |e| return e,
    };
    return r.payload(suite);
}

fn parseInvariant(_: ?*anyopaque, p: *FormParser, form: *const Form) error{OutOfMemory}!Extension.ParsedForm {
    var r: Reading = try .init(p, form);
    const invariant = r.invariant() catch |err| switch (err) {
        error.Refused => return .{ .err = lastError(r.p) },
        error.OutOfMemory => |e| return e,
    };
    return r.payload(invariant);
}

fn headOf(form: *const Form) []const u8 {
    return FormParser.plainList(form).?[0].data.symbol;
}

/// Reads one form. `Refused` is an item without which the rest cannot be
/// read; after an error that leaves the rest readable the reading goes on,
/// so that each is reported. Either refuses the form.
const Reading = struct {
    p: *FormParser,
    form: *const Form,
    items: []const Form,
    /// The form's name, once read.
    name: []const u8 = "",
    /// How many errors the file had before the form's.
    errors_before: usize,

    const Error = error{ OutOfMemory, Refused };

    fn init(p: *FormParser, form: *const Form) !Reading {
        const plain = try p.allocator.create(Form);
        plain.* = try unwrapped(p.allocator, form);
        return .{ .p = p, .form = plain, .items = FormParser.plainList(plain).?, .errors_before = p.errors.items.len };
    }

    fn payload(r: *Reading, read: Payload) !Extension.ParsedForm {
        if (r.p.errors.items.len > r.errors_before) return .{ .err = lastError(r.p) };
        const out = try r.p.allocator.create(Payload);
        out.* = read;
        return .{ .payload = out };
    }

    /// Report an error at `span`: "in defspec NAME: ...".
    fn wrong(r: *Reading, span: Span, comptime fmt: []const u8, args: anytype) !void {
        const text = try r.p.allocator.print(fmt, args);
        const space = if (r.name.len > 0) " " else "";
        _ = try report(r.p, span, "in {s}{s}{s}: {s}", .{ headOf(r.form), space, r.name, text });
    }

    /// Report that `what` was expected at the item `i` of `list`.
    fn expected(r: *Reading, list: *const Form, i: usize, what: []const u8) Error {
        const items = FormParser.plainList(list).?;
        if (i < items.len) {
            try r.wrong(FormParser.headSpan(&items[i]), "expected {s}, found {s}", .{ what, try r.p.describe(&items[i]) });
        } else {
            try r.wrong(try r.p.closeOf(list), "expected {s}, found the end of the form", .{what});
        }
        return error.Refused;
    }

    fn readName(r: *Reading, what: []const u8) Error!void {
        const written = if (r.items.len > 1) FormParser.plainSymbol(&r.items[1]) else null;
        if (written == null or std.mem.findScalar(u8, written.?, ':') != null) return r.expected(r.form, 1, what);
        r.name = written.?;
    }

    fn docstring(r: *Reading, i: usize) Error!*const Form {
        if (i >= r.items.len or r.items[i].data != .string) return r.expected(r.form, i, "the docstring");
        return &r.items[i];
    }

    fn spec(r: *Reading) Error!Payload {
        try r.readName("the spec's name, a symbol without a module's path");
        const written = (if (r.items.len > 2) FormParser.plainList(&r.items[2]) else null) orelse
            return r.expected(r.form, 2, "the arglist, a list of (NAME TYPE)");
        const args = try r.arguments(written);
        if (r.items.len <= 3) return r.expected(r.form, 3, "the CONFIG, a list of (PATH VALUE)");
        const settings = try r.config(r.form, 3);
        const doc = try r.docstring(4);

        // What `(kwspec:body FORM...)` expands to (src/kwspec.dfl), around
        // the body: `ex` is the executor the body forms name. A spec with
        // no form (§4.8 allows it) has the body `nil`.
        const b: Builder = .{ .a = r.p.allocator, .at = FormParser.headSpan(r.form) };
        const ex = b.symbol("ex");
        const with = [_]Form{
            b.symbol("with"),
            b.symbol("depth%"),
            b.symbol("u32"),
            try b.list(&.{ b.symbol("kwspec:executor:depth"), ex }),
            .{ .span = b.at, .data = .{ .keyword = "all" } },
            try b.list(&.{ b.symbol("nothrow"), try b.list(&.{ b.symbol("kwspec::leave"), ex }) }),
            try b.list(&.{ b.symbol("declare"), try b.list(&.{ b.symbol("ignore"), b.symbol("depth%") }) }),
        };
        const none = [_]Form{.{ .span = b.at, .data = .nil }};
        const forms: []const Form = if (r.items.len > 5) r.items[5..] else &none;
        const body = try b.list(&.{
            b.symbol("let"),
            try b.list(&.{try b.list(&.{ ex, b.symbol("kwspec:executor"), try b.list(&.{ b.symbol("kwspec::enter"), ex }) })}),
            try b.list(try std.mem.concat(b.a, Form, &.{ &with, forms })),
        });
        const names = try b.a.alloc(Form, args.len);
        for (names, args) |*name, arg| name.* = b.symbol(arg.name);
        const params = try b.list(try std.mem.concat(b.a, Form, &.{ &.{try b.list(&.{ ex, b.symbol("kwspec:executor") })}, written }));
        // An argument may be there for the CONFIG alone, or for the body.
        const declared: ?Form = if (args.len == 0) null else try b.list(&.{
            b.symbol("declare"),
            try b.list(try std.mem.concat(b.a, Form, &.{ &.{b.symbol("ignorable")}, names })),
        });
        return .{
            .name = r.name,
            .module = r.p.module_name,
            .file = r.sourcePath(),
            .function = try r.named(r.name, params, doc, declared, body),
            .configure = try r.configure(b, r.items[2], names, doc, declared),
            .entry = try r.runs(b, params, names, doc),
            .what = .{ .spec = .{ .config = settings, .args = args } },
        };
    }

    fn invariant(r: *Reading) Error!Payload {
        try r.readName("the invariant's name, a symbol without a module's path");
        const doc = try r.docstring(2);
        if (r.items.len <= 3) return r.expected(r.form, 3, "the form that checks it");
        if (r.items.len > 4) return r.expected(r.form, 4, "the end of the form");
        const b: Builder = .{ .a = r.p.allocator, .at = FormParser.headSpan(r.form) };
        const ex = b.symbol("ex");
        const nil: Form = .{ .span = b.at, .data = .nil };
        const rewriter: Rewriter = try .init(r.p, r.name, &r.items[3]);
        // Bound again to be ignorable: a FORM may have no body form in it.
        const body = try b.list(&.{
            b.symbol("let"),
            try b.list(&.{try b.list(&.{ ex, b.symbol("kwspec:executor"), ex })}),
            try b.list(&.{ b.symbol("declare"), try b.list(&.{ b.symbol("ignorable"), ex }) }),
            try rewriter.rewrite(&r.items[3], nil),
            nil,
        });
        const params = try b.list(&.{try b.list(&.{ ex, b.symbol("kwspec:executor") })});
        return .{
            .name = r.name,
            .module = r.p.module_name,
            .file = r.sourcePath(),
            .function = try r.named(r.name, params, doc, null, body),
            .configure = .{ .nil = .{} },
            .entry = try r.runs(b, params, &.{}, doc),
            .what = .invariant,
        };
    }

    /// What the registry calls, `names` the ARGs that `params` has:
    /// `(defun NAME%run PARAMS (catch (progn (kwspec::traced) (NAME ex ARG...) #t) (#t (progn (kwspec::raised ex) #f))))`.
    fn runs(r: *Reading, b: Builder, params: Form, names: []const Form, doc: *const Form) Error!Node {
        const run = try b.list(&.{
            b.symbol("catch"),
            try b.list(&.{ b.symbol("progn"), try b.list(&.{b.symbol("kwspec::traced")}), try b.list(try std.mem.concat(b.a, Form, &.{ &.{ r.items[1], b.symbol("ex") }, names })), b.boolean(true) }),
            try b.list(&.{ b.boolean(true), try b.list(&.{ b.symbol("progn"), try b.list(&.{ b.symbol("kwspec::raised"), b.symbol("ex") }), b.boolean(false) }) }),
        });
        return r.named(try b.a.print("{s}%run", .{r.name}), params, doc, null, run);
    }

    /// The arguments of a spec, `written` in its arglist. Every one is
    /// generated, so none is optional.
    fn arguments(r: *Reading, written: []const Form) Error![]const Arg {
        const out = try r.p.allocator.alloc(Arg, written.len);
        var whole = true;
        for (written, out, 0..) |*item, *arg, i| {
            const parts = FormParser.plainList(item) orelse &.{};
            const name = if (parts.len == 2) FormParser.plainSymbol(&parts[0]) else null;
            arg.* = .{ .name = name orelse "", .loc = r.p.locOf(item) };
            if (name == null or std.mem.findScalar(u8, name.?, ':') != null) {
                whole = false;
                try r.wrong(FormParser.headSpan(item), "expected an argument, (NAME TYPE), found {s}", .{try r.p.describe(item)});
                // An `&optional`: what follows is written as it wants.
                if (item.data == .symbol and std.mem.startsWith(u8, item.data.symbol, "&")) return error.Refused;
                continue;
            }
            if (std.mem.eql(u8, name.?, "ex")) {
                whole = false;
                try r.wrong(FormParser.headSpan(item), "the argument `ex` has the name of the executor the body forms use", .{});
            }
            for (out[0..i], written[0..i]) |other, *first| {
                if (!std.mem.eql(u8, other.name, name.?)) continue;
                whole = false;
                try r.wrong(FormParser.headSpan(item), "the argument `{s}` is given twice, first at line {d}", .{ name.?, first.span.line });
                break;
            }
        }
        // Refused now: the functions made of it would report it again.
        return if (whole) out else error.Refused;
    }

    /// `(defun NAME%config PARAMS (catch (NAME%settings ARG...) (#t nil)))`,
    /// `names` the ARGs that `params` has.
    fn configure(r: *Reading, b: Builder, params: Form, names: []const Form, doc: *const Form, declared: ?Form) Error!Node {
        const body = try b.list(&.{
            b.symbol("catch"),
            try b.list(try std.mem.concat(b.a, Form, &.{ &.{b.symbol(try b.a.print("{s}%settings", .{r.name}))}, names })),
            try b.list(&.{ b.boolean(true), .{ .span = b.at, .data = .nil } }),
        });
        return r.named(try b.a.print("{s}%config", .{r.name}), params, doc, declared, body);
    }

    fn suite(r: *Reading) Error!Payload {
        try r.readName("the suite's name, a symbol without a module's path");
        const bindings = (if (r.items.len > 2) FormParser.plainList(&r.items[2]) else null) orelse
            return r.expected(r.form, 2, "the bindings, a list of " ++ binding_text);
        const b: Builder = .{ .a = r.p.allocator, .at = FormParser.headSpan(r.form) };
        const out = b.symbol("out");
        // (let ((out (list kwspec:channel) nil)) (push-back out CHANNEL)... out)
        var body: std.ArrayList(Form) = .empty;
        try body.appendSlice(b.a, &.{
            b.symbol("let"),
            try b.list(&.{try b.list(&.{ out, try b.list(&.{ b.symbol("list"), b.symbol("kwspec:channel") }), .{ .span = b.at, .data = .nil } })}),
        });
        var channels: std.ArrayList(Channel) = .empty;
        for (bindings, 0..) |*binding, i| {
            const bound = r.channel(binding, bindings[0..i]) catch |err| switch (err) {
                // The next binding can be read all the same.
                error.Refused => continue,
                error.OutOfMemory => |e| return e,
            };
            try channels.append(b.a, bound);
            try body.append(b.a, try b.list(&.{ b.symbol("push-back"), out, try b.list(&.{
                b.symbol("kwspec:make-channel"), try b.string(bound.name), try b.string(@tagName(bound.driver)), try b.string(bound.mount), try b.string(bound.upstream),
            }) }));
        }
        try body.append(b.a, out);
        const doc = try r.docstring(3);
        var chosen = try r.options();
        chosen.channels = channels.items;
        if (!chosen.integration) for (channels.items) |c| {
            if (c.upstream_at) |at| try r.wrong(at, "the channel `{s}` has an `:upstream`, which only an `:integration` suite may have", .{c.name});
        };
        const args = b.symbol("args");
        const params = try b.list(&.{try b.list(&.{ args, try b.list(&.{ b.symbol("list"), b.symbol("string") }) })});
        return .{
            .name = r.name,
            .module = r.p.module_name,
            .file = r.sourcePath(),
            .function = try r.named(r.name, try b.list(&.{}), doc, null, try b.list(body.items)),
            .configure = try r.configure(b, try b.list(&.{}), &.{}, doc, null),
            .entry = try r.named("main", params, doc, null, args),
            .what = .{ .suite = chosen },
        };
    }

    /// The path of the file, relative to its package's sources.
    fn sourcePath(r: *const Reading) []const u8 {
        const expansion = r.p.expansion orelse return r.p.source_name;
        return expansion.pathOf(r.p.module_name, r.p.source_name);
    }

    /// The `defun` of the name `name` with `params`, `doc`, the declaration
    /// `declared` and `body`; what is wrong in it is reported as in any
    /// function's, and refuses the form.
    fn named(r: *Reading, name: []const u8, params: Form, doc: *const Form, declared: ?Form, body: Form) !Node {
        var defun = r.form.*;
        const written: Form = .{ .span = r.items[1].span, .data = .{ .symbol = name } };
        defun.data.list.items = try std.mem.concat(r.p.allocator, Form, &.{
            &.{ r.items[0], written, params, doc.* }, if (declared) |d| &.{d} else &.{}, &.{body},
        });
        return r.p.parseDefunShape(&defun);
    }

    /// The CONFIG at the item `i` of `list`.
    fn config(r: *Reading, list: *const Form, i: usize) Error![]Setting {
        const item = &FormParser.plainList(list).?[i];
        const entries = FormParser.plainList(item) orelse return r.expected(list, i, "a CONFIG, a list of (PATH VALUE)");
        const out = try r.p.allocator.alloc(Setting, entries.len);
        for (entries, out, 0..) |*entry, *setting, n| {
            setting.path = "";
            const parts = FormParser.plainList(entry) orelse &.{};
            const segments = pathLength(parts);
            // A keyword is no VALUE: DFL reads it and the form after it as
            // an argument of a call.
            if (segments == 0 or parts.len == segments or parts[segments].data == .keyword) {
                try r.wrong(FormParser.headSpan(entry), "expected a (PATH VALUE), found {s}", .{try r.p.describe(entry)});
                continue;
            }
            var path: std.ArrayList(u8) = .empty;
            for (parts[0..segments]) |*segment| try path.appendSlice(r.p.allocator, segment.data.symbol);
            for (out[0..n], entries[0..n]) |other, *first| {
                if (!std.mem.eql(u8, other.path, path.items)) continue;
                try r.wrong(FormParser.headSpan(&parts[0]), "the PATH `{s}` is set twice, first at line {d}", .{ path.items, first.span.line });
                break;
            }
            // One expression, which may be two forms: `function NAME`.
            var at = segments;
            const errors_before = r.p.errors.items.len;
            const value = try r.p.parseExpression(entry, parts, &at, "a CONFIG");
            setting.* = .{ .path = path.items, .value = value, .loc = r.p.locOf(&parts[segments]) };
            if (at < parts.len and r.p.errors.items.len == errors_before)
                try r.wrong(FormParser.headSpan(&parts[at]), "expected the end of the (PATH VALUE), found {s}", .{try r.p.describe(&parts[at])});
        }
        return out;
    }

    const binding_text = "(CHANNEL :real | :inverted | :injected [:driver D] [:mount \"M\"] [:upstream URL])";

    /// The channel `binding` binds (§4.3); `before`, the bindings before it.
    fn channel(r: *Reading, binding: *const Form, before: []const Form) Error!Channel {
        const parts = FormParser.plainList(binding) orelse {
            try r.wrong(FormParser.headSpan(binding), "expected a binding, " ++ binding_text ++ ", found {s}", .{try r.p.describe(binding)});
            return error.Refused;
        };
        const channel_name = (if (parts.len > 0) FormParser.plainSymbol(&parts[0]) else null) orelse
            return r.expected(binding, 0, "the channel's name");
        for (before) |*other| {
            const first = FormParser.plainList(other) orelse continue;
            if (first.len == 0 or !std.mem.eql(u8, FormParser.plainSymbol(&first[0]) orelse continue, channel_name)) continue;
            try r.wrong(FormParser.headSpan(&parts[0]), "the channel `{s}` is bound twice, first at line {d}", .{ channel_name, first[0].span.line });
            break;
        }
        const bound = (if (parts.len > 1 and parts[1].data == .keyword) std.meta.stringToEnum(Binding, parts[1].data.keyword) else null) orelse
            return r.expected(binding, 1, "how the channel is bound, :real, :inverted or :injected");

        var driver: ?Driver = null;
        var mount: ?[]const u8 = null;
        var upstream: []const u8 = "";
        var upstream_at: ?Span = null;
        var i: usize = 2;
        while (i < parts.len) : (i += 2) {
            const option = if (parts[i].data == .keyword) parts[i].data.keyword else "";
            if (std.mem.eql(u8, option, "upstream")) {
                if (upstream_at != null) try r.twice(&parts[i]);
                upstream_at = FormParser.headSpan(&parts[i]);
                if (i + 1 >= parts.len or parts[i + 1].data != .string or !isOrigin(parts[i + 1].data.string.value))
                    return r.expected(binding, i + 1, "the upstream's origin, a string \"http://HOST[:PORT]\" or \"https://HOST[:PORT]\"");
                upstream = parts[i + 1].data.string.value;
            } else if (std.mem.eql(u8, option, "driver")) {
                if (driver != null) try r.twice(&parts[i]);
                driver = (if (i + 1 < parts.len and parts[i + 1].data == .symbol) std.meta.stringToEnum(Driver, parts[i + 1].data.symbol) else null) orelse
                    return r.expected(binding, i + 1, "a driver, " ++ driver_names);
            } else if (std.mem.eql(u8, option, "mount")) {
                if (mount != null) try r.twice(&parts[i]);
                if (i + 1 >= parts.len or parts[i + 1].data != .string or parts[i + 1].data.string.value.len == 0) return r.expected(binding, i + 1, "the mount's name, a string");
                mount = parts[i + 1].data.string.value;
            } else return r.expected(binding, i, ":driver, :mount, :upstream or the end of the binding");
        }
        const taken = driver orelse std.meta.stringToEnum(Driver, channel_name) orelse {
            try r.wrong(FormParser.headSpan(&parts[0]), "the channel `{s}` is named after no driver: give it one, :driver " ++ driver_names, .{channel_name});
            return error.Refused;
        };
        if (bound != taken.binding()) try r.wrong(FormParser.headSpan(&parts[1]), "the driver {s} takes :{s}, not :{s}", .{ @tagName(taken), @tagName(taken.binding()), @tagName(bound) });
        if (upstream_at) |at| if (taken != .@"http-client") try r.wrong(at, "`:upstream` is for a channel of the driver http-client, and that of `{s}` is {s}", .{ channel_name, @tagName(taken) });
        return .{ .name = channel_name, .driver = taken, .mount = mount orelse channel_name, .upstream = upstream, .upstream_at = upstream_at };
    }

    /// Whether `url` says where an upstream is and nothing else, as what a
    /// request is for stays the SUT's (§10.1).
    fn isOrigin(url: []const u8) bool {
        const uri = std.Uri.parse(url) catch return false;
        if (!std.mem.eql(u8, uri.scheme, "http") and !std.mem.eql(u8, uri.scheme, "https")) return false;
        if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null) return false;
        const path = switch (uri.path) {
            .raw, .percent_encoded => |text| text,
        };
        var host: [std.Io.net.HostName.max_len]u8 = undefined;
        _ = std.Io.net.HostName.fromUri(uri, &host) catch return false;
        return uri.port != 0 and (path.len == 0 or std.mem.eql(u8, path, "/"));
    }

    /// The options of a `defsuite`, its items after the docstring.
    fn options(r: *Reading) Error!Suite {
        const Option = enum { holdout, integration, cases, @"report-holdout", @"report-integration", config };
        const all = ":holdout, :integration, :cases, :report-holdout, :report-integration, :config";
        var out: Suite = .{};
        var given: std.EnumSet(Option) = .empty;
        // Where the two are that want another option, which may come later.
        var of_holdout: ?*const Form = null;
        var of_integration: ?*const Form = null;
        var i: usize = 4;
        while (i < r.items.len) : (i += 1) {
            const item = &r.items[i];
            const option = (if (item.data == .keyword) std.meta.stringToEnum(Option, item.data.keyword) else null) orelse
                return r.expected(r.form, i, "an option, " ++ all);
            if (given.contains(option)) try r.twice(item);
            given.insert(option);
            switch (option) {
                .holdout => out.holdout = true,
                .integration => out.integration = true,
                .cases => {
                    i += 1;
                    const n = if (i < r.items.len and r.items[i].data == .integer) std.fmt.parseInt(u32, r.items[i].data.integer, 10) catch 0 else 0;
                    if (n == 0) return r.expected(r.form, i, "how many cases a spec has, a positive integer");
                    out.cases = n;
                },
                .@"report-integration" => {
                    of_integration = item;
                    i += 1;
                    out.report_integration = (if (i < r.items.len and r.items[i].data == .symbol) std.meta.stringToEnum(ReportIntegration, r.items[i].data.symbol) else null) orelse
                        return r.expected(r.form, i, "what is reported of an integration suite, full, count or none");
                },
                .@"report-holdout" => {
                    of_holdout = item;
                    i += 1;
                    out.report_holdout = (if (i < r.items.len and r.items[i].data == .symbol) std.meta.stringToEnum(ReportHoldout, r.items[i].data.symbol) else null) orelse
                        return r.expected(r.form, i, "what is reported of a hold-out suite, count or none");
                },
                .config => {
                    i += 1;
                    if (i >= r.items.len) return r.expected(r.form, i, "a CONFIG, a list of (PATH VALUE)");
                    out.config = try r.config(r.form, i);
                },
            }
        }
        if (of_holdout) |item| if (!out.holdout) try r.wrong(FormParser.headSpan(item), "`:report-holdout` is for a suite that is :holdout, and this one is not", .{});
        if (of_integration) |item| if (!out.integration) try r.wrong(FormParser.headSpan(item), "`:report-integration` is for a suite that is :integration, and this one is not", .{});
        return out;
    }

    fn twice(r: *Reading, option: *const Form) !void {
        try r.wrong(FormParser.headSpan(option), "`:{s}` is given twice", .{option.data.keyword});
    }
};

/// The calls in the functions of `spec` that give on its arguments: that of
/// NAME%settings in `configure`, and that of NAME in `runs`.
pub fn givesArguments(spec: *Payload) [2]*dfl.Parser.FunctionCallNode {
    const configured = spec.configure.function_definition.body[0].catch_form.expr;
    const run = spec.entry.function_definition.body[0].catch_form.expr;
    return .{ &configured.function_call, &run.progn.body[1].function_call };
}

/// Makes the forms a lowering adds, each at `at`.
pub const Builder = struct {
    a: std.mem.Allocator,
    at: Span,

    pub fn symbol(b: Builder, text: []const u8) Form {
        return .{ .span = b.at, .data = .{ .symbol = text } };
    }

    fn boolean(b: Builder, value: bool) Form {
        return .{ .span = b.at, .data = .{ .boolean = value } };
    }

    pub fn integer(b: Builder, digits_: []const u8) Form {
        return .{ .span = b.at, .data = .{ .integer = digits_ } };
    }

    fn string(b: Builder, value: []const u8) !Form {
        return .{ .span = b.at, .data = .{ .string = .{ .value = value, .raw = try b.a.print("\"{s}\"", .{value}) } } };
    }

    pub fn list(b: Builder, items: []const Form) !Form {
        return .{ .span = b.at, .data = .{ .list = .{ .items = try b.a.dupe(Form, items) } } };
    }
};
