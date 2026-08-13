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
const event = @import("event.zig");
const MPMCQueue = @import("utils/queue.zig").StaticStrict;
const dep = @import("dep.zig");
const shared = @import("utils/shared.zig");
const lifecycle = @import("lifecycle.zig");

/// An always-enabled internal driver, closed over the app's lifecycle
/// routes (`"START @id"` / `"END @id"`, see `lifecycle.zig`).
/// Provides some server-side actions and generic capabilities.
/// Generally not useful in user code. If you find yourself here
/// know that you are knee-deep in the weeds.
pub fn InternalDriver(comptime _Routes: []const type) type {
    return struct {
        /// FIXME: Sort and document these.
        pub const key = .internal;
        pub const kind = .internal;
        pub const jobs = 0;
        pub const Routes = _Routes;
        pub const RouteKeys = shared.EnumerateRoutes(Routes);
        pub const Dependencies: []const type = shared.MergeDeps(Routes, &.{});
        pub const EventType = event.Base;
        pub const EventValues = event.BaseValues;

        // TODO: This needs to accept a DepHub.
        /// A concrete instance of the driver closed over
        /// the actual event set.
        pub fn Yield(comptime ET: type, comptime EV: type) type {
            const E = comptime event.Event(ET, EV);
            return struct {
                const Self = @This();
                /// The shared queue of the server.
                queue: ?*MPMCQueue(E) = null,
                should_run: bool = true,

                pub fn init() @This() {
                    return .{};
                }

                /// A scheduler that allows some server-specific actions to happen in library and/or user code.
                pub const Scheduler = struct {
                    parent: *Self,

                    /// Schedule a shutdown of the entire server.
                    // FIXME: The injector and the correlation_id should be required.
                    pub fn shutdown(self: @This(), extra: struct { inj: ?*dep.DepCtx = null }) !void {
                        if (!@atomicLoad(bool, &self.parent.should_run, .acquire)) return;

                        const value = @unionInit(
                            EV,
                            @tagName(key),
                            .{
                                .shutdown = .{},
                            },
                        );

                        var ev = E{
                            .event_data = value,
                            .event_type = .shutdown,
                        };

                        if (extra.inj) |inj| {
                            const p = try inj.require(event.Properties);
                            if (p.correlation_id.isUnset()) {
                                std.log.err("scheduling a shutdown from a handler without a correlation id (bug)", .{});
                            }
                            // FIXME: This should probably be a new hop.
                            ev.properties.correlation_id = p.correlation_id;
                        }

                        if (@cmpxchgStrong(bool, &self.parent.should_run, true, false, .seq_cst, .acquire)) |_| {
                            return;
                        }

                        _ = self.parent.queue.?.push(ev);
                    }

                    /// Pushes a prebuilt composed event onto the server queue.
                    /// Can fail if the queue is full.
                    /// This will never attempt preemptive execution.
                    pub fn enqueue(self: @This(), ev: E) !void {
                        _ = try self.parent.queue.?.tryPush(ev, std.time.ns_per_ms);
                    }

                    /// Enqueue a type-erased event onto the server queue.
                    /// Same as enqueue but resurrects the event type.
                    pub fn enqueueIndirect(
                        self: @This(),
                        ptr: *anyopaque,
                        extra: struct { allocator: std.mem.Allocator },
                    ) void {
                        const ev: *E = @ptrCast(@alignCast(ptr));
                        defer extra.allocator.destroy(ev);
                        _ = self.parent.queue.?.tryPush(ev.*, std.time.ns_per_ms) catch {
                            std.log.warn("Event queue full; pending event dropped.", .{});
                        };
                    }
                };

                pub fn scheduler(self: *@This()) Scheduler {
                    return .{
                        .parent = self,
                    };
                }

                pub fn stop(self: *@This()) void {
                    _ = self;
                }

                pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
                    _ = self;
                    _ = allocator;
                }

                /// Returns the set of events this driver answers for.
                /// Unlike most drivers we do not necessarily declare all of our events here
                /// since some are special-cased inside the server itself.
                pub fn accepts(e: ET) bool {
                    const v = @intFromEnum(e);

                    const bounds = comptime blk: {
                        var min: u12 = std.math.maxInt(u12);
                        var max: u12 = std.math.minInt(u12);
                        for (@typeInfo(event.Base).@"enum".fields) |f| {
                            if (min > f.value) min = f.value;
                            if (max < f.value) max = f.value;
                        }

                        break :blk .{ .min = min, .max = max };
                    };

                    if (v >= bounds.min and v <= bounds.max) {
                        const base_e: event.Base = @enumFromInt(v);
                        return switch (base_e) {
                            // These remain special-cased inside the server itself.
                            .noop, .shutdown, .shutdownImminent => false,
                            .start => true,
                        };
                    }

                    return false;
                }

                /// Fan out to every route of `phase`. Each route is stamped as an
                /// independent trace: the pre-dispatch correlation id is restored
                /// before every stamp so route N never hops off route N-1.
                /// A failing route is logged and the fan-out continues.
                fn dispatch(comptime phase: lifecycle.Phase, inj: *dep.DepCtx) anyerror!void {
                    const Rs = comptime lifecycle.ForPhase(phase, Routes);
                    if (comptime Rs.len == 0) return;

                    const props = try inj.require(*event.Properties);
                    const origin = props.correlation_id;
                    inline for (Rs) |Route| {
                        props.correlation_id = origin;
                        _ = try event.stampRoute(inj, Route.id);
                        Route.call(inj, .{}) catch |e| {
                            std.log.warn(
                                "lifecycle: " ++ @tagName(phase) ++ " route '" ++ Route.id ++ "' failed: {t}",
                                .{e},
                            );
                        };
                    }
                }

                pub fn handle(self: *@This(), comptime ehint: ET, ev: E, inj: *dep.DepCtx) anyerror!void {
                    _ = self;
                    _ = ev;
                    const et: event.Base = comptime @enumFromInt(@intFromEnum(ehint));
                    // accepts() admits nothing else.
                    comptime std.debug.assert(et == .start);
                    try dispatch(.start, inj);
                }

                /// Server-invoked END fan-out: runs on the consumer thread that
                /// observed `.shutdown`, before the shutdown sequence begins.
                pub fn runEnd(self: *@This(), inj: *dep.DepCtx) anyerror!void {
                    _ = self;
                    try dispatch(.end, inj);
                }

                pub fn watch(
                    self: *@This(),
                    wg: *std.Thread.WaitGroup,
                    pool: *std.Thread.Pool,
                    deps: anytype,
                    allocator: std.mem.Allocator,
                ) anyerror!void {
                    _ = self;
                    _ = wg;
                    _ = pool;
                    _ = deps;
                    _ = allocator;
                    return;
                }

                pub fn bind(self: *@This(), queue: *MPMCQueue(E)) void {
                    self.queue = queue;
                }
            };
        }
    };
}

