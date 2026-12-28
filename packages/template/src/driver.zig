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

//! Driver template — a minimal, non-listening kwatcher driver.
//!
//! To start a new driver, copy this folder and replace the name token everywhere
//! it appears (package name, module name, `kind`, `key`, the self-check below).
//! Replace both the lowercase token and the capitalized one (`PlaceholderHandler`):
//!
//!     cp -r packages/template packages/<driver>
//!     cd packages/<driver>
//!     rg -i "placeholder" --files-with-matches | xargs -L1 \
//!         sed -i -e 's/placeholder/<driver>/g' -e 's/Placeholder/<Driver>/g'
//!
//! The source file is intentionally named `driver.zig` (not `placeholder.zig`) so a
//! content-only `sed` never needs to rename a file.
//!
//! This template mirrors `packages/action` — the simplest reference driver: it never
//! listens (no background loop, `jobs(0)`) and needs no config. For a driver that runs a
//! background `watch` loop or reads config, see `packages/amqp` / `packages/http`. The
//! contract every driver must satisfy is enforced at comptime by
//! `packages/core/src/driver.zig` → `AssertDriver` (and checked in the `comptime` block
//! at the bottom of this file).

const std = @import("std");
const metac = @import("kw-core").meta;
const PersistentAllocator = @import("kw-core").mem.PersistentAllocator;
const TaggedAllocator = @import("kw-core").mem.TaggedAllocator;
const klib = @import("klib");

const log = std.log.scoped(.placeholder);

const dep = @import("kw-core").deps;
const server = @import("kw-core");
const Event = @import("kw-core").event.Event;
const EventProperties = @import("kw-core").event.Properties;

const meta = @import("kw-core").meta;
const shared = @import("kw-core").shared;
const MPMCQueue = @import("kw-core").queue.StaticStrict;

pub const kind = .placeholder;
const Root = @This();

pub const Driver = shared.DriverBuilder(DriverBuilder, false);

