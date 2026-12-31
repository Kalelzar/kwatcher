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

//! What a `defcontract` (KWSPEC design §13.2) lowers to. form.zig reads it,
//! and makes the functions that are the user's code: NAME, which makes
//! MESSAGE of the PARAMs, `NAME%holds`, PRED, and `NAME%given-K`. Here are
//! those made of the types and of the inverted MESSAGE, all of the contract's
//! own module, of the functions of src/kwspec/contract.dfl:
//!
//!   (NAME%contract)              the contract: its name, its hash, and the
//!                                functions below but the first two, and what
//!                                it names is (identity.zig)
//!   (NAME%payload PARAM)         the parameter that is the body as its text
//!   (NAME%parameter-K REQUEST)   the parameter K, read from a request or publish
//!   (NAME%matches REQUEST)       whether MESSAGE could have made that
//!   (NAME%check STATUS BODY)     what a response is to the contract
//!   (NAME%request SEED INDEX)    MESSAGE, of generated parameters
//!   (NAME%answer SEED INDEX)     a response, its payload generated
//!   NAME%generator-K             gen.zig's
//!
//! What depends on a type is provisional until stage 2, or, as what the user
//! writes calls no `NAME%parameter-K`, is not there before. Stage 2 first asks
//! gen.zig for a generator of each type: one it refuses is the one error then,
//! and not that DFL has no JSON for it either.
//!
//! A program needs no suite to have a contract: a spec library has none.

const std = @import("std");
const dfl = @import("dfl");
const form = @import("form.zig");
const gen = @import("gen.zig");
const identity = @import("identity.zig");
const Extension = dfl.Extension;
const Parser = dfl.Parser;
const Resolver = dfl.Resolver;
const Types = @import("check.zig").Types;
const Module = Resolver.PreparedModule;
const Env = Resolver.Resolver.Environment;
const Kind = Resolver.Diagnostic.Kind;

/// The modules whose functions the code made here calls.
pub const needed = [_][]const u8{ "kwspec", "kwspec:contract", "kwspec:gen", "kwspec:host", "std:json", "std:random" };

fn kind(comptime name: []const u8, comptime description: []const u8) Kind {
    return .{ .extension = &.{ .name = name, .description = description } };
}

const kinds = struct {
    const no_builder = kind("no_builder", "the MESSAGE of a contract calls what is no message builder:");
    const no_envelope = kind("no_envelope", "the ENVELOPE of a contract names what is none:");
    const nilable_part = kind("nilable_part", "a parameter that may be nil is a part of an AMQP message that may not:");
    const ungeneratable_parameter = kind("ungeneratable_parameter", "no value is generated for the parameter");
    const ungeneratable_response = kind("ungeneratable_response", "no value is generated for the response, a");
};

const Code = struct {
    a: std.mem.Allocator,
    module: *Module,
    p: *const form.Payload,
    loc: Parser.SrcLoc,
    /// The name of the function NAME, its module's path included.
    name: []const u8,

    fn init(a: std.mem.Allocator, module: *Module, p: *const form.Payload, loc: Parser.SrcLoc) Code {
        return .{ .a = a, .module = module, .p = p, .loc = loc, .name = module.function_table.get(p.function.function_definition.name) };
    }

    /// The function `NAME%WHAT`; `rest` is what follows its name.
    fn function(c: Code, what: []const u8, rest: []const u8) !Parser.FunctionDefinitionNode {
        return gen.definition(c.a, c.module, c.p.module, try c.a.print("(defun {s}%{s} {s})", .{ c.name, what, rest }), c.loc);
    }

    fn string(c: Code, bytes: []const u8) ![]const u8 {
        return dfl.Tokenizer.quoteString(c.a, bytes);
    }
};

/// Whether the parameter `k` is somewhere in the message, and where first.
pub fn placeOf(message: *const form.Message, k: usize) ?form.Message.Part {
    for (std.enums.values(form.Message.Part)) |part| {
        const value = message.parts.get(part);
        if (value == .param and value.param == k) return part;
    }
    return null;
}

/// What the matcher reads of the request `r` for `part`.
fn textOf(part: form.Message.Part) []const u8 {
    return switch (part) {
        inline else => |p| "(." ++ @tagName(p) ++ " r)",
    };
}

