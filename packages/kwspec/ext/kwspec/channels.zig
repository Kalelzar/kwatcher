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

//! What the extension reads in the expanded body of a spec (KWSPEC design
//! §4.3, §6.5): the body forms by what their macros expand to
//! (src/kwspec.dfl), which is a contract between the two.
//!
//! - Each channel a form names must be bound by the suite, and that of an
//!   `on` by a driver that takes what it answers with, and with an upstream
//!   when that is a `(passthrough)`. One that answers as a contract does needs
//!   a channel of the contract's family on which the SUT asks (§13.3). This
//!   holds for an invariant's forms too, as invariant.zig writes them.
//! - A `(passthrough :capture NAME)` is for an `:integration` suite.
//! - A `verify` (use.zig) sends on the channel it gives, or on the only one of
//!   the suite that takes the contract's request (§13.3), which is written in
//!   here.
//! - Each `send`, `await`, `await-all` and `verify` is given the `on`s that come after
//!   it in its body or in one around it, for the report of a request that
//!   waits. A body is what binds `ex`, which is what ends a handler (§6.4;
//!   handlers.zig, which comes first, gives each form that ends one its own).
//!   One in another branch of an `if`, a `cond`, a `typecase` or a `catch`
//!   does not come after it: only one of the two runs.

const std = @import("std");
const dfl = @import("dfl");
const form = @import("form.zig");
const Parser = dfl.Parser;
const Node = Parser.Node;
const Module = dfl.Resolver.PreparedModule;

/// The calls that wait, and where each takes the `on`s after it.
const waiting_calls = [_][]const u8{ "send-message", "await-records", "await-all-records", "verify-contract" };
const later_param = 2;
const verify_channel = 3;

/// A form that waits, and the `on`s found after it, a line each:
/// `CHANNEL FILE:LINE`.
const Waiting = struct { call: *Parser.FunctionCallNode, later: std.ArrayList(u8) = .empty };

const unknown_channel: dfl.Resolver.Diagnostic.Kind = .{ .extension = &.{ .name = "unknown_channel", .description = "the suite has no channel" } };
const no_answer: dfl.Resolver.Diagnostic.Kind = .{ .extension = &.{ .name = "no_answer", .description = "no `on` may answer the channel" } };
const no_upstream: dfl.Resolver.Diagnostic.Kind = .{ .extension = &.{ .name = "no_upstream", .description = "a `(passthrough)` has no upstream on the channel" } };
const no_capture: dfl.Resolver.Diagnostic.Kind = .{ .extension = &.{ .name = "no_capture", .description = "a `:capture` is only for an `:integration` suite" } };
const no_channel: dfl.Resolver.Diagnostic.Kind = .{ .extension = &.{ .name = "no_channel", .description = "a `verify` with no channel to send on, of the contract" } };

