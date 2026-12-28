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
const klib = @import("klib");
const schema = @import("schema_companion.zig");
const dep_ctx = @import("dep/ctx.zig");
const DepCtx = dep_ctx.DepCtx;
const mem = @import("mem/mem.zig");
const pool_metrics = @import("mem/pool_allocator.zig");

pub const CorrelationID = @import("correlation.zig").CorrelationID;

/// Builds a predicate that tests whether an event id `e` falls within the
/// id-block bounds of event-type enum `T`.
pub fn genAccepts(comptime ET: type, comptime T: type) *const fn (ET) bool {
    const H = struct {
        pub fn accepts(e: ET) bool {
            const v = @backingInt(e);

            const bounds = comptime blk: {
                var min: u12 = std.math.maxInt(u12);
                var max: u12 = std.math.minInt(u12);
                for (metac.enumFields(T)) |f| {
                    if (min > f.value) min = f.value;
                    if (max < f.value) max = f.value;
                }

                break :blk .{ .min = min, .max = max };
            };

            return v >= bounds.min and v <= bounds.max;
        }
    };

    return &H.accepts;
}

/// The base internal events
pub const Base = enum(u12) {
    /// Does nothing.
    noop,
    /// Triggers a shutdown
    shutdown,
    /// Shuts down individual threads as they encounter it.
    /// Serves as a poison pill.
    shutdownImminent,
    /// Fired once by the server after all drivers are initialized.
    /// Fans out to the internal driver's lifecycle START routes.
    start,
    /// Carries a type-erased event the server records in place of this
    /// one, then discards. Pure transport — never recorded itself. This
    /// is how anything that runs outside the queued dispatch path (fan-out
    /// siblings, the *Immediate scheduler variants) still leaves a record
    /// backing its correlation span.
    record,
};

/// The type-erased payload of a `.record` event. `ptr` is a heap event of
/// the app's (unnameable) composed event type, allocated by the producer
/// with `allocator`; ownership rides the queue and the server frees it
/// after recording.
pub const RecordPayload = struct {
    ptr: *anyopaque,
    allocator: std.mem.Allocator,

    /// `.record` wrappers are transport and are never recorded, so this is
    /// never called at runtime — it exists so the recorder's serializer
    /// dispatch never instantiates ZON over the type-erased pointer.
    pub fn write(self: RecordPayload, w: *std.Io.Writer) !void {
        _ = self;
        try w.writeAll(".{}");
    }
};

/// The base internal event values.
pub const BaseValues = union(Base) {
    noop: struct {},
    shutdown: struct {},
    shutdownImminent: struct {},
    start: struct {},
    record: RecordPayload,
};

/// When an event was queued, picked up and done. The differences come from
/// the monotonic clock; only the pick-up is also taken from the wall clock.
pub const Timing = struct {
    /// Put on the event queue (`stampEnqueued`), before waiting for a free
    /// slot. Null when the event never queued.
    enqueued: ?std.Io.Timestamp = null,
    /// A consumer took it off the queue, or a direct call started.
    picked_up: ?std.Io.Timestamp = null,
    /// `picked_up` on the wall clock.
    picked_up_real: ?std.Io.Timestamp = null,
    /// The handler was done.
    done: ?std.Io.Timestamp = null,

    /// Enqueued to picked up, in microseconds.
    pub fn waitUs(self: Timing) ?u64 {
        return micros(self.enqueued, self.picked_up);
    }

    /// Picked up to done, in microseconds.
    pub fn durationUs(self: Timing) ?u64 {
        return micros(self.picked_up, self.done);
    }

    fn micros(from: ?std.Io.Timestamp, to: ?std.Io.Timestamp) ?u64 {
        const a = from orelse return null;
        const b = to orelse return null;
        const ns = @max(a.durationTo(b).toNanoseconds(), 0);
        return @intCast(@min(@divTrunc(ns, std.time.ns_per_us), std.math.maxInt(u64)));
    }
};