/// The route-less internal driver: the default seeded by `Drivers.new()`
/// until an app merges lifecycle routes via `Drivers.lifecycle(...)`.
pub const Internal = InternalDriver(&.{});

/// Type-erased handle to the internal driver's scheduler.
pub const InternalSchedulerShim = struct {
    pub const ShutdownExtra = struct { inj: ?*dep.DepCtx = null };
    pub const EnqueueExtra = struct { allocator: std.mem.Allocator };

    _shutdownFn: *const fn (*anyopaque, ShutdownExtra) anyerror!void,
    _enqueueIndirectFn: *const fn (*anyopaque, *anyopaque, EnqueueExtra) void,
    _ctx: *anyopaque,

    pub fn shutdown(self: @This(), extra: ShutdownExtra) !void {
        return self._shutdownFn(self._ctx, extra);
    }

    /// Copies the pointed-to composed event onto the server queue and
    /// frees the pointer with `extra.allocator`; on a full queue the
    /// event is warned and dropped, but the pointer is still freed.
    pub fn enqueueIndirect(self: @This(), ptr: *anyopaque, extra: EnqueueExtra) void {
        return self._enqueueIndirectFn(self._ctx, ptr, extra);
    }
};

/// Adapts a concrete internal `Scheduler` to the type-erased
/// `InternalSchedulerShim` vtable.
pub fn SchedulerBridge(comptime RealScheduler: type) type {
    return struct {
        real: RealScheduler,

        fn shutdownImpl(ctx: *anyopaque, extra: InternalSchedulerShim.ShutdownExtra) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try self.real.shutdown(.{ .inj = extra.inj });
        }

        fn enqueueIndirectImpl(
            ctx: *anyopaque,
            ptr: *anyopaque,
            extra: InternalSchedulerShim.EnqueueExtra,
        ) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.real.enqueueIndirect(ptr, .{ .allocator = extra.allocator });
        }

        pub fn toShim(self: *@This()) InternalSchedulerShim {
            return .{
                ._shutdownFn = &shutdownImpl,
                ._enqueueIndirectFn = &enqueueIndirectImpl,
                ._ctx = @ptrCast(self),
            };
        }
    };
}

