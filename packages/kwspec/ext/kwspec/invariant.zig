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

//! What the body forms mean in a `definvariant` (KWSPEC design §6.9), which
//! looks at a spec's run once it is over. They have been expanded as in a
//! spec, so this rewrites the calls their macros expand to (src/kwspec.dfl),
//! a contract between the two:
//!
//! - an `await` waits for nothing, and its BODY runs for every record that
//!   matches (`eachMatch`);
//! - a `check` fails as the invariant's, of the record it is about;
//! - `send`, `on`, `closed`, `use`, `verify` and `await-all` are refused, and an
//!   `await`'s `:timeout`.
//!
//! None of the calls written here has an effect but `alloc`, and those they
//! replace have `io`: the effects of an invariant (extension.zig) so refuse
//! one that calls a spec, or a function that waits.

const std = @import("std");
const dfl = @import("dfl");
const form_ = @import("form.zig");
const Builder = form_.Builder;
const FormParser = dfl.FormParser;
const Form = dfl.Reader.Form;

/// The items of a call of `await-records`: the head, the executor, the site,
/// the later `on`s, the channel, the quantifier, its N, the timeout and the
/// predicate.
const await_items = 9;

const Refusal = struct { call: []const u8, why: []const u8 };
const refusals = [_]Refusal{
    .{ .call = "send-message", .why = "it has no `send`" },
    .{ .call = "with-handler", .why = "it has no `on`" },
    .{ .call = "closed-channel", .why = "it has no `closed`" },
    .{ .call = "%use", .why = "it has no `use`" },
    .{ .call = "%verify", .why = "it has no `verify`" },
    .{ .call = "await-all-records", .why = "it has no `await-all`; write an `await` for each clause" },
};

/// The function of the module kwspec that `form` calls.
fn called(form: *const Form) ?[]const u8 {
    const items = FormParser.plainList(form) orelse return null;
    const head = (if (items.len > 0) FormParser.plainSymbol(&items[0]) else null) orelse return null;
    const colon = std.mem.findScalarLast(u8, head, ':') orelse return null;
    // Exported (`:`) or not (`::`).
    return if (std.mem.eql(u8, std.mem.trimEnd(u8, head[0..colon], ":"), "kwspec")) head[colon + 1 ..] else null;
}

fn calls(form: *const Form, name: []const u8) bool {
    return std.mem.eql(u8, called(form) orelse return false, name);
}

