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

const std = @import("std");
const metac = @import("kw-core").meta;
const PersistentAllocator = @import("kw-core").mem.PersistentAllocator;
const TaggedAllocator = @import("kw-core").mem.TaggedAllocator;
const klib = @import("klib");

const log = std.log.scoped(.action);

const dep = @import("kw-core").deps;
const server = @import("kw-core");
const route_metrics = server.route_metrics;
const Event = @import("kw-core").event.Event;
const EventProperties = @import("kw-core").event.Properties;

const meta = @import("kw-core").meta;
const shared = @import("kw-core").shared;
const MPMCQueue = @import("kw-core").queue.StaticStrict;

pub const kind = .action;
const Root = @This();

pub const Driver = shared.DriverBuilder(DriverBuilder, false);

pub fn DriverBuilder(
    comptime driver_key: anytype,
    comptime listen: bool,
    comptime _jobs: comptime_int,
    comptime _Routes: []const type,
    comptime ErrorHandler: type,
) *const fn (comptime u12) type {
    _ = listen;
    _ = ErrorHandler;
    const H = struct {
        pub fn ActionHandler(comptime block_start: u12) type {
            return struct {
                // TODO: This should inherit similar doccomments as amqp.
                // TODO: This needs sorting.
                pub const jobs = _jobs;
                pub const kind = Root.kind;
                pub const key = driver_key;
                pub const Routes = _Routes;
                pub const RouteKeys = shared.EnumerateRoutes(Routes);
                const RouteMetrics = route_metrics.Bindings(Routes, @tagName(key), &.{});
                pub const metrics_catalog = RouteMetrics.catalog;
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
                        route_metric_state: RouteMetrics = .{},

                        pub fn snapshotRouteMetrics(self: *const Self) ?RouteMetrics.Snapshot {
                            return self.route_metric_state.snapshot();
                        }

                        pub const accepts = server.genAccepts(ET, EventType);

                        pub const Scheduler = struct {
                            parent: *Self,

                            /// FIXME: The injector and correlation ids must be mandatory.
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
                                    .event_type = @field(ET, @tagName(key) ++ "_call"),
                                };

                                if (extra.inj) |inj| {
                                    const p = try inj.require(EventProperties);
                                    if (p.correlation_id.isUnset()) {
                                        log.err("scheduling an action from a handler without a correlation id (bug)", .{});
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

                            /// FIXME: The injector and correlation ids must be mandatory.
                            pub fn callLater(
                                self: @This(),
                                data: CallContext,
                                extra: struct { inj: ?*dep.DepCtx = null },
                            ) !E {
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
                                    .event_type = @field(ET, @tagName(key) ++ "_call"),
                                };

                                if (extra.inj) |inj| {
                                    const p = try inj.require(EventProperties);
                                    if (p.correlation_id.isUnset()) {
                                        log.err("scheduling an action from a handler without a correlation id (bug)", .{});
                                    }
                                    ev.properties.correlation_id = p.correlation_id;
                                }

                                return ev;
                            }

                            /// Runs the routed action synchronously on the
                            /// caller's thread, as its own correlation hop:
                            /// the caller's correlation is saved and restored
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
                                const result = self.parent.dispatch(data, inj, true);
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

                        fn dispatch(self: *Self, data: CallContext, inj: *dep.DepCtx, comptime stamp: bool) anyerror!void {
                            switch (data) {
                                inline else => |rctx, tag| {
                                    const i = comptime @backingInt(tag);
                                    const R = comptime Routes[i];
                                    if (comptime stamp) {
                                        _ = try server.event.stampRoute(inj, client_name, @tagName(Root.kind), @tagName(key), R.id);
                                    }
                                    try self.route_metric_state.call(i, self.io, R.call, .{ inj, rctx });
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
                            // The action driver never listens: it has no background loop.
                        }

                        pub fn stop(self: *@This()) void {
                            _ = self;
                        }

                        pub fn handle(self: *@This(), comptime ehint: ET, event: E, inj: *dep.DepCtx) anyerror!void {
                            const et: EventType = comptime @fromBackingInt(@intCast(@backingInt(ehint)));
                            const ev: EventValues = @field(event.event_data, @tagName(key));
                            switch (et) {
                                inline .call => try self.dispatch(ev.call, inj, true),
                            }
                        }
                    };
                }
            };
        }
    };

    return H.ActionHandler;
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
    return RouteWithMeta(HandlerFac, parsed_id, .{});
}

fn RouteWithMeta(comptime HandlerFac: anytype, comptime parsed_id: []const u8, comptime md: anytype) type {
    return struct {
        pub const Handler = HandlerFac(@This());
        pub const id = parsed_id;
        pub const metadata = md;
        pub const supports_route_metrics = true;

        pub const CallContext = Handler.CallContext;
        pub const Dependencies = Handler.Dependencies;
        pub const call = Handler.call;
        pub const name = Handler.name;

        pub fn getMeta(comptime T: type) ?T {
            inline for (md) |entry| {
                if (@TypeOf(entry) == T) return entry;
            }
            return null;
        }

        pub fn withMeta(comptime new_md: anytype) type {
            return RouteWithMeta(HandlerFac, parsed_id, new_md);
        }

        pub fn swap(comptime NextHandler: anytype) type {
            return RouteWithMeta(NextHandler, parsed_id, md);
        }

        pub fn wrap(comptime NextHandlerFac: anytype) type {
            return RouteWithMeta(NextHandlerFac(HandlerFac).make, parsed_id, md);
        }

        pub fn requires(comptime ct: anytype) void {
            if (comptime !meta.hasKey(CapabilityType, ct)) {
                @compileError(
                    "Required capability '" ++ @tagName(ct) ++ "' is not supported by ACTION routes.",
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
                inline .name => |n| RouteWithMeta(HandlerFac, n, md),
            };
        }

        pub fn query(comptime ct: anytype) @FieldType(
            Capability,
            @tagName(ct),
        ) {
            requires(ct);
            return switch (ct) {
                .name => id,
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
                const Return = klib.meta.Return(f);
                const Payload = switch (@typeInfo(Return)) {
                    .error_union => |eu| eu.payload,
                    else => Return,
                };
                if (Payload != void) @compileError(
                    "action: Route '" ++ fnname ++ "' must return void or !void; found " ++ @typeName(Return),
                );

                const fargs = metac.params(@TypeOf(f));
                for (fargs, 0..) |arg, i| {
                    if (arg.type == null) @compileError(std.fmt.comptimePrint(
                        "action: Route '{s}' parameter {d} must have an explicit type; anytype is not supported",
                        .{ fnname, i + 1 },
                    ));
                }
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
                                return allocator.print("action: {s}", .{fnname});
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
        .new(.action)
        .listen(false)
        .jobs(0)
        .routes(&.{})
        .build();

    @import("kw-core").driver.AssertDriver(Drv, .action);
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
        .new(.action)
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
    _ = Sch(.action);

    _ = E;
}

const TestRoutes = struct {
    pub fn ping(ctx: struct { i64 }) void {
        _ = ctx;
    }
};

const TestDriver = Driver
    .new(.action)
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
    try std.testing.expectEqual(@field(TestET, "action_call"), popped.event_type);
    const data = @field(popped.event_data, "action");
    try std.testing.expectEqual(@as(i64, 7), data.call.ping[0]);
}

test "callLater builds the event without queueing" {
    var h = TestHandler.init(std.testing.io);
    defer h.deinit(std.testing.allocator);

    const ev = try h.scheduler().callLater(.{ .ping = .{1} }, .{});
    try std.testing.expectEqual(@field(TestET, "action_call"), ev.event_type);
    const data = @field(ev.event_data, "action");
    try std.testing.expectEqual(@as(i64, 1), data.call.ping[0]);
}

test "action dispatch accepts a downstream metric without a driver-specific hook" {
    const Calls = struct {
        pub const definition: route_metrics.Definition = .{
            .name = "test_action_calls_total",
            .help = "Test action calls.",
            .kind = .counter,
            .unit = "calls",
        };
        pub const State = route_metrics.Counter;

        pub fn invoke(state: *State, _: std.Io, next: anytype, args: anytype) @TypeOf(next.call(args)) {
            state.add(1);
            return next.call(args);
        }
    };
    const timed = comptime route_metrics.Attach(From(TestRoutes), Calls);
    const routes = comptime &[_]type{
        timed[0].withMeta(.{}).mod(.{ .name = "untimed" }),
        timed[0],
        timed[0].mod(.{ .name = "pong" }),
    };
    const driver = comptime Driver.new(.action).listen(false).jobs(0).routes(routes).build();
    const registry = comptime server.DriverRegistry.new().client(.{ .name = "test" }).registerHandler(driver);
    const handlers = registry.Handlers(registry.EventList(), registry.EventValues());
    var h = handlers[1].init(std.testing.io);
    defer h.deinit(std.testing.allocator);

    const catalog = registry.drivers[1].metrics_catalog;
    try std.testing.expectEqualStrings("untimed", catalog[0].route_id);
    try std.testing.expectEqualStrings("action", catalog[0].driver_key);
    try std.testing.expectEqual(@as(usize, 0), catalog[0].metrics.len);
    try std.testing.expectEqualStrings("ping", catalog[1].route_id);
    try std.testing.expectEqualStrings(Calls.definition.name, catalog[1].metrics[0].name);
    try std.testing.expectEqualStrings("pong", catalog[2].route_id);
    try std.testing.expectEqualStrings(Calls.definition.name, catalog[2].metrics[0].name);

    var props: EventProperties = .{ .correlation_id = .newRoot(std.testing.io, 0, 123) };
    var io = std.testing.io;
    var binders = [_]dep.StaticBinder{
        .{ .ptr = &props, .tag = "all" },
        .{ .ptr = &io, .tag = "all" },
    };
    var inj: dep.DepCtx = .{ .cache = .empty, .static = &binders, .value = &.{} };
    defer inj.cache.deinit(std.testing.allocator);
    try inj.cache.put(std.testing.allocator, klib.meta.typeId(*EventProperties), .{ .static_ctx = 0 });
    try inj.cache.put(std.testing.allocator, klib.meta.typeId(std.Io), .{ .static_ctx = 1 });

    try h.handle(.action_call, try h.scheduler().callLater(.{ .untimed = .{1} }, .{}), &inj);
    try h.handle(.action_call, try h.scheduler().callLater(.{ .ping = .{1} }, .{}), &inj);
    const pong = try h.scheduler().callLater(.{ .pong = .{1} }, .{});
    try h.handle(.action_call, pong, &inj);
    try h.handle(.action_call, pong, &inj);
    if (server.route_metrics.enabled) {
        const samples = h.snapshotRouteMetrics().?;
        try std.testing.expectEqual(@as(usize, 0), samples[0].values.len);
        try std.testing.expectEqual(@as(u64, 1), samples[1].get(Calls));
        try std.testing.expectEqual(@as(u64, 2), samples[2].get(Calls));
    } else {
        try std.testing.expectEqual(null, h.snapshotRouteMetrics());
        try std.testing.expectEqual(@as(usize, 0), @sizeOf(@FieldType(handlers[1], "route_metric_state")));
    }
}

const ImmediateRoutes = struct {
    pub fn greet(ctx: struct { []const u8 }) !void {
        if (std.mem.eql(u8, ctx[0], "nobody")) return error.NobodyThere;
    }
};

test "callImmediate: the record has its own copy of the arguments and how the call went" {
    const driver = comptime Driver.new(.action).listen(false).jobs(0).routes(From(ImmediateRoutes)).build();
    const registry = comptime server.DriverRegistry.new().client(.{ .name = "test" }).registerHandler(driver);
    const ET = registry.EventList();
    const EV = registry.EventValues();
    const E = Event(ET, EV);
    const io = std.testing.io;

    var buf: [4]E = undefined;
    var occ: [4]MPMCQueue(E).Occupancy = undefined;
    var q = MPMCQueue(E).init(&buf, &occ);
    const handlers = registry.Handlers(ET, EV);
    var internal = handlers[0].init(io);
    internal.bind(&q);
    var h = handlers[1].init(io);
    var bridge = server.scheduler.SchedulerBridge(@TypeOf(internal.scheduler())){ .real = internal.scheduler() };

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const Ctx = struct {
        props: EventProperties = .{},
        shim: server.scheduler.InternalSchedulerShim,
        persistent: server.mem.PersistentAllocator,
        user: server.schema.UserInfo,
        io: std.Io,

        pub fn routeAllocator(self: *@This()) !TaggedAllocator {
            return self.persistent.suballocator("test:route");
        }
    };
    var ctx = Ctx{
        .shim = bridge.toShim(),
        .persistent = .init(io, std.testing.allocator),
        .user = .{ .hostname = "test", .username = "test", .id = "test", .allocator = std.testing.allocator },
        .io = io,
    };
    defer ctx.persistent.deinit();
    var hub_owner = server.mem.PersistentAllocator.init(io, arena.allocator());
    var hub = dep.DependencyContainer(struct {}).newBlank(io, registry, try hub_owner.suballocator("test")).static(.all, &ctx);
    var inj = try hub.compile(.action, .scoped, arena.allocator());
    try hub.prepare(&inj, .action, .scoped, arena.allocator());
    try hub.actualize(.action, .scoped, &inj);

    inline for (.{ .{ "somebody", null }, .{ "nobody", "NobodyThere" } }) |case| {
        const name, const err: ?[]const u8 = case;
        var arg: [name.len]u8 = name.*;
        const result = h.scheduler().callImmediate(.{ .greet = .{&arg} }, &inj);
        try std.testing.expectEqual(err != null, std.meta.isError(result));
        // The caller is done with it before the recorder comes round.
        @memset(&arg, '#');

        const payload = (try q.pop(io)).event_data.internal.record;
        const carried: *E = @ptrCast(@alignCast(payload.ptr));
        defer payload.allocator.destroy(carried);
        try std.testing.expectEqualStrings(name, carried.event_data.action.call.greet[0]);
        try std.testing.expect(carried.properties.timing.durationUs() != null);
        if (err) |e|
            try std.testing.expectEqualStrings(e, carried.properties.err.?)
        else
            try std.testing.expectEqual(null, carried.properties.err);
        try std.testing.expectEqual(null, ctx.props.err);
    }
}
