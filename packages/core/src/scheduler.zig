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
const metac = @import("utils/meta_compat.zig");
const mem = @import("mem/mem.zig");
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
        pub fn Yield(comptime ET: type, comptime EV: type, comptime client_name: []const u8) type {
            const E = comptime event.Event(ET, EV);
            return struct {
                const Self = @This();
                /// The shared queue of the server.
                queue: ?*MPMCQueue(E) = null,
                should_run: bool = true,
                io: std.Io,

                pub fn init(io: std.Io) @This() {
                    return .{ .io = io };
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

                        _ = self.parent.queue.?.pushUncancelable(self.parent.io, ev);
                    }

                    /// Pushes a prebuilt composed event onto the server queue.
                    /// Can fail if the queue is full.
                    /// This will never attempt preemptive execution.
                    pub fn enqueue(self: @This(), ev: E) !void {
                        _ = try self.parent.queue.?.tryPush(self.parent.io, ev, std.time.ns_per_ms);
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
                        _ = self.parent.queue.?.tryPush(self.parent.io, ev.*, std.time.ns_per_ms) catch {
                            std.log.warn("Event queue full; pending event dropped.", .{});
                        };
                    }

                    /// Ask the server to record `ev` as though it had been
                    /// dispatched off the queue — the `.record` wrapper is
                    /// pure transport and is never recorded itself. This is
                    /// how work that runs outside the queued dispatch path
                    /// (fan-out siblings, *Immediate calls) leaves a record
                    /// backing its correlation span.
                    /// `ev` is copied to the heap with `extra.allocator`
                    /// (persistent — the wrapper outlives the caller's
                    /// scope) and freed by the server after recording. On a
                    /// full queue the record is warned and dropped; the
                    /// caller's route never fails over it.
                    pub fn record(
                        self: @This(),
                        ev: E,
                        extra: struct { allocator: std.mem.Allocator },
                    ) !void {
                        const heap = try extra.allocator.create(E);
                        heap.* = ev;
                        self.recordIndirect(@ptrCast(heap), .{ .allocator = extra.allocator });
                    }

                    /// `record` for an already-heap-allocated, type-erased
                    /// event. Ownership transfers unconditionally: on a
                    /// full queue the event is warned, dropped and freed.
                    pub fn recordIndirect(
                        self: @This(),
                        ptr: *anyopaque,
                        extra: struct { allocator: std.mem.Allocator },
                    ) void {
                        const wrapper = E{
                            .event_type = .record,
                            .event_data = @unionInit(EV, @tagName(key), .{
                                .record = .{ .ptr = ptr, .allocator = extra.allocator },
                            }),
                        };
                        _ = self.parent.queue.?.tryPush(self.parent.io, wrapper, std.time.ns_per_ms) catch {
                            const ev: *E = @ptrCast(@alignCast(ptr));
                            extra.allocator.destroy(ev);
                            std.log.warn("Event queue full; record dropped.", .{});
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
                    const v = @backingInt(e);

                    const bounds = comptime blk: {
                        var min: u12 = std.math.maxInt(u12);
                        var max: u12 = std.math.minInt(u12);
                        for (metac.enumFields(event.Base)) |f| {
                            if (min > f.value) min = f.value;
                            if (max < f.value) max = f.value;
                        }

                        break :blk .{ .min = min, .max = max };
                    };

                    if (v >= bounds.min and v <= bounds.max) {
                        const base_e: event.Base = @fromBackingInt(@intCast(v));
                        return switch (base_e) {
                            // These remain special-cased inside the server itself.
                            .noop, .shutdown, .shutdownImminent, .record => false,
                            .start => true,
                        };
                    }

                    return false;
                }

                /// Fan out to every route of `phase`. Each route is stamped as an
                /// independent trace: the pre-dispatch correlation id is restored
                /// before every stamp so route N never hops off route N-1.
                /// A failing route is logged and the fan-out continues.
                /// Every stamp gets a backing record: the caller records the
                /// fan-out event once after the dispatch (carrying the LAST
                /// stamp), so every earlier stamp is relayed as a copy of the
                /// event through a `.record` — otherwise downstream traces
                /// would reference spans no record ever carried.
                fn dispatch(
                    self: *Self,
                    comptime phase: lifecycle.Phase,
                    ev: E,
                    inj: *dep.DepCtx,
                ) anyerror!void {
                    const Rs = comptime lifecycle.ForPhase(phase, Routes);
                    if (comptime Rs.len == 0) return;

                    const props = try inj.require(*event.Properties);
                    const io = try inj.require(std.Io);
                    const origin = props.correlation_id;
                    inline for (Rs, 0..) |Route, ri| {
                        props.correlation_id = origin;
                        // Every route is timed on its own. Only the first one
                        // waited in the queue and nowhere else.
                        if (comptime ri != 0) props.beginDirect(io);
                        _ = try event.stampRoute(inj, client_name, @tagName(kind), @tagName(key), Route.id);
                        Route.call(inj, .{}) catch |e| {
                            std.log.warn(
                                "lifecycle: " ++ @tagName(phase) ++ " route '" ++ Route.id ++ "' failed: {t}",
                                .{e},
                            );
                            props.err = @errorName(e);
                        };
                        props.finish(io, null);
                        // The stamp is set before the route runs, so a failed
                        // route still gets its record — same as the queued path.
                        if (comptime ri != Rs.len - 1) {
                            var copy = ev;
                            copy.properties = props.*;
                            const allocator = try (try inj.require(mem.TaggedAllocator)).allocatorFor("record");
                            self.scheduler().record(copy, .{ .allocator = allocator }) catch |e| {
                                std.log.warn(
                                    "lifecycle: failed to relay a record for '" ++ Route.id ++ "': {t}",
                                    .{e},
                                );
                            };
                        }
                    }
                }

                pub fn handle(self: *@This(), comptime ehint: ET, ev: E, inj: *dep.DepCtx) anyerror!void {
                    const et: event.Base = comptime @fromBackingInt(@intCast(@backingInt(ehint)));
                    // accepts() admits nothing else.
                    comptime std.debug.assert(et == .start);
                    try self.dispatch(.start, ev, inj);
                }

                /// Server-invoked END fan-out: runs on the consumer thread that
                /// observed `.shutdown`, before the shutdown sequence begins.
                pub fn runEnd(self: *@This(), ev: E, inj: *dep.DepCtx) anyerror!void {
                    try self.dispatch(.end, ev, inj);
                }

                pub fn watch(
                    self: *@This(),
                    io: std.Io,
                    group: *std.Io.Group,
                    deps: anytype,
                    allocator: mem.TaggedAllocator,
                ) anyerror!void {
                    _ = self;
                    _ = io;
                    _ = group;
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
    _recordIndirectFn: *const fn (*anyopaque, *anyopaque, EnqueueExtra) void,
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

    /// Ask the server to record the pointed-to composed event as though it
    /// had been dispatched off the queue. Ownership of the pointer
    /// transfers unconditionally: the server frees it after recording, and
    /// on a full queue it is warned, dropped and freed.
    pub fn recordIndirect(self: @This(), ptr: *anyopaque, extra: EnqueueExtra) void {
        return self._recordIndirectFn(self._ctx, ptr, extra);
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

        fn recordIndirectImpl(
            ctx: *anyopaque,
            ptr: *anyopaque,
            extra: InternalSchedulerShim.EnqueueExtra,
        ) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.real.recordIndirect(ptr, .{ .allocator = extra.allocator });
        }

        pub fn toShim(self: *@This()) InternalSchedulerShim {
            return .{
                ._shutdownFn = &shutdownImpl,
                ._enqueueIndirectFn = &enqueueIndirectImpl,
                ._recordIndirectFn = &recordIndirectImpl,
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
const TestYield = Internal.Yield(event.Base, TestEV, "test");
const TestE = event.Event(event.Base, TestEV);

fn testQueue(buffer: []TestE, occupancy: []MPMCQueue(TestE).Occupancy) MPMCQueue(TestE) {
    return MPMCQueue(TestE).init(buffer, occupancy);
}

test "enqueue pushes a prebuilt event as-is" {
    var buf: [2]TestE = undefined;
    var occ: [2]MPMCQueue(TestE).Occupancy = undefined;
    var q = testQueue(&buf, &occ);
    var yield = TestYield.init(std.testing.io);
    yield.bind(&q);

    var ev = TestE{ .event_type = .noop, .event_data = .{ .internal = .{ .noop = .{} } } };
    ev.properties.attempts = 3;
    try yield.scheduler().enqueue(ev);

    try expectPopped(ev, &q);
    try std.testing.expect(q.empty());
}

/// The next event is `expected`, but for the queue's stamp.
fn expectPopped(expected: TestE, q: *MPMCQueue(TestE)) !void {
    var popped = try q.pop(std.testing.io);
    try std.testing.expect(popped.properties.timing.enqueued != null);
    popped.properties.timing.enqueued = null;
    try std.testing.expectEqual(expected, popped);
}

test "enqueue on a full queue returns WouldBlock" {
    var buf: [2]TestE = undefined;
    var occ: [2]MPMCQueue(TestE).Occupancy = undefined;
    var q = testQueue(&buf, &occ);
    var yield = TestYield.init(std.testing.io);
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
    var yield = TestYield.init(std.testing.io);
    yield.bind(&q);

    const ptr = try std.testing.allocator.create(TestE);
    ptr.* = .{ .event_type = .shutdownImminent, .event_data = .{ .internal = .{ .shutdownImminent = .{} } } };
    const expected = ptr.*;

    yield.scheduler().enqueueIndirect(@ptrCast(ptr), .{ .allocator = std.testing.allocator });

    // std.testing.allocator's leak check proves the pointer was freed.
    try expectPopped(expected, &q);
    try std.testing.expect(q.empty());
}

test "enqueueIndirect on a full queue drops the event but still frees" {
    var buf: [2]TestE = undefined;
    var occ: [2]MPMCQueue(TestE).Occupancy = undefined;
    var q = testQueue(&buf, &occ);
    var yield = TestYield.init(std.testing.io);
    yield.bind(&q);

    const filler = TestE{ .event_type = .noop, .event_data = .{ .internal = .{ .noop = .{} } } };
    try yield.scheduler().enqueue(filler);
    try yield.scheduler().enqueue(filler);

    const ptr = try std.testing.allocator.create(TestE);
    ptr.* = .{ .event_type = .shutdown, .event_data = .{ .internal = .{ .shutdown = .{} } } };
    yield.scheduler().enqueueIndirect(@ptrCast(ptr), .{ .allocator = std.testing.allocator });

    try expectPopped(filler, &q);
    try expectPopped(filler, &q);
    try std.testing.expect(q.empty());
}

test "accepts admits only the lifecycle start event" {
    try std.testing.expect(TestYield.accepts(.start));
    try std.testing.expect(!TestYield.accepts(.noop));
    try std.testing.expect(!TestYield.accepts(.shutdown));
    try std.testing.expect(!TestYield.accepts(.shutdownImminent));
    try std.testing.expect(!TestYield.accepts(.record));
}

test "record wraps a heap copy the consumer owns" {
    var buf: [2]TestE = undefined;
    var occ: [2]MPMCQueue(TestE).Occupancy = undefined;
    var q = testQueue(&buf, &occ);
    var yield = TestYield.init(std.testing.io);
    yield.bind(&q);

    var original = TestE{ .event_type = .noop, .event_data = .{ .internal = .{ .noop = .{} } } };
    original.properties.attempts = 7;
    try yield.scheduler().record(original, .{ .allocator = std.testing.allocator });

    const wrapper = try q.pop(std.testing.io);
    try std.testing.expectEqual(event.Base.record, wrapper.event_type);
    const payload = wrapper.event_data.internal.record;
    const carried: *TestE = @ptrCast(@alignCast(payload.ptr));
    defer payload.allocator.destroy(carried);
    try std.testing.expectEqual(original, carried.*);
    try std.testing.expect(q.empty());
}

test "record on a full queue drops the copy but still frees it" {
    var buf: [2]TestE = undefined;
    var occ: [2]MPMCQueue(TestE).Occupancy = undefined;
    var q = testQueue(&buf, &occ);
    var yield = TestYield.init(std.testing.io);
    yield.bind(&q);

    const filler = TestE{ .event_type = .noop, .event_data = .{ .internal = .{ .noop = .{} } } };
    try yield.scheduler().enqueue(filler);
    try yield.scheduler().enqueue(filler);

    // std.testing.allocator's leak check proves the dropped copy was freed.
    try yield.scheduler().record(filler, .{ .allocator = std.testing.allocator });

    try expectPopped(filler, &q);
    try expectPopped(filler, &q);
    try std.testing.expect(q.empty());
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
    .client(.{ .name = "test" })
    .lifecycle(lifecycle.From(LifecycleTestRoutes));
const LifecycleTestET = lifecycle_test_registry.EventList();
const LifecycleTestEV = lifecycle_test_registry.EventValues();
const LifecycleTestYield = lifecycle_test_registry.Handlers(LifecycleTestET, LifecycleTestEV)[0];

/// The one static context of the test hub; its fields are the providers,
/// standing in for the runtime's scoped context. UserInfo is present so
/// stampOp's user probe doesn't log a (test-failing) missing-dependency
/// error; the allocator backs the `.record` relays of non-final stamps.
const LifecycleTestCtx = struct {
    props: event.Properties = .{},
    persistent: mem.PersistentAllocator = .init(std.testing.io, std.testing.allocator),
    user: @import("schema_companion.zig").UserInfo = .{
        .hostname = "test",
        .username = "test",
        .id = "test",
        .allocator = std.testing.allocator,
    },

    io: std.Io = std.testing.io,

    pub fn routeAllocator(self: *@This()) !mem.TaggedAllocator {
        return self.persistent.suballocator("test:route");
    }

    pub fn ioFac(self: *@This()) std.Io {
        return self.io;
    }
};

fn lifecycleTestInjector(
    ctx: *LifecycleTestCtx,
    alloc: std.mem.Allocator,
) !dep.DepCtx {
    var hub_owner = mem.PersistentAllocator.init(std.testing.io, alloc);
    var hub = dep.DependencyContainer(struct {})
        .newBlank(std.testing.io, lifecycle_test_registry, try hub_owner.suballocator("test"))
        .static(.all, ctx);
    var cm = try hub.compile(.internal, .scoped, alloc);
    try hub.prepare(&cm, .internal, .scoped, alloc);
    try hub.actualize(.internal, .scoped, &cm);
    return cm;
}

const LifecycleTestE = event.Event(LifecycleTestET, LifecycleTestEV);

const lifecycle_test_start = LifecycleTestE{
    .event_type = .start,
    .event_data = .{ .internal = .{ .start = .{} } },
};

test "lifecycle dispatch runs routes in order and continues past a failing route" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    lifecycle_marks_len = 0;
    var ctx = LifecycleTestCtx{};
    defer ctx.persistent.deinit();
    var cm = try lifecycleTestInjector(&ctx, arena.allocator());

    var buf: [4]LifecycleTestE = undefined;
    var occ: [4]MPMCQueue(LifecycleTestE).Occupancy = undefined;
    var q = MPMCQueue(LifecycleTestE).init(&buf, &occ);
    var yield = LifecycleTestYield.init(std.testing.io);
    yield.bind(&q);

    // '@boom' fails in the middle of the fan-out; '@second' must still run,
    // and END routes must not cross-fire into the start phase.
    try yield.dispatch(.start, lifecycle_test_start, &cm);
    try std.testing.expectEqualStrings("abc", lifecycle_marks_buf[0..lifecycle_marks_len]);

    // The two non-final stamps were relayed as `.record`s.
    var records: usize = 0;
    while (q.tryPop(std.testing.io, std.time.ns_per_ms)) |w| {
        try std.testing.expectEqual(@field(LifecycleTestET, "record"), w.event_type);
        const payload = w.event_data.internal.record;
        payload.allocator.destroy(@as(*LifecycleTestE, @ptrCast(@alignCast(payload.ptr))));
        records += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), records);

    try yield.dispatch(.end, lifecycle_test_start, &cm);
    try std.testing.expectEqualStrings("abcz", lifecycle_marks_buf[0..lifecycle_marks_len]);
    // A single-route phase has no non-final stamps to relay.
    try std.testing.expect(q.empty());
}

test "lifecycle dispatch stamps each route as an independent trace root" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    lifecycle_marks_len = 0;
    var ctx = LifecycleTestCtx{};
    defer ctx.persistent.deinit();
    var cm = try lifecycleTestInjector(&ctx, arena.allocator());

    var buf: [4]LifecycleTestE = undefined;
    var occ: [4]MPMCQueue(LifecycleTestE).Occupancy = undefined;
    var q = MPMCQueue(LifecycleTestE).init(&buf, &occ);
    var yield = LifecycleTestYield.init(std.testing.io);
    yield.bind(&q);

    try yield.dispatch(.start, lifecycle_test_start, &cm);

    const correlation = @import("correlation.zig");
    const first_op = comptime correlation.CorrelationID.opHash("test", "internal", "first");
    const boom_op = comptime correlation.CorrelationID.opHash("test", "internal", "boom");
    const second_op = comptime correlation.CorrelationID.opHash("test", "internal", "second");

    // Every non-final stamp is backed by a relayed record carrying a fresh
    // root of ITS route — not a hop off a sibling.
    inline for (.{ first_op, boom_op }) |op| {
        const w = try q.pop(std.testing.io);
        try std.testing.expectEqual(@field(LifecycleTestET, "record"), w.event_type);
        const payload = w.event_data.internal.record;
        const carried: *LifecycleTestE = @ptrCast(@alignCast(payload.ptr));
        defer payload.allocator.destroy(carried);
        try std.testing.expectEqual(op, carried.properties.correlation_id.root_op_id);
        try std.testing.expectEqual(op, carried.properties.correlation_id.current_op_id);
        try std.testing.expectEqual(@as(u24, 0), carried.properties.correlation_id.parent_span_id);
        // Each is timed, and only the failing route's says so.
        try std.testing.expect(carried.properties.timing.done != null);
        if (op == boom_op)
            try std.testing.expectEqualStrings("Boom", carried.properties.err.?)
        else
            try std.testing.expectEqual(null, carried.properties.err);
    }

    // The final stamp belongs to the LAST start route and must be a fresh
    // root: had the fan-out hop-chained, root_op_id would still be @first's.
    const cid = ctx.props.correlation_id;
    try std.testing.expectEqual(second_op, cid.root_op_id);
    try std.testing.expectEqual(second_op, cid.current_op_id);
    try std.testing.expectEqual(@as(u24, 0), cid.parent_span_id);
}

test "shim enqueueIndirect routes through the bridge" {
    var buf: [2]TestE = undefined;
    var occ: [2]MPMCQueue(TestE).Occupancy = undefined;
    var q = testQueue(&buf, &occ);
    var yield = TestYield.init(std.testing.io);
    yield.bind(&q);

    var bridge = SchedulerBridge(TestYield.Scheduler){ .real = yield.scheduler() };
    const shim = bridge.toShim();

    const ptr = try std.testing.allocator.create(TestE);
    ptr.* = .{ .event_type = .noop, .event_data = .{ .internal = .{ .noop = .{} } } };
    const expected = ptr.*;

    shim.enqueueIndirect(@ptrCast(ptr), .{ .allocator = std.testing.allocator });

    try expectPopped(expected, &q);
    try std.testing.expect(q.empty());
}