/// The properties that each event has.
pub const Properties = struct {
    /// FIXME: This should be removed maybe?
    attempts: u8 = 0,
    /// The correlation id of each event.
    correlation_id: CorrelationID = .unset,
    /// The transport delivered this event as a replay. `stampRoute` marks
    /// the id `is_replay`, whether it continues an incoming id or mints one.
    replay: bool = false,
    /// What follows describes this one event and how it went. A new event
    /// never takes it over from the event that caused it: `stampEnqueued`
    /// and `beginDirect` reset it.
    timing: Timing = .{},
    /// The name of the error the handler ended with. It is readable
    /// wherever recordings are kept, so it is never a message.
    err: ?[]const u8 = null,
    /// The status an HTTP driver served or received.
    http_status: ?u16 = null,
    /// Set by a handler that returns before the event is over: its driver
    /// relays the record (`InternalSchedulerShim.recordIndirect`) once it
    /// is, and the server writes none. Ignored when the handler fails.
    recorded_by_driver: bool = false,

    /// A consumer took the event off the queue.
    pub fn begin(self: *Properties, io: std.Io) void {
        self.timing = .{
            .enqueued = self.timing.enqueued,
            .picked_up = std.Io.Clock.awake.now(io),
            .picked_up_real = std.Io.Clock.real.now(io),
        };
        self.err = null;
        self.http_status = null;
        self.recorded_by_driver = false;
    }

    /// The event runs without having been queued (`callImmediate`, `invoke`).
    pub fn beginDirect(self: *Properties, io: std.Io) void {
        self.timing.enqueued = null;
        self.begin(io);
    }

    /// The handler is done. An error the driver has already noted stays
    /// unless `err` is one, and so does an earlier end: a driver that
    /// swallows errors, or goes on after answering, calls this itself.
    pub fn finish(self: *Properties, io: std.Io, err: ?anyerror) void {
        if (err) |e| self.err = @errorName(e);
        if (self.timing.done == null) self.timing.done = std.Io.Clock.awake.now(io);
    }

    /// Continue the incoming trace at `op_id`, or root a new one.
    fn stamp(self: *Properties, io: std.Io, user_id: u32, op_id: u32) void {
        if (self.correlation_id.isUnset()) {
            self.correlation_id = .newRoot(io, user_id, op_id);
        } else {
            self.correlation_id = self.correlation_id.hop(io, op_id);
        }
        if (self.replay) self.correlation_id = self.correlation_id.asReplay();
    }

    /// The route-visible form of these properties. Every field is carried
    /// over, so a new property can't be dropped on the way to the route.
    pub fn extend(self: Properties, event_type: []const u8, driver: []const u8) ExtendedProperties {
        var ep: ExtendedProperties = undefined;
        inline for (comptime std.meta.fieldNames(Properties)) |name| {
            @field(ep, name) = @field(self, name);
        }
        ep.type = event_type;
        ep.driver = driver;
        return ep;
    }
};

/// Stamp the route's operation identity into the correlation id.
/// Comptime-known routes only. The client name and driver key are part of
/// the hash: route ids are only unique within one driver, so bare route
/// hashes collide across drivers (and across apps in consolidated traces).
pub fn stampRoute(
    inj: *DepCtx,
    comptime client: []const u8,
    comptime kind: []const u8,
    comptime driver_key: []const u8,
    comptime route_id: []const u8,
) !Properties {
    const operation = comptime mem.PoolAllocator.Operation.route(client, kind, driver_key, route_id);
    attributeOperation(inj, operation);
    return stampProperties(inj, operation.id);
}

/// `stampRoute` for the rare runtime-known operation.
pub fn stampOp(inj: *DepCtx, op_id: u32) !Properties {
    attributeOperation(inj, .{ .id = op_id });
    return stampProperties(inj, op_id);
}

fn stampProperties(inj: *DepCtx, op_id: u32) !Properties {
    const props = try inj.require(*Properties);
    const io = try inj.require(std.Io);
    // Only a new root needs the user; looking it up is logged when missing.
    const user: u32 = if (!props.correlation_id.isUnset())
        0
    else if (inj.require(*schema.UserInfo)) |u|
        CorrelationID.hash(u.id)
    else |_|
        0;
    props.stamp(io, user, op_id);
    return props.*;
}

/// Does not alter correlation properties. Also used by synchronous and pool-worker dispatch.
pub fn attributeOperation(inj: *DepCtx, operation: mem.PoolAllocator.Operation) void {
    if (!pool_metrics.metrics_enabled) return;
    inj.operation = operation;
    if (!inj.contains(mem.ScopedAllocator) or !inj.contains(*mem.PoolAllocator)) return;
    const allocator = inj.require(mem.ScopedAllocator) catch return;
    const pool = inj.require(*mem.PoolAllocator) catch return;
    pool.identify(allocator.value, operation) catch {};
}

pub fn currentOperation(inj: *const DepCtx) ?mem.PoolAllocator.Operation {
    if (!pool_metrics.metrics_enabled) return null;
    if (inj.operation) |operation| return operation;
    return if (inj.parent) |parent| currentOperation(parent) else null;
}

/// Extended properties.
/// These contain the base properties + some useful metadata
/// for places that it cannot be easily obtained in (middleware)
pub const ExtendedProperties = klib.meta.MergeStructs(
    Properties,
    struct {
        /// FIXME: Perhaps this needs to be kind?
        type: []const u8,
        /// FIXME: Perhaps this should be key?
        driver: []const u8,
    },
);