pub fn DriverBuilder(
    comptime driver_key: anytype,
    comptime listen: bool,
    comptime _jobs: comptime_int,
    comptime Routes: []const type,
    comptime ErrorHandler: type,
) *const fn (comptime u12) type {
    _ = listen;
    _ = ErrorHandler;
    const H = struct {
        pub fn PlaceholderHandler(comptime block_start: u12) type {
            return struct {
                pub const jobs = _jobs;
                pub const key = driver_key;
                pub const kind = Root.kind;
                pub const RouteKeys = shared.EnumerateRoutes(Routes);
                pub const CallContext = shared.UniteCallContext(Routes);
                pub const Dependencies = shared.MergeDeps(Routes, &.{*PersistentAllocator});
                pub const map = shared.RouteMap(Routes);

                pub const EventType = enum(u12) {
                    call = block_start,
                };

                pub const EventValues = union(EventType) {
                    call: CallContext,
                };

                pub inline fn __block_end() u12 {
                    comptime {
                        return block_start + meta.count(EventType);
                    }
                }

                pub fn Yield(comptime ET: type, comptime EV: type, comptime client_name: []const u8) type {
                    const E = Event(ET, EV);
                    return struct {
                        const Self = @This();

                        queue: ?*MPMCQueue(E) = null,
                        io: std.Io,

                        pub const accepts = server.genAccepts(ET, EventType);

                        pub const Scheduler = struct {
                            parent: *Self,

                            pub fn call(self: @This(), data: CallContext, extra: struct { inj: ?*dep.DepCtx = null }) !void {
                                const value = @unionInit(
                                    EV,
                                    @tagName(key),
                                    .{
                                        .call = data,
                                    },
                                );

                                var ev = E{
                                    .event_data = value,
                                    // The GLOBAL event enum: driver-local
                                    // event names are prefixed with the
                                    // driver key at registration.
                                    .event_type = @field(ET, @tagName(key) ++ "_call"),
                                };

                                if (extra.inj) |inj| {
                                    const p = try inj.require(EventProperties);
                                    if (p.correlation_id.isUnset()) {
                                        std.log.err("scheduling from a handler without a correlation id (bug)", .{});
                                    }
                                    ev.properties.correlation_id = p.correlation_id;
                                }

                                _ = self.parent.queue.?.tryPush(
                                    self.parent.io,
                                    ev,
                                    std.time.ns_per_ms * 1,
                                ) catch |e| switch (e) {
                                    error.WouldBlock => {
                                        @panic("Preemptive execution is not implemented!");
                                    },
                                    else => return e,
                                };
                            }

                            pub fn callLater(self: @This(), data: CallContext, extra: struct { inj: ?*dep.DepCtx = null }) !E {
                                _ = self;
                                const value = @unionInit(
                                    EV,
                                    @tagName(key),
                                    .{
                                        .call = data,
                                    },
                                );

                                var ev = E{
                                    .event_data = value,
                                    // The GLOBAL event enum: driver-local
                                    // event names are prefixed with the
                                    // driver key at registration.
                                    .event_type = @field(ET, @tagName(key) ++ "_call"),
                                };

                                if (extra.inj) |inj| {
                                    const p = try inj.require(EventProperties);
                                    if (p.correlation_id.isUnset()) {
                                        std.log.err("scheduling from a handler without a correlation id (bug)", .{});
                                    }
                                    ev.properties.correlation_id = p.correlation_id;
                                }

                                return ev;
                            }

                            /// Runs the route synchronously on the caller's
                            /// thread, as its own correlation hop: the
                            /// caller's correlation is saved and restored
                            /// around the call, and the hop is relayed to the
                            /// recorder through the internal driver's
                            /// `.record` event — the immediate path leaves
                            /// the same trace shape as the queued one.
                            pub fn callImmediate(self: @This(), data: CallContext, inj: *dep.DepCtx) anyerror!void {
                                const props = try inj.require(*EventProperties);
                                const saved = props.*;
                                defer props.* = saved;
                                props.beginDirect(self.parent.io);
                                // The stamp lands before the route runs
                                // (inside dispatch), so a failing route still
                                // gets its record — same as the queued path.
                                const result = dispatch(data, inj, true);
                                props.finish(self.parent.io, if (result) |_| null else |e| e);
                                const shim = try inj.require(server.scheduler.InternalSchedulerShim);
                                // A copy: the recorder gets to it when the
                                // caller's arguments may be gone.
                                const owner = try server.owned.Record.create(try (try inj.require(TaggedAllocator)).allocatorFor("callImmediate"));
                                const heap = heap: {
                                    errdefer owner.deinit();
                                    const heap = try owner.arena.allocator().create(E);
                                    heap.* = try self.callLater(try server.owned.clone(owner.arena.allocator(), data), .{ .inj = inj });
                                    heap.properties = props.*;
                                    break :heap heap;
                                };
                                shim.recordIndirect(@ptrCast(heap), .{ .allocator = owner.allocator() });
                                return result;
                            }
                        };

                        fn dispatch(data: CallContext, inj: *dep.DepCtx, comptime stamp: bool) anyerror!void {
                            switch (data) {
                                inline else => |rctx, tag| {
                                    const R = comptime Routes[@backingInt(tag)];
                                    if (comptime stamp) {
                                        _ = try server.event.stampRoute(inj, client_name, @tagName(Root.kind), @tagName(key), R.id);
                                    }
                                    try R.call(inj, rctx);
                                },
                            }
                        }

                        pub fn init(io: std.Io) @This() {
                            return .{ .io = io };
                        }

                        pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
                            _ = self;
                            _ = allocator;
                        }

                        pub fn bind(self: *@This(), queue: *MPMCQueue(E)) void {
                            self.queue = queue;
                        }

                        pub fn scheduler(self: *@This()) Scheduler {
                            return .{
                                .parent = self,
                            };
                        }

                        pub fn watch(
                            self: *@This(),
                            io: std.Io,
                            group: *std.Io.Group,
                            deps: anytype,
                            allocator: TaggedAllocator,
                        ) anyerror!void {
                            _ = self;
                            _ = io;
                            _ = group;
                            _ = deps;
                            _ = allocator;
                            // This template never listens: it has no background loop.
                        }

                        pub fn stop(self: *@This()) void {
                            _ = self;
                        }

                        pub fn handle(self: *@This(), comptime ehint: ET, event: E, inj: *dep.DepCtx) anyerror!void {
                            const et: EventType = comptime @fromBackingInt(@intCast(@backingInt(ehint)));
                            const ev: EventValues = @field(event.event_data, @tagName(key));
                            _ = self;

                            switch (et) {
                                inline .call => try dispatch(ev.call, inj, true),
                            }
                        }
                    };
                }
            };
        }
    };

    return H.PlaceholderHandler;
}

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