const Walk = struct {
    a: std.mem.Allocator,
    module: *Module,
    suite: *const form.Payload,
    /// The form the walk is in.
    of: *const form.Payload,
    refused: std.ArrayList(form.Refused) = .empty,
    /// Those an `on` the walk comes to may come after.
    waiting: std.ArrayList(Waiting) = .empty,
    /// The first of `waiting` in the body the walk is in.
    body_start: usize = 0,
    /// The contracts that the `on` the walk is in answers by.
    agreed: std.ArrayList(*const form.Contract) = .empty,

    const Error = error{OutOfMemory};

    fn all(w: *Walk, nodes: []Node) Error!void {
        for (nodes) |*node| try w.walk(node);
    }

    /// One of the branches of a form, of which one runs: its forms that wait
    /// are set aside in `done`, out of reach of the `on`s of the others, for
    /// the form to put back after the last.
    fn branch(w: *Walk, nodes: []Node, done: *std.ArrayList(Waiting)) Error!void {
        const start = w.waiting.items.len;
        try w.all(nodes);
        try done.appendSlice(w.a, w.waiting.items[start..]);
        w.waiting.shrinkRetainingCapacity(start);
    }

    /// `node` and what it holds, in the order it runs.
    fn walk(w: *Walk, node: *Node) Error!void {
        switch (node.*) {
            .function_call => |*call| {
                try w.all(call.params);
                try w.read(call);
            },
            .let => |*let| {
                var binds_ex = false;
                for (let.bindings) |binding| {
                    try w.walk(binding.value);
                    const symbol = w.module.symbol_table.get(binding.name);
                    binds_ex = binds_ex or std.mem.eql(u8, symbol, "ex") or std.mem.endsWith(u8, symbol, ":ex");
                }
                const outer = w.body_start;
                if (binds_ex) w.body_start = w.waiting.items.len;
                try w.all(let.body);
                w.body_start = outer;
                for (let.cleanups) |cleanup| try w.walk(cleanup.value);
            },
            .lambda => |*lambda| try w.all(lambda.body),
            .progn => |*progn| try w.all(progn.body),
            .cond => |*cond| {
                var done: std.ArrayList(Waiting) = .empty;
                for (cond.conditions) |clause| {
                    try w.walk(clause.left);
                    try w.branch(clause.right[0..1], &done);
                }
                try w.waiting.appendSlice(w.a, done.items);
            },
            .cons => |*cons| {
                try w.walk(cons.left);
                try w.walk(cons.right);
            },
            .typecase => |*typecase| {
                try w.walk(typecase.subject);
                var done: std.ArrayList(Waiting) = .empty;
                for (typecase.clauses) |clause| try w.branch(clause.body, &done);
                try w.branch(typecase.default[0..1], &done);
                try w.waiting.appendSlice(w.a, done.items);
            },
            .catch_form => |*c| {
                try w.walk(c.expr);
                var done: std.ArrayList(Waiting) = .empty;
                for (c.clauses) |clause| try w.branch(clause.value[0..1], &done);
                try w.waiting.appendSlice(w.a, done.items);
            },
            .keyword_ref => |*keyword| try w.walk(keyword.value),
            else => {},
        }
    }

    /// What `call` says of a channel, when it is what a body form expands
    /// to.
    fn read(w: *Walk, call: *Parser.FunctionCallNode) Error!void {
        // What a `(contract NAME)` of an `on` comes to (use.zig).
        if (std.mem.eql(u8, w.module.function_table.get(call.name), "kwspec:contract:takes-p"))
            if (w.contractOf(w.of.answers, &call.params[0])) |contract| try w.agreed.append(w.a, contract);
        const name = functionOf(w.module, call) orelse return;
        // What an `on` holds was walked before it, and no `on` is in another.
        defer if (std.mem.eql(u8, name, "with-handler")) w.agreed.clearRetainingCapacity();
        for (waiting_calls) |waits| if (std.mem.eql(u8, name, waits)) try w.waiting.append(w.a, .{ .call = call });
        if (std.mem.eql(u8, name, "captured") and !w.suite.what.suite.integration and call.params.len > 1 and call.params[1] == .string)
            return w.refuse(call.loc, no_capture, call.params[1].string.value, try w.a.print("the suite '{s}' is none", .{w.suite.name}));
        if (std.mem.eql(u8, name, "verify-contract")) return w.chooseChannel(call);
        const at: usize = if (std.mem.eql(u8, name, "with-handler") or std.mem.eql(u8, name, "closed-channel") or std.mem.eql(u8, name, "matching"))
            2
        else if (std.mem.eql(u8, name, "send-message") or std.mem.eql(u8, name, "await-records"))
            3
        else if (std.mem.eql(u8, name, "clause-of"))
            1
        else
            return;
        if (at >= call.params.len or call.params[at] != .string) return;
        const channel = call.params[at].string.value;

        const bound = for (w.suite.what.suite.channels) |c| {
            if (std.mem.eql(u8, c.name, channel)) break c;
        } else return w.refuse(call.loc, unknown_channel, channel, try w.a.print("the suite '{s}' binds {s}", .{ w.suite.name, try w.channelNames() }));
        if (!std.mem.eql(u8, name, "with-handler")) return;
        if (call.params[3] != .string) return;
        for (w.agreed.items) |contract| {
            const asks: form.Driver = switch (contract.family) {
                .http => .@"http-client",
                .amqp => .amqp,
            };
            if (bound.driver != asks) return w.refuse(call.loc, no_answer, channel, try w.a.print("its driver is {t}, and a contract of the family {t} answers on a channel of the driver {t}, which is :inverted", .{ bound.driver, contract.family, asks }));
        }
        // To the host its response is one as another.
        if (std.mem.eql(u8, call.params[3].string.value, "contract")) call.params[3].string.value = if (bound.driver == .amqp) "reply" else "respond";
        const answers = call.params[3].string.value;
        const passes = std.mem.eql(u8, answers, "passthrough");
        const takes, const written = switch (bound.driver) {
            .@"http-client" => .{ if (passes or std.mem.eql(u8, answers, "respond-recorded")) answers else "respond", "`(respond STATUS BODY)`" },
            .amqp => .{ "reply", "`(reply PAYLOAD)`" },
            .http, .cron => return w.refuse(call.loc, no_answer, channel, try w.a.print("its driver is {s}, which takes no answer: an `on` is for a channel of the driver http-client or amqp", .{@tagName(bound.driver)})),
        };
        if (!std.mem.eql(u8, takes, answers)) return w.refuse(call.loc, no_answer, channel, try w.a.print("its driver is {s}, which takes {s} and no `{s}`", .{ @tagName(bound.driver), written, answers }));

        if (passes and bound.upstream.len == 0) return w.refuse(call.loc, no_upstream, channel, try w.a.print("the suite '{s}' binds it without an `:upstream`", .{w.suite.name}));

        // The place of the `on`, as its site has it: `FILE:LINE: (on ...)`.
        if (call.params[1] != .string) return;
        const site = call.params[1].string.value;
        const place = site[0 .. std.mem.find(u8, site, ": (on ") orelse site.len];
        for (w.waiting.items[w.body_start..]) |*waits| try waits.later.print(w.a, "{s} {s}\n", .{ channel, place });
    }

    /// The contract among `forms` that `value` is, a call of its
    /// `NAME%contract`.
    fn contractOf(w: *const Walk, forms: []const *form.Payload, value: *const Node) ?*const form.Contract {
        if (value.* != .function_call) return null;
        const name = std.mem.cutSuffix(u8, w.module.function_table.get(value.function_call.name), "%contract") orelse return null;
        return for (forms) |p| {
            if (p.what == .contract and std.mem.eql(u8, w.module.function_table.get(p.function.function_definition.name), name)) break &p.what.contract;
        } else null;
    }

    /// Give `call`, what a `verify` comes to, the channel it sends on: one of
    /// the driver http, or amqp, as the contract's family is. Of the driver
    /// http-client a channel is one the SUT asks on.
    fn chooseChannel(w: *Walk, call: *Parser.FunctionCallNode) Error!void {
        const given = call.params[verify_channel].string.value;
        const family = w.contractOf(w.of.verifies, &call.params[verify_channel + 1]).?.family;
        var able: std.ArrayList([]const u8) = .empty;
        var others: std.ArrayList([]const u8) = .empty;
        for (w.suite.what.suite.channels) |c| switch (c.driver) {
            .http, .amqp => {
                if ((c.driver == .amqp) != (family == .amqp)) continue;
                if (std.mem.eql(u8, c.name, given)) return;
                try able.append(w.a, c.name);
            },
            .@"http-client" => if (family == .http) try others.append(w.a, c.name),
            .cron => {},
        };
        const suite = w.suite.name;
        const takes = switch (able.items.len) {
            0 => try w.a.print("the suite '{s}' binds none of the family {t} that it can send on, {s}{s}", .{
                suite,
                family,
                if (family == .amqp) "one of the driver amqp" else "a :real one of the driver http",
                if (others.items.len == 0) "" else try w.a.print("; of the family it binds {s}, on which the SUT is the client", .{try w.listed(others.items)}),
            }),
            1 => try w.a.print("of the family {t} the suite '{s}' binds {s} that it can send on", .{ family, suite, able.items[0] }),
            else => try w.a.print("of the family {t} the suite '{s}' binds {s} that it can send on", .{ family, suite, try w.listed(able.items) }),
        };
        const contract = dfl.Resolver.lastComponent(w.module.function_table.get(call.params[verify_channel + 2].function_call.name));
        const detail = if (given.len > 0)
            try w.a.print("`{s}` is none it can send on: {s}", .{ given, takes })
        else switch (able.items.len) {
            0 => takes,
            1 => {
                call.params[verify_channel].string.value = able.items[0];
                return;
            },
            else => try w.a.print("{s}: name one, as in `(verify {s} :channel {s})`", .{ takes, contract, able.items[0] }),
        };
        return w.refuse(call.loc, no_channel, contract, detail);
    }

    fn refuse(w: *Walk, loc: Parser.SrcLoc, kind: dfl.Resolver.Diagnostic.Kind, channel: []const u8, detail: []const u8) Error!void {
        try w.refused.append(w.a, .{ .loc = loc, .problem = .{ .kind = kind, .name = channel, .detail = detail } });
    }

    fn channelNames(w: *Walk) Error![]const u8 {
        const channels = w.suite.what.suite.channels;
        if (channels.len == 0) return "no channel";
        const names = try w.a.alloc([]const u8, channels.len);
        for (names, channels) |*name, c| name.* = c.name;
        return w.listed(names);
    }

    /// "public, http-client and amqp".
    fn listed(w: *Walk, names: []const []const u8) Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (names, 0..) |name, i| {
            if (i > 0) try out.appendSlice(w.a, if (i + 1 == names.len) " and " else ", ");
            try out.appendSlice(w.a, name);
        }
        return out.items;
    }
};

/// The function of the module kwspec `call` calls, exported (`:`) or not
/// (`::`); null when it calls another's.
pub fn functionOf(module: *const Module, call: *const Parser.FunctionCallNode) ?[]const u8 {
    const written = module.function_table.get(call.name);
    const colon = std.mem.findScalarLast(u8, written, ':') orelse return null;
    if (!std.mem.eql(u8, std.mem.trimEnd(u8, written[0..colon], ":"), "kwspec")) return null;
    return written[colon + 1 ..];
}

/// Check the channels `spec`, or an invariant, names against those of
/// `suite`, and give each of its forms that wait the `on`s after it. What is
/// refused.
pub fn check(a: std.mem.Allocator, module: *Module, suite: *const form.Payload, spec: *form.Payload) ![]const form.Refused {
    var w: Walk = .{ .a = a, .module = module, .suite = suite, .of = spec };
    try w.all(spec.function.function_definition.body);
    // After the walk: it reads the calls it points at.
    for (w.waiting.items) |waits| {
        if (waits.later.items.len == 0 or later_param >= waits.call.params.len) continue;
        const given = &waits.call.params[later_param];
        if (given.* != .string) continue;
        given.string.value = waits.later.items;
    }
    return w.refused.items;
}