/// The function of kwspec:contract that reads a parameter from `part`, which is
/// nil when a request has no content type, or a publish no reply-to.
pub fn readerOf(part: form.Message.Part) []const u8 {
    return switch (part) {
        .@"content-type", .@"reply-to" => "header-of",
        .method, .exchange, .target, .body => "payload-of",
    };
}

/// `NAME%contract` of the contract `p`, whose types are `types` (identity.zig).
fn whole(c: Code, p: *const form.Payload, types: []const u8) !Parser.FunctionDefinitionNode {
    const contract = &p.what.contract;
    return c.function("contract", try c.a.print(
        \\() :returns kwspec:contract:contract
        \\  "The contract {0s}: generated by kwspec."
        \\  (kwspec:contract:make-contract :name "{0s}" :path "{2s}" :family "{5t}" :response {3s} :form "{1s}" :types {4s} :matches #'{2s}%matches :check #'{2s}%check :request #'{2s}%request :answer #'{2s}%answer)
    , .{ p.name, contract.hash, c.name, try c.string(contract.response), try c.string(types), contract.family }));
}

/// Add the functions of the contract `p`, the form `node`, before the program
/// is checked.
pub fn define(pipeline: *Extension.Pipeline, module: *Module, node: Parser.ExtensionNode, p: *const form.Payload) !void {
    const a = pipeline.allocator;
    const c: Code = .init(a, module, p, node.loc);
    const contract = &p.what.contract;
    if (contract.payload) |typed| {
        const payload = try c.function("payload",
            \\((x string)) "The parameter that is the body: generated by kwspec." (declare (ignore x)) (kwspec:contract:body-text "")
        );
        payload.arglist.arg[0].value.arg.type = typed.function_definition.arglist.arg[0].value.arg.type;
        try pipeline.emitProvisional(node, p.name, payload);
    }
    try pipeline.emitProvisional(node, p.name, try c.function("check",
        \\((status u16) (body string)) :returns kwspec:host:verdict "What a response is to the contract: generated by kwspec." (declare (ignore status body)) (kwspec:contract:unmet "" nil)
    ));
    try pipeline.emitProvisional(node, p.name, try c.function("request",
        \\((seed u64) (index u64)) :returns kwspec:host:message "The contract's message: generated by kwspec." (declare (ignore seed index)) (kwspec:contract:no-message)
    ));
    try pipeline.emitProvisional(node, p.name, try c.function("answer",
        \\((seed u64) (index u64)) :returns kwspec:host:response "A response of the contract's: generated by kwspec." (declare (ignore seed index)) (kwspec:answer 0 "")
    ));
    try pipeline.emitProvisional(node, p.name, try c.function("matches",
        \\((r kwspec:contract:request)) "Whether the contract's message could have made R: generated by kwspec." (declare (ignore r)) (kwspec:contract:whether #f)
    ));
    try pipeline.emitProvisional(node, p.name, try whole(c, p, ""));
}

/// `NAME%matches`: each part of a request against what the builder makes of
/// MESSAGE's arguments, its own defaults for those that are left out. The
/// parameters are of `types`.
fn matcher(c: Code, types: []const []const u8) !Parser.FunctionDefinitionNode {
    const message = &c.p.what.contract.message;
    var tests: std.ArrayList(u8) = .empty;
    for (std.enums.values(form.Message.Part)) |part| {
        const read = textOf(part);
        switch (message.parts.get(part)) {
            .unread => {},
            .wrong => try tests.appendSlice(c.a, " #f"),
            .nil => try tests.print(c.a, " (= {s} nil)", .{read}),
            .text => |text| switch (part) {
                .method, .exchange, .@"reply-to", .body => try tests.print(c.a, " (= {s} {s})", .{ read, try c.string(text) }),
                .target => try tests.print(c.a, " ({s} {s} {s})", .{ if (c.p.what.contract.family == .http) "kwspec:contract:same-target-p" else "=", read, try c.string(text) }),
                .@"content-type" => try tests.print(c.a, " (kwspec:contract:media-type-p {s} {s})", .{ read, try c.string(text) }),
            },
            .param => |k| {
                const first = placeOf(message, k).?;
                if (first == part)
                    try tests.print(c.a,
                        \\ (let ((read (kwspec:contract:reading {2s}) ({0s}%parameter-{1d} r))) (= (length (.values read)) 1))
                    , .{ c.name, k, types[k] })
                else if (part == .body)
                    try tests.print(c.a,
                        \\ (let ((read (kwspec:contract:reading {2s}) ({0s}%parameter-{1d} r)) (same bool #f)) (foreach (.values read) (setf same (= ({0s}%payload it) (.body r)))) same)
                    , .{ c.name, k, types[k] })
                else if (part == .@"reply-to")
                    // Without one a publish is none of the contract's.
                    try tests.print(c.a, " (= {s} {s})", .{ textOf(first), read })
                else
                    // Of one value, both parts are the same text.
                    try tests.print(c.a, " (= (or {s} \"\") (or {s} \"\"))", .{ textOf(first), read });
            },
        }
    }
    return c.function("matches", try c.a.print(
        \\((r kwspec:contract:request))
        \\  "Whether the contract's message could have made R: generated by kwspec."
        \\  (kwspec:contract:whether (and{s}))
    , .{tests.items}));
}

/// Report what MESSAGE and ENVELOPE of the contract `p` call, when it is not
/// what their names say: only now has DFL told what a name is.
pub fn checkNames(resolver: *Resolver.Resolver, p: *const form.Payload) !void {
    const contract = &p.what.contract;
    const message = &contract.message;
    if (calledBy(resolver, &p.function)) |called| if (!std.mem.eql(u8, called, message.builder))
        try resolver.ctx.diagFullAt(kinds.no_builder, .err, message.loc, message.written, "", try resolver.allocator.print("it is `{s}`; a MESSAGE calls {s}", .{ called, switch (contract.family) {
            .http => "get, post or request of kwspec:http",
            .amqp => "message of kwspec:amqp",
        } }));
    const envelope = if (contract.envelope) |*envelope| envelope else return;
    if (calledBy(resolver, envelope)) |called| if (!std.mem.eql(u8, called, "kwspec:http:status"))
        try resolver.ctx.diagFullAt(kinds.no_envelope, .err, contract.envelope_loc, called, "", "the envelope of a response of the family http is (http:status N), status of kwspec:http");
}

/// The name of the function that the one `definition` defines calls for its
/// value; null when it calls none, which DFL has an error for.
fn calledBy(resolver: *Resolver.Resolver, definition: *const Parser.Node) ?[]const u8 {
    const object = resolver.root.lookupFn(definition.function_definition.name) orelse return null;
    const value = dfl.Ir.IrNode.bodyValue(object.function.body.items, object.function.result) orelse return null;
    const tail = value.valueTail();
    if (tail.* != .call or tail.call.target.* != .function) return null;
    return resolver.source.function_table.get(tail.call.target.function.name);
}

/// Give the provisional functions of each contract their bodies, now that the
/// types are known; those of one with a type that has no generator keep them,
/// and it is reported.
pub fn generate(pipeline: *Extension.Pipeline, module: *Module, resolver: *Resolver.Resolver, checker: *dfl.Typecheck.Checker, node: Parser.ExtensionNode, p: *const form.Payload) !void {
    const a = pipeline.allocator;
    const c: Code = .init(a, module, p, node.loc);
    const contract = &p.what.contract;
    var g: gen.Generators = .{ .a = a, .module = module, .checker = checker, .home = p.module, .prefix = c.name, .loc = node.loc };
    const params = resolver.root.lookupFn(p.function.function_definition.name).?.function.signature.function.args.items;
    const payload = resolver.root.lookupFn(contract.holds.function_definition.name).?.function.signature.function.args.items[0].arg_type;

    // DFL takes a value that may be nil for a string, and the response to a
    // message without a reply-to is published nowhere.
    if (contract.family == .amqp) {
        const of_params: Types = .{ .a = a, .checker = checker };
        for (params, contract.params, 0..) |param, written, k| {
            const part = placeOf(&contract.message, k) orelse continue;
            if (part != .body and try of_params.mayBeNil(param.arg_type))
                try resolver.ctx.diagFullAt(kinds.nilable_part, .err, written.loc, written.name, "", try a.print("it is the {s}, a string", .{if (part == .target) "routing key" else @tagName(part)}));
        }
    }

    var generated = true;
    // `(aK TYPE VALUE)` for each parameter, and each aK.
    var bindings: std.ArrayList(u8) = .empty;
    var names: std.ArrayList(u8) = .empty;
    for (params, contract.params, 0..) |param, written, k| {
        const value = try valueOf(&g, param.arg_type, k) orelse {
            generated = false;
            try refuse(resolver, kinds.ungeneratable_parameter, written.loc, written.name, g.why);
            continue;
        };
        try bindings.print(a, " (a{d} {s} {s})", .{ k, try g.typeText(param.arg_type), value });
        try names.print(a, " a{d}", .{k});
    }
    const answer = try valueOf(&g, payload, 0) orelse {
        try refuse(resolver, kinds.ungeneratable_response, contract.type_loc, contract.type_text, g.why);
        return;
    };
    if (!generated) return;

    for (g.new.items) |generator| try pipeline.emit(node, p.name, .{ .function_definition = generator });
    const types = try a.alloc([]const u8, params.len);
    for (params, types, 0..) |param, *of_param, k| {
        const of = try g.typeText(param.arg_type);
        of_param.* = of;
        const part = placeOf(&contract.message, k) orelse continue;
        try pipeline.emit(node, p.name, .{ .function_definition = try c.function(try a.print("parameter-{d}", .{k}), try a.print(
            \\((r kwspec:contract:request)) :returns (kwspec:contract:reading {1s}) "A parameter of a request: generated by kwspec." (kwspec:contract:{0s} [{1s}] {2s})
        , .{ readerOf(part), of, textOf(part) })) });
    }
    if (contract.payload != null) try pipeline.finalise(node, p.name, try c.function("payload", try a.print(
        \\((x {0s})) "The parameter that is the body: generated by kwspec." (kwspec:contract:body-text (kwspec:contract:written [{0s}] x))
    , .{types[contract.message.parts.get(.body).param]})));
    try pipeline.finalise(node, p.name, try matcher(c, types));
    const made_of = try std.mem.concat(a, Parser.Node, &.{ &.{ p.function, contract.holds }, contract.given });
    const own = if (contract.payload != null) module.function_table.table.getIndex(try a.print("{s}%payload", .{c.name})) else null;
    try pipeline.finalise(node, p.name, try whole(c, p, try identity.of(&g, resolver, made_of, own)));
    const of_payload = try g.typeText(payload);
    try pipeline.finalise(node, p.name, try c.function("check", try a.print(
        \\((status u16) (body string)) :returns kwspec:host:verdict
        \\  "What a response is to the contract: generated by kwspec."
        \\  (let ((read (kwspec:contract:reading {0s}) (kwspec:contract:payload-of [{0s}] body))
        \\        (out kwspec:host:verdict (kwspec:contract:unmet {1s} (.failure read))))
        \\    (when (= status {2d}) (foreach (.values read) (setf out ({3s}%holds it))))
        \\    out)
    , .{ of_payload, try c.string(contract.type_text), contract.status, c.name })));
    try pipeline.finalise(node, p.name, try c.function("request", try a.print(
        \\((seed u64) (index u64)) :returns kwspec:host:message
        \\  "The contract's message: generated by kwspec."
        \\  (declare (ignorable index))
        \\  (let ((r std:random:rng (std:random:make seed)){s}) (declare (ignorable r)) ({s}{s}))
    , .{ bindings.items, c.name, names.items })));
    try pipeline.finalise(node, p.name, try c.function("answer", try a.print(
        \\((seed u64) (index u64)) :returns kwspec:host:response
        \\  "A response of the contract's: generated by kwspec."
        \\  (let ((r std:random:rng (std:random:make seed)) (x {0s} {1s})) (kwspec:answer {2d} (kwspec:contract:written [{0s}] x)))
    , .{ of_payload, answer, contract.status })));
}

/// The call that makes a value of `t` for the case `index`, the parameter `k`;
/// null when none is generated, as `g.why` says.
fn valueOf(g: *gen.Generators, t: *Env.EnvType, k: usize) !?[]const u8 {
    const generator = g.of(t, null) catch |err| return if (err == error.Refused) null else err;
    return try g.a.print("({s} r {s})", .{ generator, try g.startOf(t, try g.a.print("(kwspec:gen:argument index {d})", .{k})) });
}

fn refuse(resolver: *Resolver.Resolver, of: Kind, loc: Parser.SrcLoc, name: []const u8, why: []const u8) !void {
    const detail = try resolver.allocator.print("{s}; what a contract generates is " ++ gen.generated, .{why});
    try resolver.ctx.diagFullAt(of, .err, loc, name, "", detail);
}