pub const CapabilityType = enum { name };

pub const Capability = union(CapabilityType) {
    name: []const u8,
};

pub fn RouteBase(comptime HandlerFac: anytype, comptime parsed_id: []const u8) type {
    return struct {
        pub const Handler = HandlerFac(@This());
        pub const id = parsed_id;

        pub const CallContext = Handler.CallContext;
        pub const Dependencies = Handler.Dependencies;
        pub const call = Handler.call;
        pub const name = Handler.name;

        pub fn swap(comptime NextHandler: anytype) type {
            return RouteBase(NextHandler, parsed_id);
        }

        pub fn wrap(comptime NextHandlerFac: anytype) type {
            return RouteBase(NextHandlerFac(HandlerFac).make, parsed_id);
        }

        pub fn requires(comptime ct: anytype) void {
            if (comptime !meta.hasKey(CapabilityType, ct)) {
                @compileError(
                    "Required capability '" ++ @tagName(ct) ++ "' is not supported by PLACEHOLDER routes.",
                );
            }
        }

        pub fn satisfies(comptime ct: anytype) bool {
            return meta.hasKey(CapabilityType, ct);
        }

        pub fn mod(
            comptime capability: Capability,
        ) type {
            return switch (capability) {
                inline .name => |n| RouteBase(HandlerFac, n),
            };
        }

        pub fn query(comptime ct: anytype) @FieldType(
            Capability,
            @tagName(ct),
        ) {
            requires(ct);
            return switch (ct) {
                .name => parsed_id,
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

                const fargs = metac.params(@TypeOf(f));
                const has_context = fargs.len > 0 and blk: {
                    const ti = @typeInfo(fargs[0].type.?);
                    switch (ti) {
                        .@"struct" => |s| break :blk s.is_tuple,
                        else => break :blk false,
                    }
                };

                const di_start_idx = if (has_context) 1 else 0;
                const __CallContext = if (has_context) fargs[0].type.? else struct {};

                const __Dependencies = blk: {
                    var deps: [fargs.len - di_start_idx]type = undefined;
                    for (fargs[di_start_idx..fargs.len], 0..) |a, i| {
                        deps[i] = a.type.?;
                    }
                    break :blk deps;
                };

                const H = struct {
                    pub fn make(comptime Base: type) type {
                        _ = Base;
                        return struct {
                            pub const CallContext = __CallContext;
                            pub const Dependencies = __Dependencies;

                            pub fn name(inj: *dep.DepCtx) ![]const u8 {
                                const allocator = (try inj.require(TaggedAllocator)).allocator();
                                return allocator.print("placeholder: {s}", .{fnname});
                            }

                            pub fn call(inj: *dep.DepCtx, context: CallContext) anyerror!void {
                                var args: std.meta.ArgsTuple(@TypeOf(f)) = undefined;

                                inline for (0..di_start_idx) |i| {
                                    args[i] = context;
                                }

                                inline for (di_start_idx..args.len) |i| {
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

                const RB = RouteBase(H.make, fnname);

                return self.extend(RB);
            }
        }
    };
}

comptime {
    const Drv = Driver
        .new(.placeholder)
        .listen(false)
        .jobs(0)
        .routes(&.{})
        .build();

    @import("kw-core").driver.AssertDriver(Drv, .placeholder);
}

// Ref all decls
comptime {
    const core = @import("kw-core");

    const Rs = struct {
        pub fn simple() void {}
        pub fn emptyParams(param: struct {}) void {
            _ = param;
        }
        pub fn params(param: struct { i64, u64 }) void {
            _ = param;
        }
        pub fn withDI(param: struct { i64, u64 }, dependency: i64) void {
            _ = param;
            _ = dependency;
        }
        pub fn onlyDI(dependency: i64) void {
            _ = dependency;
        }
    };

    const Rts = From(Rs);

    const R1 = Rts[0];
    R1.requires(.name);
    if (R1.satisfies(.nothing)) @compileError("BUG: Incorrect constraint return");
    const R2 = R1.mod(.{ .name = "new" });
    if (!std.mem.eql(u8, R2.query(.name), "new")) @compileError("BUG: Wrong name - " ++ R2.query(.name));

    const Drv = Driver
        .new(.placeholder)
        .listen(false)
        .jobs(0)
        .routes(Rts)
        .build();

    const Ds = core.driver.Drivers.new().client(.{ .name = "test" }).registerHandler(Drv);

    const ET = Ds.EventList();
    const EV = Ds.EventValues();
    const E = Event(ET, EV);

    _ = Ds.Handlers(ET, EV)[0];
    const Sch = Ds.SchedulerMap();
    _ = Sch(.placeholder);

    _ = E;
}

// The queued-path scheduler bodies are only compiled when instantiated; these
// tests exist so the `event_type` lookup against the GLOBAL event enum (the
// `<key>_call` prefixed form) can never silently rot again.
const TestRoutes = struct {
    pub fn ping(ctx: struct { i64 }) void {
        _ = ctx;
    }
};

const TestDriver = Driver
    .new(.placeholder)
    .listen(false)
    .jobs(0)
    .routes(From(TestRoutes))
    .build();

const TestRegistry = @import("kw-core").driver.Drivers.new().client(.{ .name = "test" }).registerHandler(TestDriver);
const TestET = TestRegistry.EventList();
const TestEV = TestRegistry.EventValues();
const TestHandler = TestRegistry.Handlers(TestET, TestEV)[1];
const TestEvent = Event(TestET, TestEV);

test "call pushes onto the bound queue with the driver-prefixed event type" {
    var h = TestHandler.init(std.testing.io);
    defer h.deinit(std.testing.allocator);

    var buf: [4]TestEvent = undefined;
    var occ: [4]MPMCQueue(TestEvent).Occupancy = undefined;
    var q = MPMCQueue(TestEvent).init(&buf, &occ);
    h.bind(&q);

    try h.scheduler().call(.{ .ping = .{7} }, .{});
    const popped = q.tryPop(std.testing.io, std.time.ns_per_ms).?;
    try std.testing.expectEqual(@field(TestET, "placeholder_call"), popped.event_type);
    const data = @field(popped.event_data, "placeholder");
    try std.testing.expectEqual(@as(i64, 7), data.call.ping[0]);
}

test "callLater builds the event without queueing" {
    var h = TestHandler.init(std.testing.io);
    defer h.deinit(std.testing.allocator);

    const ev = try h.scheduler().callLater(.{ .ping = .{1} }, .{});
    try std.testing.expectEqual(@field(TestET, "placeholder_call"), ev.event_type);
    const data = @field(ev.event_data, "placeholder");
    try std.testing.expectEqual(@as(i64, 1), data.call.ping[0]);
}
