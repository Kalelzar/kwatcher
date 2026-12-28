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

//! Refuses a spec whose body reaches `net` in another way than through
//! kwspec's externs that wait (KWSPEC design §3.2), at the call.
//!
//! Those externs declare `net`, and so each function that waits has it: the
//! effects DFL inferred do not say which `net` is the spec's own. They are
//! inferred here once more, as if the externs that wait had none; what still
//! has `net` then reaches it otherwise, by whatever name or function value.

const std = @import("std");
const dfl = @import("dfl");
const Checker = dfl.Typecheck.Checker;
const Effects = dfl.Builtins.Effects;
const EffectSet = dfl.Builtins.EffectSet;
const EnvObject = dfl.Resolver.Resolver.Environment.EnvObject;

/// The externs that wait (src/kwspec/host.dfl).
const waiting = [_][]const u8{ "kwspec:host:send", "kwspec:host:await", "kwspec:host:await-all", "kwspec:host:end" };

/// Report each place in the bodies of `specs`, the functions of the specs of
/// the program, that reaches `net` but through `waiting`. DFL's check takes the
/// name of a function (`#'f`) for a call of it, its inference does not: a spec
/// that has no such `net` by the latter has no error.
pub fn check(pipeline: *dfl.Extension.Pipeline, specs: []const *EnvObject) !void {
    const resolver = pipeline.resolver orelse return;
    const checker = pipeline.checker orelse return;
    const a = pipeline.allocator;
    // The program is emitted by the effects it has.
    const functions = checker.function_effects;
    const methods = checker.method_effects;
    defer checker.function_effects = functions;
    defer checker.method_effects = methods;
    checker.function_effects = try functions.clone(checker.allocator);
    checker.method_effects = try methods.clone(checker.allocator);
    try inferWithoutWaiting(checker, resolver);

    const allowed: EffectSet = .{ .effects = Effects.all.without(.{ .net = true }) };
    // Each is held to this itself: one that uses another says nothing of it.
    const names = try a.alloc(u64, specs.len);
    for (specs, names) |spec, *id| id.* = spec.function.name;
    for (specs) |spec| {
        if (!checker.effectsOf(spec).net) continue;
        _ = try checker.checkEffectsBeside(spec, allowed, "a spec's body may have net only through kwspec's forms that wait", &.{}, names, .effect_not_allowed);
    }
}

/// Infer the effects of each function that has `net` again, as DFL's checker
/// does (its `inferEffects`): the least fixpoint, from no effect at all.
fn inferWithoutWaiting(checker: *Checker, resolver: *dfl.Resolver.Resolver) !void {
    const Again = struct {
        function: *const EnvObject,
        effects: *EffectSet,
    };
    var again: std.ArrayList(Again) = .empty;
    for (resolver.root.functions.items) |object| {
        if (object.* != .function) continue;
        const effects = checker.function_effects.getPtr(object.function.signature) orelse continue;
        if (!effects.effects.net) continue;
        if (object.function.extern_effects != null) {
            const name = resolver.source.function_table.get(object.function.name);
            for (waiting) |waits| if (std.mem.eql(u8, name, waits)) {
                effects.* = .{};
            };
            continue;
        }
        try again.append(checker.allocator, .{ .function = object, .effects = effects });
    }
    var methods = checker.method_effects.iterator();
    while (methods.next()) |method| {
        if (method.value_ptr.effects.net) try again.append(checker.allocator, .{ .function = method.key_ptr.*, .effects = method.value_ptr });
    }
    for (again.items) |one| one.effects.* = .{};
    var changed = true;
    while (changed) {
        changed = false;
        for (again.items) |one| {
            var found = one.effects.*;
            for (one.function.function.body.items) |node| found = try .join(checker.allocator, found, try checker.nodeEffectSet(node));
            for (one.function.function.signature.function.args.items) |arg| {
                if (arg.default) |default| found = try .join(checker.allocator, found, try checker.nodeEffectSet(default));
            }
            if (found.eql(one.effects.*)) continue;
            one.effects.* = found;
            changed = true;
        }
    }
}