pub const Rewriter = struct {
    p: *FormParser,
    /// The invariant's name, for the errors.
    name: []const u8,
    /// The names `eachMatch` binds around a BODY. An `await` in a BODY binds
    /// them again: what it reads of the one around it, it reads before.
    matches: []const u8,
    at: []const u8,
    record: []const u8,

    const Error = error{OutOfMemory};

    /// For the invariant `name`, whose expanded FORM is `form`.
    pub fn init(p: *FormParser, name: []const u8, form: *const Form) Error!Rewriter {
        return .{
            .p = p,
            .name = name,
            .matches = try fresh(p.allocator, form, "matching"),
            .at = try fresh(p.allocator, form, "at"),
            .record = try fresh(p.allocator, form, "about"),
        };
    }

    /// A name `PREFIX%N`, as dfull's `gensym` writes them, that `form` does
    /// not have: bound around a part of it, it takes the place of no name.
    fn fresh(a: std.mem.Allocator, form: *const Form, prefix: []const u8) Error![]const u8 {
        var n: usize = 0;
        while (true) : (n += 1) {
            const name = try a.print("{s}%{d}", .{ prefix, n });
            if (!mentions(form, name)) return name;
        }
    }

    pub fn mentions(form: *const Form, name: []const u8) bool {
        const items = switch (form.data) {
            .symbol => |s| return std.mem.eql(u8, s, name),
            .list => |l| l.items,
            .bracket => |items| items,
            else => return false,
        };
        for (items) |*item| if (mentions(item, name)) return true;
        return false;
    }

    /// `form`, in the body of an invariant. `about` is the record of the
    /// innermost `await` around it, nil outside one.
    pub fn rewrite(r: Rewriter, form: *const Form, about: Form) Error!Form {
        const items = switch (form.data) {
            .list => |l| if (l.sugar == .prefix) return form.* else l.items,
            else => return form.*,
        };
        if (called(form)) |name| {
            for (refusals) |refusal| if (std.mem.eql(u8, name, refusal.call)) {
                _ = try r.p.report(FormParser.headSpan(form), "in definvariant {s}: an invariant looks at a run that is over: {s}", .{ r.name, refusal.why });
                return form.*;
            };
            if (std.mem.eql(u8, name, "await-records")) return r.matching(form, about);
            if (std.mem.eql(u8, name, "check-failed")) {
                const b: Builder = .{ .a = r.p.allocator, .at = form.span };
                return b.list(try std.mem.concat(b.a, Form, &.{ &.{ b.symbol("kwspec::invariant-check-failed"), items[1], about }, items[2..] }));
            }
        }
        if (awaited(items)) |binding| return r.eachMatch(items, binding, about);
        const out = try r.p.allocator.alloc(Form, items.len);
        for (items, out) |*item, *to| to.* = try r.rewrite(item, about);
        var copy = form.*;
        copy.data.list.items = out;
        return copy;
    }

    /// The binding `(RAW TYPE (await-records ...))` of the `let` that an
    /// `await` with a BODY expands to, when `items` are its.
    fn awaited(items: []const Form) ?[]const Form {
        if (items.len < 3 or !form_.isHead(items, "let")) return null;
        const bindings = FormParser.plainList(&items[1]) orelse return null;
        if (bindings.len != 1) return null;
        const binding = FormParser.plainList(&bindings[0]) orelse return null;
        return if (binding.len == 3 and calls(&binding[2], "await-records")) binding else null;
    }

    /// `(kwspec::matching ex SITE CHANNEL QUANTIFIER N PREDICATE)`, the
    /// records an `await` is about.
    fn matching(r: Rewriter, form: *const Form, about: Form) Error!Form {
        const items = FormParser.plainList(form).?;
        std.debug.assert(items.len == await_items);
        if (items[7].data != .nil) _ = try r.p.report(FormParser.headSpan(form), "in definvariant {s}: an invariant looks at a run that is over: its `await` waits for nothing, and takes no :timeout", .{r.name});
        const b: Builder = .{ .a = r.p.allocator, .at = form.span };
        return b.list(&.{ b.symbol("kwspec::matching"), items[1], items[2], items[4], items[5], items[6], try r.rewrite(&items[8], about) });
    }

    /// The `let` of an `await`, `items`, whose `binding` is that of its
    /// record, for each record that matches:
    ///
    ///   (let ((MATCHES (list kwspec:record) (kwspec::matching ...))
    ///         (AT u64 0))
    ///     (while (< AT (length MATCHES))
    ///       (let ((RECORD kwspec:record (kwspec:held MATCHES AT)))
    ///         (declare (ignorable RECORD))
    ///         (setf AT (+| u64 AT 1))
    ///         (let ((RAW TYPE RECORD)) BODY... nil))))
    ///
    /// MATCHES, AT and RECORD are names the invariant does not have (`init`).
    /// It is no `foreach`, which would bind `it`: in the BODY of an `await`
    /// without a TYPE that is what it is around the `await`. The nil is there
    /// for a BODY that only raises: DFL emits no Zig that parses for a `while`
    /// whose body ends with a `let` that gives no value.
    fn eachMatch(r: Rewriter, items: []const Form, binding: []const Form, about: Form) Error!Form {
        const b: Builder = .{ .a = r.p.allocator, .at = items[0].span };
        const all = b.symbol(r.matches);
        const at = b.symbol(r.at);
        const record = b.symbol(r.record);
        const u64_ = b.symbol("u64");
        const body = try b.a.alloc(Form, items.len + 1);
        body[0] = items[0];
        body[1] = try b.list(&.{try b.list(&.{ binding[0], binding[1], record })});
        for (items[2..], body[2..items.len]) |*form, *to| to.* = try r.rewrite(form, record);
        body[items.len] = .{ .span = b.at, .data = .nil };
        return b.list(&.{
            b.symbol("let"),
            try b.list(&.{
                try b.list(&.{ all, try b.list(&.{ b.symbol("list"), b.symbol("kwspec:record") }), try r.matching(&binding[2], about) }),
                try b.list(&.{ at, u64_, b.integer("0") }),
            }),
            try b.list(&.{
                b.symbol("while"),
                try b.list(&.{ b.symbol("<"), at, try b.list(&.{ b.symbol("length"), all }) }),
                try b.list(&.{
                    b.symbol("let"),
                    try b.list(&.{try b.list(&.{ record, b.symbol("kwspec:record"), try b.list(&.{ b.symbol("kwspec:held"), all, at }) })}),
                    try b.list(&.{ b.symbol("declare"), try b.list(&.{ b.symbol("ignorable"), record }) }),
                    try b.list(&.{ b.symbol("setf"), at, try b.list(&.{ b.symbol("+|"), u64_, at, b.integer("1") }) }),
                    try b.list(body),
                }),
            }),
        });
    }
};