/// Constructs the complete event type closure.
/// This type is not nameable in code at all.
/// If you need it you will have to obtain it from an existing event.
pub fn Event(EventType: type, EventValues: type) type {
    return struct {
        pub const ET = EventType;
        pub const EV = EventValues;
        event_type: EventType,
        event_data: EventValues,
        properties: Properties = .{},

        /// Called by the event queue when the event is pushed.
        pub fn stampEnqueued(self: *@This(), now: std.Io.Timestamp) void {
            self.properties.timing = .{ .enqueued = now };
            self.properties.err = null;
            self.properties.http_status = null;
            self.properties.recorded_by_driver = false;
        }
    };
}

// Ref all decls
comptime {
    metac.refAllDeclsRecursive(@This());
    metac.refAllDeclsRecursive(Event(Base, BaseValues));
    _ = genAccepts(Base, Base);
}

test "route metrics bind a late scoped lease once and preserve current provider identity" {
    if (!pool_metrics.metrics_enabled) return error.SkipZigTest;
    var pool = mem.PoolAllocator.init(std.testing.io, std.testing.allocator);
    defer pool.deinit();
    var scoped = mem.ScopedAllocator{ .value = try pool.suballocator() };
    _ = try scoped.value.alloc(u8, 9);
    var props = Properties{ .correlation_id = .newRoot(std.testing.io, 0, 123) };
    var io: std.Io = std.testing.io;
    var binders = [_]dep_ctx.StaticBinder{
        .{ .ptr = @ptrCast(&pool), .tag = "all" },
        .{ .ptr = @ptrCast(&scoped), .tag = "all" },
        .{ .ptr = @ptrCast(&props), .tag = "all" },
        .{ .ptr = @ptrCast(&io), .tag = "all" },
    };
    var cache: dep_ctx.Cache = .{};
    defer cache.deinit(std.testing.allocator);
    try cache.put(std.testing.allocator, klib.meta.typeId(*mem.PoolAllocator), .{ .static_ctx = 0 });
    try cache.put(std.testing.allocator, klib.meta.typeId(mem.ScopedAllocator), .{ .static_ctx = 1 });
    try cache.put(std.testing.allocator, klib.meta.typeId(Properties), .{ .static_ctx = 2 });
    try cache.put(std.testing.allocator, klib.meta.typeId(*Properties), .{ .static_ctx = 2 });
    try cache.put(std.testing.allocator, klib.meta.typeId(std.Io), .{ .static_ctx = 3 });
    var ctx = DepCtx{ .cache = cache, .static = &binders, .value = &.{} };
    const first = comptime mem.PoolAllocator.Operation.route("test", "http", "http", "first");
    const second = comptime mem.PoolAllocator.Operation.route("test", "http", "http", "second");
    _ = try stampRoute(&ctx, "test", "http", "http", "first");
    _ = try scoped.value.alloc(u8, 11);
    _ = try stampRoute(&ctx, "test", "http", "http", "second");
    try std.testing.expectEqual(second.id, currentOperation(&ctx).?.id);
    try std.testing.expectEqualStrings(second.name, currentOperation(&ctx).?.name);
    // A provider belongs to the current route even though the scoped block belongs to first.
    const direct = try pool.suballocator();
    try pool.identify(direct, currentOperation(&ctx).?);
    _ = try direct.alloc(u8, 5);
    try pool.reset(direct);
    try pool.reset(scoped.value);
    try std.testing.expectEqual(20, pool.metrics.routes.get(first.tag).?.total_bytes);
    try std.testing.expectEqualStrings(first.name, pool.metrics.routes.get(first.tag).?.name);
    try std.testing.expectEqual(5, pool.metrics.routes.get(second.tag).?.total_bytes);
    // Simulate the next actualization reusing the same context and block.
    scoped.value = try pool.suballocator();
    ctx.clearOperation();
    try std.testing.expect(currentOperation(&ctx) == null);
    _ = try stampRoute(&ctx, "test", "http", "http", "second");
    try pool.reset(scoped.value);
    try std.testing.expectEqual(2, pool.metrics.routes.get(second.tag).?.count);
}

test "metrics attribution tolerates contexts without a pooled scoped allocator" {
    var ctx = DepCtx{ .cache = .{}, .static = &.{}, .value = &.{} };
    const operation = comptime mem.PoolAllocator.Operation.route("test", "internal", "internal", "no-pool");
    attributeOperation(&ctx, operation);
    if (pool_metrics.metrics_enabled) {
        try std.testing.expectEqual(operation.id, currentOperation(&ctx).?.id);
    } else {
        try std.testing.expectEqual(0, @sizeOf(@FieldType(DepCtx, "operation")));
        try std.testing.expect(currentOperation(&ctx) == null);
    }
}

