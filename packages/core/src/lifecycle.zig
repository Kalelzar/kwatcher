// This file is part of the kwatcher project.
//
// Copyright (C) 2026 Borislav Atanasov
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

//! Lifecycle routes for the internal driver.
//!
//! Routes are named `"START @identifier"` or `"END @identifier"`.
//! START routes fan out exactly once, after all drivers are initialized.
//! END routes fan out exactly once when a shutdown is observed, before
//! the shutdown sequence tears anything down — every driver is still
//! live, so END routes can still publish and flush.
//!
//! Unlike other drivers there is no per-event payload: every handler
//! parameter is dependency-injected, and zero-parameter routes are legal.

const std = @import("std");
const metac = @import("utils/meta_compat.zig");
const PersistentAllocator = @import("mem/mem.zig").PersistentAllocator;
const klib = @import("klib");
const dep = @import("dep.zig");
// Named so the import stays reachable inside RouteBase, whose own `meta`
// decl (the route metadata) would shadow a plain `meta` import.
const meta_utils = @import("utils/meta.zig");

/// The point in the server's life a route is attached to.
pub const Phase = enum { start, end };

pub const CapabilityType = enum { name, phase };

pub const Capability = union(CapabilityType) { name: []const u8, phase: Phase };

pub const Meta = struct { raw: []const u8 };

/// Parse every fn declaration of `Container` into a lifecycle route.
pub fn From(comptime Container: type) []type {
    comptime {
        var rp = RouteParser(){ .routes = &.{} };
        for (std.meta.declarations(Container)) |d| {
            if (@typeInfo(@TypeOf(@field(Container, d))) != .@"fn") continue;
            rp = rp.parse(Container, d);
        }
        return rp.routes;
    }
}

/// Comptime-filter routes down to the ones attached to `phase`.
pub fn ForPhase(comptime phase: Phase, comptime Rs: []const type) []const type {
    const count = comptime blk: {
        var count = 0;
        for (Rs) |R| {
            if (R.phase == phase) count += 1;
        }
        break :blk count;
    };

    const Nrs = comptime blk: {
        var Nrs: [count]type = undefined;
        var i = 0;
        for (Rs) |R| {
            if (R.phase == phase) {
                Nrs[i] = R;
                i += 1;
            }
        }

        break :blk Nrs;
    };

    return &Nrs;
}

pub fn RouteBase(
    comptime HandlerFac: anytype,
    comptime parsed_id: []const u8,
    comptime _phase: Phase,
    comptime route_meta: Meta,
) type {
    return struct {
        pub const Handler = HandlerFac(@This());
        pub const id = parsed_id;
        pub const meta = route_meta;

        pub const CallContext = Handler.CallContext;
        pub const Dependencies = Handler.Dependencies;
        pub const call = Handler.call;
        pub const name = Handler.name;
        pub const phase: Phase = _phase;

        pub fn swap(comptime NextHandler: anytype) type {
            return RouteBase(NextHandler, parsed_id, phase, route_meta);
        }

        pub fn wrap(comptime NextHandlerFac: anytype) type {
            return RouteBase(NextHandlerFac(HandlerFac).make, parsed_id, phase, route_meta);
        }

        pub fn requires(comptime ct: anytype) void {
            if (comptime !meta_utils.hasKey(CapabilityType, ct)) {
                @compileError(
                    "Required capability '" ++ @tagName(ct) ++ "' is not supported by LIFECYCLE routes.",
                );
            }
        }

        pub fn satisfies(comptime ct: anytype) bool {
            return meta_utils.hasKey(CapabilityType, ct);
        }

        pub fn mod(
            comptime capability: Capability,
        ) type {
            return switch (capability) {
                inline .name => |n| RouteBase(HandlerFac, n, phase, route_meta),
                inline .phase => |n| RouteBase(HandlerFac, parsed_id, n, route_meta),
            };
        }

        pub fn query(comptime ct: anytype) @FieldType(
            Capability,
            @tagName(ct),
        ) {
            requires(ct);
            return switch (ct) {
                .name => parsed_id,
                .phase => phase,
                else => unreachable,
            };
        }
    };
}