/// DI factory for the scheduler shim.
pub fn BridgeShimCtx(comptime RealScheduler: type) type {
    const BridgeType = SchedulerBridge(RealScheduler);
    return struct {
        bridge: ?BridgeType = null,

        pub fn shimSchedulerFac(self: *@This(), real_sched: RealScheduler) InternalSchedulerShim {
            if (self.bridge == null) {
                self.bridge = .{ .real = real_sched };
            }
            return self.bridge.?.toShim();
        }
    };
}

const TestEV = union(enum) { internal: event.BaseValues };
const TestYield = Internal.Yield(event.Base, TestEV);
const TestE = event.Event(event.Base, TestEV);

fn testQueue(buffer: []TestE, occupancy: []MPMCQueue(TestE).Occupancy) MPMCQueue(TestE) {
    return MPMCQueue(TestE).init(buffer, occupancy);
}

test "enqueue pushes a prebuilt event as-is" {
    var buf: [2]TestE = undefined;
    var occ: [2]MPMCQueue(TestE).Occupancy = undefined;
    var q = testQueue(&buf, &occ);
    var yield = TestYield.init();
    yield.bind(&q);

    var ev = TestE{ .event_type = .noop, .event_data = .{ .internal = .{ .noop = .{} } } };
    ev.properties.attempts = 3;
    try yield.scheduler().enqueue(ev);

    try std.testing.expectEqual(ev, q.pop());
    try std.testing.expect(q.empty());
}

test "enqueue on a full queue returns WouldBlock" {
    var buf: [2]TestE = undefined;
    var occ: [2]MPMCQueue(TestE).Occupancy = undefined;
    var q = testQueue(&buf, &occ);
    var yield = TestYield.init();
    yield.bind(&q);

    const ev = TestE{ .event_type = .noop, .event_data = .{ .internal = .{ .noop = .{} } } };
    try yield.scheduler().enqueue(ev);
    try yield.scheduler().enqueue(ev);
    try std.testing.expectError(error.WouldBlock, yield.scheduler().enqueue(ev));
}

test "enqueueIndirect consumes the pointer and pushes a copy" {
    var buf: [2]TestE = undefined;
    var occ: [2]MPMCQueue(TestE).Occupancy = undefined;
    var q = testQueue(&buf, &occ);
    var yield = TestYield.init();
    yield.bind(&q);

    const ptr = try std.testing.allocator.create(TestE);
    ptr.* = .{ .event_type = .shutdownImminent, .event_data = .{ .internal = .{ .shutdownImminent = .{} } } };
    const expected = ptr.*;

    yield.scheduler().enqueueIndirect(@ptrCast(ptr), .{ .allocator = std.testing.allocator });

    // std.testing.allocator's leak check proves the pointer was freed.
    try std.testing.expectEqual(expected, q.pop());
    try std.testing.expect(q.empty());
}

test "enqueueIndirect on a full queue drops the event but still frees" {
    var buf: [2]TestE = undefined;
    var occ: [2]MPMCQueue(TestE).Occupancy = undefined;
    var q = testQueue(&buf, &occ);
    var yield = TestYield.init();
    yield.bind(&q);

    const filler = TestE{ .event_type = .noop, .event_data = .{ .internal = .{ .noop = .{} } } };
    try yield.scheduler().enqueue(filler);
    try yield.scheduler().enqueue(filler);

    const ptr = try std.testing.allocator.create(TestE);
    ptr.* = .{ .event_type = .shutdown, .event_data = .{ .internal = .{ .shutdown = .{} } } };
    yield.scheduler().enqueueIndirect(@ptrCast(ptr), .{ .allocator = std.testing.allocator });

    try std.testing.expectEqual(filler, q.pop());
    try std.testing.expectEqual(filler, q.pop());
    try std.testing.expect(q.empty());
}

test "accepts admits only the lifecycle start event" {
    try std.testing.expect(TestYield.accepts(.start));
    try std.testing.expect(!TestYield.accepts(.noop));
    try std.testing.expect(!TestYield.accepts(.shutdown));
    try std.testing.expect(!TestYield.accepts(.shutdownImminent));
}