test "stamp marks an unset id and a continued id is_replay when the transport says so" {
    const io = std.testing.io;

    // Absent or foreign ids arrive unset: the minted root carries the bit.
    var absent = Properties{ .replay = true };
    absent.stamp(io, 7, 123);
    try std.testing.expect(!absent.correlation_id.isUnset());
    try std.testing.expect(absent.correlation_id.isReplay());
    try std.testing.expect(!absent.correlation_id.isSynthetic());
    try std.testing.expectEqual(@as(u32, 123), absent.correlation_id.root_op_id);
    try std.testing.expectEqual(@as(u32, 7), absent.correlation_id.user_id);

    // A real incoming id keeps its trace bits and gains the replay bit.
    const incoming = CorrelationID.newSyntheticRoot(io, 1, 2);
    var known = Properties{ .correlation_id = incoming, .replay = true };
    known.stamp(io, 0, 3);
    try std.testing.expect(known.correlation_id.isReplay());
    try std.testing.expect(known.correlation_id.isSynthetic());
    try std.testing.expectEqual(incoming.entropy, known.correlation_id.entropy);

    // Live events are untouched.
    var live = Properties{};
    live.stamp(io, 0, 123);
    try std.testing.expect(!live.correlation_id.isReplay());
}

test "extend carries every property to the route-visible form" {
    const id = CorrelationID.newSyntheticRoot(std.testing.io, 1, 2);
    const replayed = (Properties{ .attempts = 3, .correlation_id = id, .replay = true }).extend("recv", "amqp");
    try std.testing.expect(replayed.replay);
    try std.testing.expectEqual(@as(u8, 3), replayed.attempts);
    try std.testing.expectEqual(id, replayed.correlation_id);
    try std.testing.expectEqualStrings("recv", replayed.type);
    try std.testing.expectEqualStrings("amqp", replayed.driver);

    const live = (Properties{ .correlation_id = id }).extend("recv", "amqp");
    try std.testing.expect(!live.replay);
}

test "an event's timing: queued, picked up, done" {
    const at = std.Io.Timestamp.fromNanoseconds;
    const t = Timing{ .enqueued = at(1_000), .picked_up = at(2_501_000), .done = at(2_504_999) };
    try std.testing.expectEqual(2_500, t.waitUs());
    try std.testing.expectEqual(3, t.durationUs());
    try std.testing.expectEqual(null, (Timing{ .picked_up = at(5) }).waitUs());
    try std.testing.expectEqual(null, (Timing{ .picked_up = at(5) }).durationUs());
    // A clock that went backwards is no time, not an overflow.
    try std.testing.expectEqual(0, (Timing{ .picked_up = at(5_000), .done = at(1) }).durationUs());
}

test "finish keeps what the driver noted before it" {
    const io = std.testing.io;
    var p = Properties{};
    p.beginDirect(io);
    p.finish(io, error.Boom);
    const done = p.timing.done;
    p.http_status = 500;
    p.finish(io, null);
    try std.testing.expectEqualStrings("Boom", p.err.?);
    try std.testing.expectEqual(done, p.timing.done);
    try std.testing.expectEqual(500, p.http_status);
}

test "an event never takes over how the event before it went" {
    const io = std.testing.io;
    const E = Event(Base, BaseValues);
    const cause = CorrelationID.newRoot(io, 0, 1);
    var parent = Properties{ .correlation_id = cause };
    parent.begin(io);
    parent.http_status = 404;
    parent.finish(io, error.Boom);

    // Even when a scheduler copies all of them.
    var ev = E{ .event_type = .noop, .event_data = .{ .noop = .{} }, .properties = parent };
    ev.stampEnqueued(std.Io.Clock.awake.now(io));
    try std.testing.expectEqual(cause, ev.properties.correlation_id);
    try std.testing.expect(ev.properties.timing.enqueued != null);
    try std.testing.expectEqual(null, ev.properties.timing.picked_up);
    try std.testing.expectEqual(null, ev.properties.timing.done);
    try std.testing.expectEqual(null, ev.properties.err);
    try std.testing.expectEqual(null, ev.properties.http_status);

    ev.properties.begin(io);
    try std.testing.expect(ev.properties.timing.waitUs() != null);

    var direct = parent;
    direct.timing.enqueued = ev.properties.timing.enqueued;
    direct.beginDirect(io);
    try std.testing.expectEqual(null, direct.timing.waitUs());
    try std.testing.expectEqual(null, direct.timing.done);
    try std.testing.expectEqual(null, direct.err);
    try std.testing.expectEqual(null, direct.http_status);
}