pub fn RouteParser() type {
    return struct {
        routes: []type,

        fn extend(comptime self: @This(), comptime Other: type) @This() {
            comptime {
                const routes = blk: {
                    var routes: [self.routes.len + 1]type = undefined;
                    for (self.routes, 0..) |o, i| {
                        routes[i] = o;
                    }
                    routes[self.routes.len] = Other;
                    break :blk routes;
                };
                return .{
                    .routes = @constCast(&routes),
                };
            }
        }

        pub fn parse(
            comptime self: @This(),
            comptime Container: type,
            comptime fnname: []const u8,
        ) @This() {
            comptime {
                const f = @field(Container, fnname);

                var it = std.mem.splitScalar(u8, fnname, ' ');

                const phasename = it.next() orelse @compileError("lifecycle: Malformed lifecycle handler name. Expected 'PHASE @identifier', found ''");

                const raw_identifier = it.next() orelse @compileError("lifecycle: Malformed lifecycle handler name. Expected 'PHASE @identifier', found 'PHASE'");

                if (it.next() != null) {
                    @compileError("lifecycle: Malformed lifecycle handler name. Expected 'PHASE @identifier', found 'PHASE @identifier EXTRA...");
                }

                const phase: Phase = if (std.mem.eql(u8, phasename, "START"))
                    .start
                else if (std.mem.eql(u8, phasename, "END"))
                    .end
                else
                    @compileError("lifecycle: Expected PHASE to be 'START' or 'END': Found " ++ phasename);

                const identifier = blk: {
                    if (!std.mem.startsWith(u8, raw_identifier, "@")) {
                        @compileError("lifecycle: Expected identifier to begin with '@'. Found: " ++ raw_identifier[0..1]);
                    }

                    if (raw_identifier.len == 1) {
                        @compileError("lifecycle: Empty identifier");
                    }

                    break :blk raw_identifier[1..];
                };

                const fargs = metac.params(@TypeOf(f));

                // There is no per-event payload: every parameter is DI.
                const __Dependencies = blk: {
                    var deps: [fargs.len]type = undefined;
                    for (fargs, 0..) |a, i| {
                        deps[i] = a.type.?;
                    }
                    break :blk deps;
                };

                const H = struct {
                    pub fn make(comptime Base: type) type {
                        _ = Base;
                        return struct {
                            pub const CallContext = struct {};
                            pub const Dependencies = __Dependencies;

                            pub fn name(inj: *dep.DepCtx) ![]const u8 {
                                const allocator = try (try inj.require(*PersistentAllocator)).allocatorFor("internal:internal:" ++ identifier);
                                return allocator.print("lifecycle: {s}", .{fnname});
                            }

                            pub fn call(inj: *dep.DepCtx, context: CallContext) anyerror!void {
                                _ = context;
                                var args: std.meta.ArgsTuple(@TypeOf(f)) = undefined;

                                inline for (0..args.len) |i| {
                                    args[i] = try inj.require(@TypeOf(args[i]));
                                }
                                const maybe_result = @call(.auto, f, args);

                                switch (comptime @typeInfo(klib.meta.Return(f))) {
                                    .error_union => try maybe_result,
                                    else => {},
                                }
                            }
                        };
                    }
                };

                const RB = RouteBase(H.make, identifier, phase, .{ .raw = fnname });

                return self.extend(RB);
            }
        }
    };
}

// Ref all decls
comptime {
    const Rs = struct {
        pub fn @"START @hello"() void {}
        pub fn @"START @warm"(dependency: i64) void {
            _ = dependency;
        }
        pub fn @"END @bye"(inj: *dep.DepCtx) void {
            _ = inj;
        }
    };

    const Rts = From(Rs);

    if (Rts.len != 3) @compileError("BUG: Route count mismatch");

    const R1 = Rts[0];
    R1.requires(.name);
    R1.requires(.phase);
    if (R1.satisfies(.signal)) @compileError("BUG: Incorrect constraint return");
    if (R1.phase != .start) @compileError("BUG: Wrong phase");
    if (!std.mem.eql(u8, R1.id, "hello")) @compileError("BUG: Wrong id - " ++ R1.id);
    if (!std.mem.eql(u8, R1.meta.raw, "START @hello")) @compileError("BUG: Wrong meta.raw - " ++ R1.meta.raw);
    const R2 = R1.mod(.{ .name = "new" });
    if (!std.mem.eql(u8, R2.query(.name), "new")) @compileError("BUG: Wrong name - " ++ R2.query(.name));
    const R3 = R2.mod(.{ .phase = .end });
    if (R3.query(.phase) != .end) @compileError("BUG: Wrong phase through mod");
    if (!std.mem.eql(u8, R3.meta.raw, "START @hello")) @compileError("BUG: meta.raw lost through mod - " ++ R3.meta.raw);

    if (Rts[1].Dependencies.len != 1) @compileError("BUG: DI params not collected");
    if (Rts[0].Dependencies.len != 0) @compileError("BUG: Zero-arg route grew dependencies");

    if (ForPhase(.start, Rts).len != 2) @compileError("BUG: ForPhase(.start) filter miscounted");
    if (ForPhase(.end, Rts).len != 1) @compileError("BUG: ForPhase(.end) filter miscounted");
}