var lifecycle_marks_buf: [8]u8 = undefined;
var lifecycle_marks_len: usize = 0;

fn lifecycleMark(c: u8) void {
    lifecycle_marks_buf[lifecycle_marks_len] = c;
    lifecycle_marks_len += 1;
}

const LifecycleTestRoutes = struct {
    pub fn @"START @first"() void {
        lifecycleMark('a');
    }
    pub fn @"START @boom"() !void {
        lifecycleMark('b');
        return error.Boom;
    }
    pub fn @"START @second"() void {
        lifecycleMark('c');
    }
    pub fn @"END @finish"() void {
        lifecycleMark('z');
    }
};

const lifecycle_test_registry = @import("driver.zig").Drivers
    .new()
    .lifecycle(lifecycle.From(LifecycleTestRoutes));
const LifecycleTestET = lifecycle_test_registry.EventList();
const LifecycleTestEV = lifecycle_test_registry.EventValues();
const LifecycleTestYield = lifecycle_test_registry.Handlers(LifecycleTestET, LifecycleTestEV)[0];

/// The one static context of the test hub; its fields are the providers,
/// mirroring the server's PropCtx pattern. UserInfo is present so
/// stampOp's user probe doesn't log a (test-failing) missing-dependency
/// error.
const LifecycleTestCtx = struct {
    props: event.Properties = .{},
    user: @import("schema_companion.zig").UserInfo = .{
        .hostname = "test",
        .username = "test",
        .id = "test",
        .allocator = std.testing.allocator,
    },
};

fn lifecycleTestInjector(
    ctx: *LifecycleTestCtx,
    alloc: std.mem.Allocator,
) !dep.DepCtx {
    var hub = dep.DependencyContainer(struct {})
        .newBlank(lifecycle_test_registry, alloc)
        .static(.all, ctx);
    var cm = try hub.compile(.internal, .scoped, alloc);
    try hub.prepare(&cm, .internal, .scoped, alloc);
    try hub.actualize(.internal, .scoped, &cm);
    return cm;
}

test "lifecycle dispatch runs routes in order and continues past a failing route" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    lifecycle_marks_len = 0;
    var ctx = LifecycleTestCtx{};
    var cm = try lifecycleTestInjector(&ctx, arena.allocator());

    // '@boom' fails in the middle of the fan-out; '@second' must still run,
    // and END routes must not cross-fire into the start phase.
    try LifecycleTestYield.dispatch(.start, &cm);
    try std.testing.expectEqualStrings("abc", lifecycle_marks_buf[0..lifecycle_marks_len]);

    try LifecycleTestYield.dispatch(.end, &cm);
    try std.testing.expectEqualStrings("abcz", lifecycle_marks_buf[0..lifecycle_marks_len]);
}

test "lifecycle dispatch stamps each route as an independent trace root" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    lifecycle_marks_len = 0;
    var ctx = LifecycleTestCtx{};
    var cm = try lifecycleTestInjector(&ctx, arena.allocator());

    try LifecycleTestYield.dispatch(.start, &cm);

    // The final stamp belongs to the LAST start route and must be a fresh
    // root: had the fan-out hop-chained, root_op_id would still be @first's.
    const correlation = @import("correlation.zig");
    const cid = ctx.props.correlation_id;
    const second_op = comptime correlation.CorrelationID.hash("second");
    try std.testing.expectEqual(second_op, cid.root_op_id);
    try std.testing.expectEqual(second_op, cid.current_op_id);
    try std.testing.expectEqual(@as(u24, 0), cid.parent_span_id);
}

test "shim enqueueIndirect routes through the bridge" {
    var buf: [2]TestE = undefined;
    var occ: [2]MPMCQueue(TestE).Occupancy = undefined;
    var q = testQueue(&buf, &occ);
    var yield = TestYield.init();
    yield.bind(&q);

    var bridge = SchedulerBridge(TestYield.Scheduler){ .real = yield.scheduler() };
    const shim = bridge.toShim();

    const ptr = try std.testing.allocator.create(TestE);
    ptr.* = .{ .event_type = .noop, .event_data = .{ .internal = .{ .noop = .{} } } };
    const expected = ptr.*;

    shim.enqueueIndirect(@ptrCast(ptr), .{ .allocator = std.testing.allocator });

    try std.testing.expectEqual(expected, q.pop());
    try std.testing.expect(q.empty());
}
