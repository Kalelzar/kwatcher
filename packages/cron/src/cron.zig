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

//! FIXME: Same general complaints as amqp. This file is huge and unfocused and can be split apart.

const std = @import("std");
const metac = @import("kw-core").meta;
const PersistentAllocator = @import("kw-core").mem.PersistentAllocator;
const TaggedAllocator = @import("kw-core").mem.TaggedAllocator;
const klib = @import("klib");

const log = std.log.scoped(.cron);

const core = @import("kw-core");

const dep = core.deps;
const server = core;
const Event = core.event.Event;

const CronTemplate = @import("template.zig");

/// cron in a KWSPEC test-client build (`-Dtest-client`): the timers swap
/// and the records announcing dynamic jobs to the harness.
pub const harness = @import("harness.zig");
const CorrelationID = core.correlation.CorrelationID;

/// How long `Scheduler.trigger` and the control channel's `inject` wait for
/// room on a full queue before giving up with `error.QueueFull`.
pub const push_timeout_ns = std.time.ns_per_ms;

const shared = core.shared;
const meta = core.meta;

const MPMCQueue = core.queue.StaticStrict;

pub const kind = .cron;
const Root = @This();

pub const Driver = shared.DriverBuilder(DriverBuilder, false);

pub const VMSchedule = CronTemplate.VM.Schedule;

pub const Meta = struct {
    raw: []const u8,
    expression: []const u8,
};

pub const TimingSource = union(enum) {
    schedule: CronTemplate.VM.Schedule,
    delay: i64,
};

pub const JobInfo = struct {
    oneshot: bool,
    scheduled_for: i64,
    kind: []const u8,
    id: []const u8,
    on_invoke_action: []const u8,
    source: TimingSource,
};

/// Type-erased job identity. `route` carries the RouteKeys tag name (== the
/// job's `R.id`); `anonymous` carries a dynamic timer id. Strings are borrowed
/// from the caller — the scheduler never owns or frees them.
pub const ShimId = union(enum) {
    route: []const u8,
    anonymous: []const u8,
};

/// Type-erased handle to a cron driver's scheduler.
///
/// The real `Yield(ET, EV).Scheduler` is parameterized by the app's event
/// union and route enum — types only known once the driver set is assembled —
/// so framework packages (e.g. the introspection UI) depend on this fixed
/// vtable instead. All surface types are file-scope (`JobInfo`, `TimingSource`,
/// `ShimId`), so unlike the AMQP shim no comptime parameter is needed.
///
/// Excluded from the erased surface: `once`/`after` (their payloads are the
/// app event union; exposing them requires full-route-set instantiation, the
/// way docgen sees the whole composition — future work) and `detach` (returns
/// the driver's generic `Schedule`).
pub const SchedulerShim = struct {
    _queryFn: *const fn (*anyopaque, ShimId, std.mem.Allocator) anyerror!?JobInfo,
    _listFn: *const fn (*anyopaque, std.mem.Allocator) anyerror![]JobInfo,
    _cancelFn: *const fn (*anyopaque, ShimId) ?void,
    _resurrectFn: *const fn (*anyopaque, []const u8) anyerror!void,
    _triggerFn: *const fn (*anyopaque, ShimId, ?*dep.DepCtx) anyerror!?void,
    _ctx: *anyopaque,

    pub fn query(self: @This(), id: ShimId, allocator: std.mem.Allocator) !?JobInfo {
        return self._queryFn(self._ctx, id, allocator);
    }

    pub fn list(self: @This(), allocator: std.mem.Allocator) ![]JobInfo {
        return self._listFn(self._ctx, allocator);
    }

    pub fn cancel(self: @This(), id: ShimId) ?void {
        return self._cancelFn(self._ctx, id);
    }

    pub fn resurrect(self: @This(), route_name: []const u8) !void {
        return self._resurrectFn(self._ctx, route_name);
    }

    /// Fire any job (route or dynamic) ahead of schedule; an extra run, the
    /// scheduled entry is untouched. Null = no such job. Pass the caller's
    /// injector so the triggered job continues the caller's trace.
    /// `error.QueueFull` when the queue stays full for `push_timeout_ns`.
    pub fn trigger(self: @This(), id: ShimId, inj: ?*dep.DepCtx) !?void {
        return self._triggerFn(self._ctx, id, inj);
    }
};

/// Adapts a concrete cron `Scheduler` to the type-erased `SchedulerShim`
/// vtable. Route names map to the driver's `RouteKeys` at runtime via
/// `stringToEnum` — deliberately not `inline else` expansion.
pub fn SchedulerBridge(comptime RealScheduler: type) type {
    // Extract the driver's nested per-app types from method signatures.
    const RouteKeys = metac.params(@TypeOf(RealScheduler.resurrect))[1].type.?;
    const Id = metac.params(@TypeOf(RealScheduler.cancel))[1].type.?;

    return struct {
        real: RealScheduler,

        fn toRealId(id: ShimId) ?Id {
            return switch (id) {
                .route => |name| .{ .route = std.meta.stringToEnum(RouteKeys, name) orelse return null },
                .anonymous => |name| .{ .anonymous = name },
            };
        }

        fn queryImpl(ctx: *anyopaque, id: ShimId, allocator: std.mem.Allocator) anyerror!?JobInfo {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.real.query(toRealId(id) orelse return null, allocator);
        }

        fn listImpl(ctx: *anyopaque, allocator: std.mem.Allocator) anyerror![]JobInfo {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.real.list(allocator);
        }

        fn cancelImpl(ctx: *anyopaque, id: ShimId) ?void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.real.cancel(toRealId(id) orelse return null);
        }

        fn resurrectImpl(ctx: *anyopaque, name: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.real.resurrect(std.meta.stringToEnum(RouteKeys, name) orelse return error.UnknownRoute);
        }

        fn triggerImpl(ctx: *anyopaque, id: ShimId, inj: ?*dep.DepCtx) anyerror!?void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.real.trigger(toRealId(id) orelse return null, .{ .inj = inj });
        }

        pub fn toShim(self: *@This()) SchedulerShim {
            return .{
                ._queryFn = &queryImpl,
                ._listFn = &listImpl,
                ._cancelFn = &cancelImpl,
                ._resurrectFn = &resurrectImpl,
                ._triggerFn = &triggerImpl,
                ._ctx = @ptrCast(self),
            };
        }
    };
}

/// DI factory wrapper that lazily builds a `SchedulerBridge` on first request.
/// `shimSchedulerFac` depends on the concrete `RealScheduler`, which the DI
/// system resolves from the `SchedulerCtx` the Server registers in `bind()`.
pub fn BridgeShimCtx(comptime RealScheduler: type) type {
    const BridgeType = SchedulerBridge(RealScheduler);
    return struct {
        bridge: ?BridgeType = null,

        pub fn shimSchedulerFac(self: *@This(), real_sched: RealScheduler) SchedulerShim {
            if (self.bridge == null) {
                self.bridge = .{ .real = real_sched };
            }
            return self.bridge.?.toShim();
        }
    };
}

// NOTE: This assumes that category is the driver key, like amqp.defaultFor.
/// Dephub extension registering the type-erased cron scheduler shim under
/// `.all` (visible to every mount, including the private introspection UI).
/// Wire with `.with(.<cron driver key>, cron.defaultFor(<registry>), allocator)`.
pub fn defaultFor(comptime drv: core.DriverRegistry) type {
    return struct {
        pub fn apply(
            dephub: anytype,
            comptime category: anytype,
            allocator: TaggedAllocator,
            comptime Config: type,
        ) Return(category, Config, @TypeOf(dephub)) {
            _ = allocator;
            const drk: drv.DriverKeys() = category;
            const Shim = BridgeShimCtx(drv.Schedulers()[@backingInt(drk)]);
            const H = struct {
                var shim = Shim{};
            };
            return dephub.static(.all, &H.shim);
        }

        pub fn Return(comptime category: anytype, comptime Config: type, comptime DH: type) type {
            _ = Config;
            const drk: drv.DriverKeys() = category;
            const Shim = BridgeShimCtx(drv.Schedulers()[@backingInt(drk)]);
            return DH.Static(.all, *Shim);
        }
    };
}

pub fn DriverBuilder(
    comptime driver_key: anytype,
    comptime listen: bool,
    comptime _jobs: comptime_int,
    comptime _Routes: []const type,
    comptime ErrorHandler: type,
) *const fn (comptime u12) type {
    _ = ErrorHandler;
    if (comptime _jobs > 1) @compileError("More than 1 watch job is useless for the cron driver.");
    const H = struct {
        pub fn CronHandler(comptime block_start: u12) type {
            return struct {
                pub const jobs = _jobs;
                pub const key = driver_key;
                pub const kind = Root.kind;
                pub const Routes = _Routes;
                pub const RouteKeys = shared.EnumerateRoutes(Routes);
                pub const CallContext = shared.UniteCallContext(Routes);
                pub const Dependencies = shared.MergeDeps(Routes, &.{*PersistentAllocator});
                pub const map = shared.RouteMap(Routes);
                pub const EventType = enum(u12) {
                    trigger_job = block_start,
                };

                const TriggerJobData = struct {
                    route: RouteKeys,
                };

                pub const EventValues = union(EventType) {
                    trigger_job: TriggerJobData,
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
                        pub const Scheduler = struct {
                            parent: *Self,

                            pub fn once(self: @This(), comptime schedule: []const u8, event: E) !Id {
                                const H = struct {
                                    var seq: u64 = 0;
                                };

                                const parsed = comptime CronTemplate.VM.Schedule.init(schedule);
                                const alloc = self.parent.once_allocator;
                                const id = try alloc.print("{t}_{s}once_{d}", .{
                                    event.event_type,
                                    (if (parsed.name) |name| name ++ "_" else ""),
                                    @atomicRmw(u64, &H.seq, .Add, 1, .monotonic),
                                });

                                try self.parent.mutex.lock(self.parent.io);
                                defer self.parent.mutex.unlock(self.parent.io);
                                var sch = Schedule{
                                    .id = .{ .anonymous = id },
                                    .alloc = alloc,
                                    .oneshot = true,
                                    .target = .{
                                        .event = event,
                                    },
                                    .run_at = calcNext(std.Io.Clock.real.now(self.parent.io).toSeconds(), .{ .schedule = parsed }),
                                    .source = .{ .schedule = parsed },
                                };
                                sch.cause = self.parent.causeOf(event);
                                try self.parent.schedules.push(self.parent.schedules_allocator, sch);
                                self.parent.announce(sch, null);
                                self.parent.cond.broadcast(self.parent.io);
                                return .{ .anonymous = id };
                            }

                            pub fn after(self: @This(), time_s: i64, event: E) !Id {
                                const H = struct {
                                    var seq: u64 = 0;
                                };
                                const alloc = self.parent.after_allocator;
                                const id = try alloc.print("{t}_after_{d}", .{
                                    event.event_type,
                                    @atomicRmw(u64, &H.seq, .Add, 1, .monotonic),
                                });
                                try self.parent.mutex.lock(self.parent.io);
                                defer self.parent.mutex.unlock(self.parent.io);
                                var sch = Schedule{
                                    .oneshot = true,
                                    .id = .{ .anonymous = id },
                                    .alloc = alloc,
                                    .target = .{
                                        .event = event,
                                    },
                                    .run_at = std.Io.Clock.real.now(self.parent.io).toSeconds() + time_s,
                                    .source = .{ .delay = time_s },
                                };
                                sch.cause = self.parent.causeOf(event);
                                try self.parent.schedules.push(self.parent.schedules_allocator, sch);
                                self.parent.announce(sch, time_s);
                                self.parent.cond.broadcast(self.parent.io);
                                return .{ .anonymous = id };
                            }

                            fn findJob(self: @This(), target: Id) ?usize {
                                var it = self.parent.schedules.iterator();
                                while (it.next()) |n| {
                                    if (n.id.eql(target)) {
                                        return it.count - 1;
                                    }
                                }
                                return null;
                            }

                            pub fn cancel(self: @This(), target: Id) ?void {
                                var schedule = self.detach(target) orelse return null;
                                schedule.deinit();
                                return {};
                            }

                            /// Takes the job out of the schedule; it won't fire. A
                            /// dynamic job's removal is announced to a test
                            /// harness (`harness.zig`, `cancelled`).
                            pub fn detach(self: @This(), target: Id) ?Schedule {
                                self.parent.mutex.lockUncancelable(self.parent.io);
                                defer self.parent.mutex.unlock(self.parent.io);
                                const index = self.findJob(target) orelse return null;
                                const schedule = self.parent.schedules.popIndex(index);
                                switch (schedule.id) {
                                    .anonymous => |a| self.parent.timers.cancelled(schedule.cause, a),
                                    .route => {},
                                }
                                self.parent.cond.broadcast(self.parent.io);
                                return schedule;
                            }

                            pub fn resurrect(self: @This(), route: RouteKeys) !void {
                                try self.parent.mutex.lock(self.parent.io);
                                defer self.parent.mutex.unlock(self.parent.io);
                                const job = self.findJob(.{ .route = route });
                                if (job != null) return;

                                const now = std.Io.Clock.real.now(self.parent.io).toSeconds();
                                const id, const schedule = blk: switch (route) {
                                    inline else => |r| {
                                        const R = Routes[@backingInt(r)];
                                        break :blk .{ R.id, R.schedule };
                                    },
                                };
                                const next = calcNext(now, .{ .schedule = schedule });
                                try self.parent.schedules.push(self.parent.schedules_allocator, .{
                                    .id = .{ .route = route },
                                    .target = .{ .route = map.get(id).? },
                                    .run_at = next,
                                    .source = .{ .schedule = schedule },
                                });
                                self.parent.cond.broadcast(self.parent.io);
                            }

                            pub fn query(self: @This(), job: Id, allocator: std.mem.Allocator) !?JobInfo {
                                try self.parent.mutex.lock(self.parent.io);
                                defer self.parent.mutex.unlock(self.parent.io);
                                const index = self.findJob(job) orelse return null;
                                return try self.snapshotLocked(self.parent.schedules.items[index], allocator);
                            }

                            /// Project one queued schedule to a caller-owned JobInfo.
                            /// `parent.mutex` must be held by the caller.
                            fn snapshotLocked(self: @This(), schedule: Schedule, allocator: std.mem.Allocator) !JobInfo {
                                _ = self;
                                const on_invoke_action: []const u8 = try switch (schedule.target) {
                                    .route => |r| allocator.print(
                                        "route '{t}'",
                                        .{r},
                                    ),
                                    .event => |e| allocator.print(
                                        "trigger '{t}'", // TODO: Maybe include some event values?
                                        .{e.event_type},
                                    ),
                                };
                                errdefer allocator.free(on_invoke_action);
                                return .{
                                    .oneshot = schedule.oneshot,
                                    .scheduled_for = schedule.run_at,
                                    .kind = @tagName(schedule.id),
                                    .id = try allocator.print(
                                        "{s}",
                                        .{switch (schedule.id) {
                                            .route => |r| @tagName(r),
                                            .anonymous => |a| a,
                                        }},
                                    ),
                                    .on_invoke_action = on_invoke_action,
                                    .source = schedule.source,
                                };
                            }

                            /// Snapshot every pending job. The `id` and `on_invoke_action`
                            /// strings in the returned JobInfos are duped into `allocator`
                            /// and owned by the caller; `kind` is static memory. Order is
                            /// heap order, not fire order.
                            pub fn list(self: @This(), allocator: std.mem.Allocator) ![]JobInfo {
                                try self.parent.mutex.lock(self.parent.io);
                                defer self.parent.mutex.unlock(self.parent.io);
                                const items = self.parent.schedules.items;
                                const out = try allocator.alloc(JobInfo, items.len);
                                var done: usize = 0;
                                errdefer {
                                    for (out[0..done]) |ji| {
                                        allocator.free(ji.id);
                                        allocator.free(ji.on_invoke_action);
                                    }
                                    allocator.free(out);
                                }
                                for (items) |sch| {
                                    out[done] = try self.snapshotLocked(sch, allocator);
                                    done += 1;
                                }
                                return out;
                            }

                            /// Fire a job ahead of schedule. This is always an *extra* run:
                            /// the scheduled entry is untouched, so a oneshot triggered early
                            /// still fires at its scheduled time as well. Null = no such job.
                            /// A queue that stays full for `push_timeout_ns` is
                            /// `error.QueueFull`: the job doesn't run (no extra run).
                            pub fn trigger(self: @This(), target: Id, extra: struct { inj: ?*dep.DepCtx = null }) !?void {
                                var ev: E = blk: {
                                    try self.parent.mutex.lock(self.parent.io);
                                    defer self.parent.mutex.unlock(self.parent.io);
                                    const index = self.findJob(target) orelse return null;
                                    break :blk eventOf(self.parent.schedules.items[index]);
                                };

                                if (extra.inj) |inj| {
                                    const p = try inj.require(core.event.Properties);
                                    if (p.correlation_id.isUnset()) {
                                        log.err("triggering a job from a handler without a correlation id (bug)", .{});
                                    }
                                    ev.properties.correlation_id = p.correlation_id;
                                }

                                // A consumer calling this can't wait for itself to
                                // make room, so a full queue is an error, not a wait.
                                try self.parent.enqueue(ev);
                                return {};
                            }
                        };

                        const Id = union(enum) {
                            route: RouteKeys,
                            anonymous: []const u8,

                            pub fn eql(self: Id, other: Id) bool {
                                if (std.meta.activeTag(self) != std.meta.activeTag(other)) return false;
                                return switch (self) {
                                    .route => |r| r == other.route,
                                    .anonymous => |a| std.mem.eql(u8, a, other.anonymous),
                                };
                            }

                            pub fn deinit(self: *Id, allocator: std.mem.Allocator) void {
                                switch (self.*) {
                                    .route => {},
                                    .anonymous => |a| {
                                        allocator.free(a);
                                    },
                                }
                            }

                            pub fn dupe(self: Id, allocator: std.mem.Allocator) !Id {
                                return switch (self) {
                                    .route => self,
                                    .anonymous => |a| .{ .anonymous = try allocator.dupe(u8, a) },
                                };
                            }
                        };

                        const Schedule = struct {
                            id: Id,
                            /// Set for anonymous ids; route ids own nothing.
                            alloc: ?std.mem.Allocator = null,
                            oneshot: bool = false,
                            run_at: i64,
                            target: union(enum) {
                                route: RouteKeys,
                                event: E,
                            },
                            source: TimingSource,
                            /// A dynamic job's: the correlation id its
                            /// announcements to a test harness carry.
                            cause: CorrelationID = .unset,

                            pub fn deinit(self: *Schedule) void {
                                if (self.alloc) |a| self.id.deinit(a);
                            }
                        };

                        const SchCtx = struct {};

                        queue: ?*MPMCQueue(E) = null,
                        io: std.Io,
                        schedules: std.PriorityQueue(Schedule, SchCtx, compareSchedule),
                        schedules_allocator: std.mem.Allocator,
                        once_allocator: std.mem.Allocator,
                        after_allocator: std.mem.Allocator,
                        /// This build's timers (`harness.zig`): whether the
                        /// loop fires jobs, and who hears of dynamic ones.
                        timers: harness.Timers,
                        cond: std.Io.Condition = .init,
                        mutex: std.Io.Mutex = .init,
                        should_run: bool = true,
                        pub const accepts = server.genAccepts(ET, EventType);

                        fn compareSchedule(_: SchCtx, a: Schedule, b: Schedule) std.math.Order {
                            if (a.run_at == b.run_at) {
                                return .eq;
                            } else if (a.run_at < b.run_at) {
                                return .lt;
                            }
                            return .gt;
                        }

                        /// `environ` names a test harness's fds in a test-client
                        /// build (`harness.zig`); a production build ignores it.
                        pub fn init(io: std.Io, allocator: TaggedAllocator, persistent_owner: *PersistentAllocator, environ: *const std.process.Environ.Map) !@This() {
                            const schedules_allocator = allocator.allocator();
                            var q = std.PriorityQueue(Schedule, SchCtx, compareSchedule).initContext(.{});
                            errdefer q.deinit(schedules_allocator);

                            const now = std.Io.Clock.real.now(io).toSeconds();
                            inline for (Routes, 0..) |R, i| {
                                const next = calcNext(now, .{ .schedule = R.schedule });
                                try q.push(schedules_allocator, .{
                                    .id = .{ .route = @fromBackingInt(@intCast(i)) },
                                    .target = .{ .route = map.get(R.id).? },
                                    .run_at = next,
                                    .source = .{ .schedule = R.schedule },
                                });
                            }
                            const once_allocator = try persistent_owner.allocatorFor(@tagName(Root.kind) ++ ":" ++ @tagName(key) ++ ":once");
                            const after_allocator = try persistent_owner.allocatorFor(@tagName(Root.kind) ++ ":" ++ @tagName(key) ++ ":after");
                            return .{
                                .io = io,
                                .schedules = q,
                                .schedules_allocator = schedules_allocator,
                                .once_allocator = once_allocator,
                                .after_allocator = after_allocator,
                                .timers = try harness.Timers.init(io, schedules_allocator, environ, @tagName(key)),
                            };
                        }

                        pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
                            _ = allocator;
                            self.mutex.lockUncancelable(self.io);
                            defer self.mutex.unlock(self.io);
                            var iter = self.schedules.iterator();
                            while (iter.next()) |*n| {
                                // HACK: Const
                                @constCast(n).deinit();
                            }
                            self.schedules.deinit(self.schedules_allocator);
                            self.timers.deinit();
                        }

                        pub fn bind(self: *@This(), queue: *MPMCQueue(E)) void {
                            self.queue = queue;
                        }

                        pub fn scheduler(self: *@This()) Scheduler {
                            return .{
                                .parent = self,
                            };
                        }

                        /// The event a job puts on the queue when it fires.
                        fn eventOf(sch: Schedule) E {
                            return switch (sch.target) {
                                .route => |route| .{
                                    .event_data = @unionInit(EV, @tagName(key), .{
                                        .trigger_job = .{ .route = route },
                                    }),
                                    .event_type = @field(ET, @tagName(key) ++ "_trigger_job"),
                                },
                                .event => |event| event,
                            };
                        }

                        /// Puts `ev` on the queue, waiting at most
                        /// `push_timeout_ns` for room: a full queue is
                        /// `error.QueueFull`, never a block or a panic.
                        fn enqueue(self: *@This(), ev: E) !void {
                            _ = self.queue.?.tryPush(self.io, ev, push_timeout_ns) catch |e| switch (e) {
                                error.WouldBlock => return error.QueueFull,
                                else => |other| return other,
                            };
                        }

                        /// The correlation id a dynamic job's announcements
                        /// carry: its event's, else a new trace rooted at
                        /// this mount's dynamic jobs.
                        fn causeOf(self: *@This(), event: E) CorrelationID {
                            if (!event.properties.correlation_id.isUnset()) return event.properties.correlation_id;
                            return CorrelationID.newRoot(self.io, 0, comptime CorrelationID.hash(@tagName(Root.kind) ++ ":" ++ @tagName(key) ++ ":dynamic"));
                        }

                        /// Tells a test harness (`harness.zig`) of a dynamic
                        /// job just scheduled. `mutex` must be held.
                        fn announce(self: *@This(), sch: Schedule, delay: ?i64) void {
                            const event = sch.target.event;
                            const route: []const u8 = if (event.event_type == @field(ET, @tagName(key) ++ "_trigger_job"))
                                @tagName(@field(event.event_data, @tagName(key)).trigger_job.route)
                            else
                                @tagName(event.event_type);
                            self.timers.scheduled(sch.cause, .{
                                .id = sch.id.anonymous,
                                .route = route,
                                .delay = delay,
                                .deadline = sch.run_at,
                            });
                        }

                        /// The control channel's `inject` (KWSPEC design §5.3):
                        /// fires the job `event` names now, as its timer
                        /// would, with its event carrying `correlation`.
                        /// `event` is `tick:NAME` for the route job NAME or
                        /// `fire:ID` for the dynamic job ID (`after`/`once`,
                        /// as announced; `harness.Target`): an id may equal a
                        /// route's name. A dynamic job is gone once fired; a
                        /// route job stays scheduled. `error.UnknownEvent`
                        /// when there is no such job (or no prefix),
                        /// `error.QueueFull` when the queue stays full for
                        /// `push_timeout_ns` (the job is not fired and stays
                        /// scheduled).
                        pub fn inject(self: *@This(), event: []const u8, correlation: CorrelationID) !void {
                            const target: Id = switch (harness.Target.parse(event) orelse return error.UnknownEvent) {
                                .tick => |name| .{ .route = std.meta.stringToEnum(RouteKeys, name) orelse return error.UnknownEvent },
                                .fire => |id| .{ .anonymous = id },
                            };
                            const sch = self.scheduler();
                            try self.mutex.lock(self.io);
                            defer self.mutex.unlock(self.io);
                            const index = sch.findJob(target) orelse return error.UnknownEvent;
                            const job = self.schedules.items[index];
                            var ev = eventOf(job);
                            ev.properties.correlation_id = correlation;
                            try self.enqueue(ev);
                            if (job.oneshot) {
                                var fired = self.schedules.popIndex(index);
                                fired.deinit();
                                self.cond.broadcast(self.io);
                            }
                        }

                        pub fn watch(
                            self: *@This(),
                            io: std.Io,
                            group: *std.Io.Group,
                            deps: anytype,
                            allocator: TaggedAllocator,
                        ) anyerror!void {
                            _ = deps;
                            _ = allocator;
                            // A test-client build never fires by itself: a
                            // harness fires jobs through `inject`.
                            if (!listen or !harness.Timers.fires_itself) return;
                            if (comptime jobs > 1) @compileError("Cron is only allowed 1 watch job.");

                            for (0..jobs) |_| {
                                try group.concurrent(io, watch_inner, .{self});
                            }
                        }

                        fn watch_inner(self: *@This()) void {
                            while (@atomicLoad(bool, &self.should_run, .acquire)) {
                                self.watch_failing() catch |e| {
                                    log.err("Cron loop failed with: {t}", .{e});
                                };
                            }
                        }

                        fn jobName(sch: Schedule) []const u8 {
                            return switch (sch.id) {
                                .route => |r| @tagName(r),
                                .anonymous => |a| a,
                            };
                        }

                        fn watch_failing(self: *@This()) !void {
                            const fired: Schedule = blk: {
                                try self.mutex.lock(self.io);
                                defer self.mutex.unlock(self.io);
                                while (true) {
                                    if (!@atomicLoad(bool, &self.should_run, .acquire)) return;
                                    const head = self.schedules.peek() orelse {
                                        try self.cond.wait(self.io, &self.mutex);
                                        continue;
                                    };
                                    const now = std.Io.Clock.real.now(self.io).toSeconds();
                                    if (head.run_at <= now) {
                                        const sch = self.schedules.pop().?;
                                        if (!sch.oneshot) {
                                            var next = sch;
                                            next.run_at = calcNext(@max(now, sch.run_at), sch.source);
                                            log.debug("Scheduling job '{s}' to fire in {d} seconds.", .{ jobName(sch), @max(0, next.run_at - now) });
                                            self.schedules.push(self.schedules_allocator, next) catch unreachable;
                                        }
                                        break :blk sch;
                                    }
                                    log.debug("Job '{s}' to fire in {d} seconds.", .{ jobName(head), head.run_at - now });
                                    // Monotonic (`.awake`) delay, as before: the wakeup is re-evaluated against
                                    // wall-clock time on every pass, so a clock jump is noticed one period late.
                                    self.cond.waitTimeout(self.io, &self.mutex, .{ .duration = .{
                                        .raw = .fromSeconds(@max(0, head.run_at - now)),
                                        .clock = .awake,
                                    } }) catch |e| switch (e) {
                                        // We are using timeout to signal when we should run next rather than an error condition
                                        error.Timeout => {},
                                        error.Canceled => |c| return c,
                                    };
                                }
                            };

                            const name = jobName(fired);
                            defer if (fired.oneshot) {
                                var sch = fired;
                                sch.deinit();
                            };
                            switch (fired.target) {
                                .route => |route| {
                                    const data = @unionInit(EV, @tagName(key), .{
                                        .trigger_job = .{
                                            .route = route,
                                        },
                                    });
                                    _ = try self.queue.?.push(self.io, .{
                                        .event_type = @field(ET, @tagName(key) ++ "_trigger_job"),
                                        .event_data = data,
                                    });
                                    log.debug("Job {s} queued successfully.", .{name});
                                },
                                .event => |event| {
                                    _ = try self.queue.?.push(self.io, event);
                                    log.debug("Event {s} queued successfully.", .{name});
                                },
                            }
                        }

                        pub fn stop(self: *@This()) void {
                            @atomicStore(bool, &self.should_run, false, .release);
                            self.cond.broadcast(self.io);
                        }

                        pub fn handle(self: *@This(), comptime ehint: ET, event: E, inj: *dep.DepCtx) anyerror!void {
                            const et: EventType = comptime @fromBackingInt(@intCast(@backingInt(ehint)));
                            const ev: EventValues = @field(event.event_data, @tagName(key));
                            _ = self;

                            switch (et) {
                                inline .trigger_job => {
                                    switch (ev.trigger_job.route) {
                                        inline else => |r| {
                                            const R = comptime Routes[@backingInt(r)];
                                            _ = try core.event.stampRoute(inj, client_name, @tagName(Root.kind), @tagName(key), R.id);
                                            try R.call(inj, .{});
                                        },
                                    }
                                },
                            }
                        }
                    };
                }
            };
        }
    };

    return H.CronHandler;
}

pub const CapabilityType = enum { name };

pub const Capability = union(CapabilityType) {
    name: []const u8,
};

pub fn From(comptime Container: type) []type {
    const routes = comptime blk: {
        var rp = RouteParser(){ .routes = &.{} };

        for (std.meta.declarations(Container)) |d| {
            if (@typeInfo(@TypeOf(@field(Container, d))) != .@"fn") continue;
            rp = rp.parse(Container, d);
        }

        break :blk rp.routes;
    };

    return routes;
}

pub fn RouteBase(
    comptime sched: CronTemplate.VM.Schedule,
    comptime HandlerFac: anytype,
    comptime parsed_id: []const u8,
    comptime route_meta: Meta,
) type {
    return struct {
        pub const Handler = HandlerFac(@This());
        pub const schedule = sched;
        pub const id = parsed_id;
        pub const meta = route_meta;

        pub const CallContext = Handler.CallContext;
        pub const Dependencies = Handler.Dependencies;
        pub const call = Handler.call;
        pub const name = Handler.name;

        pub fn swap(comptime NextHandler: anytype) type {
            return RouteBase(
                schedule,
                NextHandler,
                parsed_id,
                route_meta,
            );
        }

        pub fn wrap(comptime NextHandlerFac: anytype) type {
            return RouteBase(
                schedule,
                NextHandlerFac(HandlerFac).make,
                parsed_id,
                route_meta,
            );
        }

        pub fn requires(comptime ct: anytype) void {
            if (comptime !core.meta.hasKey(CapabilityType, ct)) {
                @compileError(
                    "Required capability '" ++ @tagName(ct) ++ "' is not supported by CRON routes.",
                );
            }
        }

        pub fn satisfies(comptime ct: anytype) bool {
            return core.meta.hasKey(CapabilityType, ct);
        }

        pub fn mod(
            comptime capability: Capability,
        ) type {
            return switch (capability) {
                inline .name => |n| RouteBase(
                    schedule,
                    HandlerFac,
                    n,
                    route_meta,
                ),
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
                @setEvalBranchQuota(10000);
                const tokens = CronTemplate.Lexer.lex(fnname);
                const ast = CronTemplate.Parser.parse(tokens);
                const schedule = CronTemplate.VM.evalToplevel(ast);
                const job_name = schedule.name orelse @compileError("Cron routes must have names.");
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
                                return allocator.print("cron: {s}", .{job_name});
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

                const RB = RouteBase(schedule, H.make, job_name, .{
                    .raw = fnname,
                    .expression = std.mem.trim(u8, fnname[job_name.len..], " "),
                });

                return self.extend(RB);
            }
        }
    };
}

pub fn calcNext(timestamp: i64, source: TimingSource) i64 {
    switch (source) {
        .delay => |delay| return timestamp + delay,
        .schedule => |schedule| {
            var candidate = timestamp + 1; // Start checking from next second
            while (true) {
                const n = nextOffset(schedule, candidate);
                if (n == 0) {
                    return candidate;
                }
                candidate += n;
            }
        },
    }
}

test "Calculate next: 0 */5 * * * *" {
    const template = comptime CronTemplate.Lexer.lex("job 0 */5 * * * *");
    const ast = comptime CronTemplate.Parser.parse(template);

    const schedule = comptime CronTemplate.VM.evalToplevel(ast);

    try std.testing.expectEqual(
        300,
        calcNext(0, .{ .schedule = schedule }),
    );
    try std.testing.expectEqual(
        600,
        calcNext(300, .{ .schedule = schedule }),
    );

    try std.testing.expectEqual(
        300,
        calcNext(5, .{ .schedule = schedule }),
    );

    try std.testing.expectEqual(
        300,
        calcNext(299, .{ .schedule = schedule }),
    );

    try std.testing.expectEqual(
        3600,
        calcNext(3300, .{ .schedule = schedule }),
    );

    try std.testing.expectEqual(
        24 * 3600,
        calcNext(24 * 3600 - 300, .{ .schedule = schedule }),
    );

    try std.testing.expectEqual(
        31 * 24 * 3600,
        calcNext(31 * 24 * 3600 - 300, .{ .schedule = schedule }),
    );

    try std.testing.expectEqual(
        365 * 24 * 3600,
        calcNext(365 * 24 * 3600 - 300, .{ .schedule = schedule }),
    );
}

test "Calculate next: 30 */5 * * * * (second-level offset)" {
    const template = comptime CronTemplate.Lexer.lex("job 30 */5 * * * *");
    const ast = comptime CronTemplate.Parser.parse(template);
    const schedule = comptime CronTemplate.VM.evalToplevel(ast);

    // Second 30 of minute 0
    try std.testing.expectEqual(
        30,
        calcNext(0, .{ .schedule = schedule }),
    );

    // Second 30 of minute 5
    try std.testing.expectEqual(
        330,
        calcNext(30, .{ .schedule = schedule }),
    );

    // From middle of minute 5, still lands on second 30
    try std.testing.expectEqual(
        330,
        calcNext(300, .{ .schedule = schedule }),
    );

    // Second 30 of minute 10
    try std.testing.expectEqual(
        630,
        calcNext(330, .{ .schedule = schedule }),
    );
}

test "Calculate next: 0 0 0 1 * * (monthly on the 1st)" {
    const template = comptime CronTemplate.Lexer.lex("job 0 0 0 1 * *");
    const ast = comptime CronTemplate.Parser.parse(template);
    const schedule = comptime CronTemplate.VM.evalToplevel(ast);

    const jan1: i64 = 0;
    const feb1: i64 = 31 * 24 * 3600;
    const mar1: i64 = (31 + 28) * 24 * 3600;
    const apr1: i64 = (31 + 28 + 31) * 24 * 3600;

    // Jan 1 00:00:00 → Feb 1 00:00:00
    try std.testing.expectEqual(feb1, calcNext(jan1, .{ .schedule = schedule }));

    // Feb 1 00:00:00 → Mar 1 00:00:00
    try std.testing.expectEqual(mar1, calcNext(feb1, .{ .schedule = schedule }));

    // Mar 1 00:00:00 → Apr 1 00:00:00
    try std.testing.expectEqual(apr1, calcNext(mar1, .{ .schedule = schedule }));

    // Jan 31 23:59:59 → Feb 1 00:00:00
    try std.testing.expectEqual(feb1, calcNext(feb1 - 1, .{ .schedule = schedule }));
}

test "Calculate next: 0 0 12 * * * (daily at noon)" {
    const template = comptime CronTemplate.Lexer.lex("job 0 0 12 * * *");
    const ast = comptime CronTemplate.Parser.parse(template);
    const schedule = comptime CronTemplate.VM.evalToplevel(ast);

    const noon: i64 = 12 * 3600;

    // Midnight → same day noon
    try std.testing.expectEqual(noon, calcNext(0, .{ .schedule = schedule }));

    // Noon → next day noon
    try std.testing.expectEqual(noon + 24 * 3600, calcNext(noon, .{ .schedule = schedule }));

    // 1pm → next day noon
    try std.testing.expectEqual(noon + 24 * 3600, calcNext(13 * 3600, .{ .schedule = schedule }));
}

fn nextOffset(schedule: CronTemplate.VM.Schedule, timestamp: i64) i64 {
    // NOTE: This is probably incorrect. But my brain hurty.
    // TODO: Implement DoW. It's weirdly useful in corpo shit since weekends
    // but outside of that is kinda useless. Still should be supported though.
    const epoch = std.time.epoch.EpochSeconds{
        .secs = @intCast(timestamp),
    };
    const second = epoch.getDaySeconds().getSecondsIntoMinute();
    const soffset = @ctz(schedule.seconds >> second);
    const minute = epoch.getDaySeconds().getMinutesIntoHour();
    const moffset = @ctz(schedule.minutes >> minute);
    const hour = epoch.getDaySeconds().getHoursIntoDay();
    const hoffset = @ctz(schedule.hours >> hour);
    const epoch_year = epoch.getEpochDay().calculateYearDay();
    const epoch_month = epoch_year.calculateMonthDay().month;
    const day = epoch_year.calculateMonthDay().day_index;
    const daysInMonth = std.time.epoch.getDaysInMonth(epoch_year.year, epoch_month);
    const doffset = @ctz(schedule.daysOfMonth >> day);
    const month = epoch_month.numeric() - 1;
    const mthoffset = @ctz(schedule.months >> month);

    if (soffset +| second < 59 and second != 59 and soffset != 0) {
        // There is still a next second that will match.
        return @as(i64, soffset);
    }
    // No seconds left that will match.

    if (moffset +| minute < 59 and minute != 59 and moffset != 0) {
        return @as(i64, moffset) * 60 - second;
    }

    if (hoffset +| hour < 23 and hour != 23 and hoffset != 0) {
        return @as(i64, hoffset) * 60 * 60 - @as(i64, minute) * 60 - second;
    }

    if (doffset != 0 and doffset +| day < daysInMonth) {
        return @as(i64, doffset) * 24 * 60 * 60 - @as(i64, hour) * 60 * 60 - @as(i64, minute) * 60 - second;
    }

    if (mthoffset != 0 and mthoffset +| month < 11 and month != 11) {
        // We calculate the minimum safe offset to jump by.
        // All months have at least 28 days so this is safe.
        // This lets us hone in on the correct date with the next iteration without
        // complex date calculations.
        const total = @as(i64, 28) * mthoffset * 24 * 60 * 60;

        return total - @as(i64, day) * 24 * 60 * 60 - @as(i64, hour) * 60 * 60 - @as(i64, minute) * 60 - @as(i64, second);
    }

    if (mthoffset >= 11) {
        return (12 - @as(i64, month)) * 28 * 24 * 60 * 60;
    }

    if (doffset >= daysInMonth) {
        return (@as(i64, daysInMonth) - day) * 24 * 60 * 60;
    }

    if (hoffset >= 23) {
        return (@as(i64, 24) - hour) * 60 * 60;
    }

    if (moffset >= 59) {
        return (@as(i64, 60) - minute) * 60;
    }

    if (soffset >= 59) {
        return @as(i64, 60) - second;
    }

    return 0;
}

comptime {
    const Drv = Driver
        .new(.cron)
        .listen(false)
        .jobs(0)
        .routes(&.{})
        .build();

    core.driver.AssertDriver(Drv, .cron);
}

// Ref all decls
comptime {
    const Rs = struct {
        pub fn @"simple 0 */5 * * * *"() void {}
        pub fn @"withDI 0 0 12 * * *"(dependency: i64) void {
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
        .new(.cron)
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
    _ = Sch(.cron);

    // Shim machinery: generics are lazily analyzed, so force instantiation
    // against the dummy driver's real scheduler type.
    const Bridge = SchedulerBridge(Sch(.cron));
    const Ctx = BridgeShimCtx(Sch(.cron));
    _ = &Bridge.toShim;
    _ = &Ctx.shimSchedulerFac;

    _ = E;
}

var test_persistent: PersistentAllocator = undefined;
fn testTagged(backing: std.mem.Allocator) TaggedAllocator {
    test_persistent = .init(std.testing.io, backing);
    return test_persistent.suballocator("test") catch unreachable;
}

/// A test's cron mount's (key `cron`) environment. In a test-client build it
/// names a harness's fds (`KW_TEST_CLIENT_CRON`); what the mount writes
/// there is collected until it closes them (`finish`).
const TestEnv = struct {
    environ: std.process.Environ.Map,
    /// The harness's ends (test client only).
    from_sut: ?std.Io.File = null,
    to_sut: ?std.Io.File = null,
    drain: ?std.Io.Future(anyerror![]u8) = null,

    fn init(self: *TestEnv) !void {
        self.* = .{ .environ = .init(std.testing.allocator) };
        if (!harness.test_client) return;
        const out = try core.test_client.testPipe();
        const in = try core.test_client.testPipe();
        self.from_sut = out[0];
        self.to_sut = in[1];
        var buf: [64]u8 = undefined;
        try self.environ.put("KW_TEST_CLIENT_CRON", try core.test_client.fdsValue(&buf, in[0], out[1]));
        self.drain = try std.testing.io.concurrent(readAll, .{out[0]});
    }

    fn readAll(file: std.Io.File) anyerror![]u8 {
        var buf: [1024]u8 = undefined;
        var r = file.readerStreaming(std.testing.io, &buf);
        return r.interface.allocRemaining(std.testing.allocator, .unlimited);
    }

    /// Once the mount is deinitialised: the bytes it wrote to the harness
    /// (empty in a production build). The caller frees them.
    fn finish(self: *TestEnv) ![]u8 {
        var drain = self.drain orelse return std.testing.allocator.alloc(u8, 0);
        self.drain = null;
        return drain.await(std.testing.io);
    }

    fn deinit(self: *TestEnv) void {
        const io = std.testing.io;
        if (self.drain) |*d| {
            if (d.cancel(io)) |bytes| std.testing.allocator.free(bytes) else |_| {}
        }
        if (self.from_sut) |f| f.close(io);
        if (self.to_sut) |f| f.close(io);
        self.environ.deinit();
    }
};

test "once schedules the next matching second" {
    const Rs = struct {
        pub fn @"tick * * * * * *"() void {}
    };
    const Drv = comptime Driver.new(.cron).listen(false).jobs(0).routes(From(Rs)).build();
    const Ds = comptime core.driver.Drivers.new().client(.{ .name = "test" }).registerHandler(Drv);
    const ET = Ds.EventList();
    const EV = Ds.EventValues();
    const Handler = Ds.Handlers(ET, EV)[1];
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    var h = try Handler.init(std.testing.io, testTagged(std.testing.allocator), &test_persistent, &env.environ);
    defer test_persistent.deinit();
    defer h.deinit(std.testing.allocator);
    const scheduler = h.scheduler();
    const event = Event(ET, EV){
        .event_type = .cron_trigger_job,
        .event_data = .{ .cron = .{ .trigger_job = .{ .route = .tick } } },
    };

    // Retry if the wall clock crosses a second during the call, so the
    // assertion compares against the same second that once observed.
    for (0..10) |_| {
        const before = std.Io.Clock.real.now(std.testing.io).toSeconds();
        const id = try scheduler.once("* * * * * *", event);
        const after = std.Io.Clock.real.now(std.testing.io).toSeconds();
        var scheduled = scheduler.detach(id) orelse return error.TestUnexpectedResult;
        defer scheduled.deinit();
        if (before != after) continue;
        try std.testing.expectEqual(before + 1, scheduled.run_at);
        try std.testing.expect(scheduled.oneshot);
        return;
    }
    return error.TestUnexpectedResult;
}

test "SchedulerShim: list/query/cancel/resurrect through the erased vtable" {
    const Rs = struct {
        pub fn @"simple 0 */5 * * * *"() void {}
        pub fn @"withDI 0 0 12 * * *"(dependency: i64) void {
            _ = dependency;
        }
    };

    const Drv = comptime Driver
        .new(.cron)
        .listen(false)
        .jobs(0)
        .routes(From(Rs))
        .build();

    const Ds = comptime core.driver.Drivers.new().client(.{ .name = "test" }).registerHandler(Drv);
    // Index 0 is the auto-seeded internal driver; our cron handler is at 1.
    const Handler = Ds.Handlers(Ds.EventList(), Ds.EventValues())[1];
    const a = std.testing.allocator;

    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    var h = try Handler.init(std.testing.io, testTagged(a), &test_persistent, &env.environ);
    defer test_persistent.deinit();
    defer h.deinit(a);

    var bridge = SchedulerBridge(@TypeOf(h.scheduler())){ .real = h.scheduler() };
    const shim = bridge.toShim();

    // Both static route jobs are visible through the erased list.
    {
        const jobs = try shim.list(a);
        defer {
            for (jobs) |ji| {
                a.free(ji.id);
                a.free(ji.on_invoke_action);
            }
            a.free(jobs);
        }
        try std.testing.expectEqual(@as(usize, 2), jobs.len);
        for (jobs) |ji| {
            try std.testing.expectEqualStrings("route", ji.kind);
            try std.testing.expect(std.mem.eql(u8, ji.id, "simple") or std.mem.eql(u8, ji.id, "withDI"));
            try std.testing.expect(!ji.oneshot);
        }
    }

    // Query by route name; unknown names are not-found, not errors.
    {
        const ji = (try shim.query(.{ .route = "simple" }, a)).?;
        defer {
            a.free(ji.id);
            a.free(ji.on_invoke_action);
        }
        try std.testing.expectEqualStrings("simple", ji.id);
    }
    try std.testing.expectEqual(@as(?JobInfo, null), try shim.query(.{ .route = "nonsense" }, a));
    try std.testing.expectEqual(@as(?JobInfo, null), try shim.query(.{ .anonymous = "nope" }, a));

    // Cancel a route job, confirm it is gone, resurrect it, confirm it is back.
    try std.testing.expect(shim.cancel(.{ .route = "simple" }) != null);
    try std.testing.expectEqual(@as(?JobInfo, null), try shim.query(.{ .route = "simple" }, a));
    try std.testing.expect(shim.cancel(.{ .route = "simple" }) == null);

    try shim.resurrect("simple");
    {
        const ji = (try shim.query(.{ .route = "simple" }, a)).?;
        defer {
            a.free(ji.id);
            a.free(ji.on_invoke_action);
        }
        try std.testing.expectEqualStrings("simple", ji.id);
    }
    try std.testing.expectError(error.UnknownRoute, shim.resurrect("nonsense"));

    // Trigger's not-found paths return before touching the (unbound) queue.
    try std.testing.expect((try shim.trigger(.{ .route = "nonsense" }, null)) == null);
    try std.testing.expect((try shim.trigger(.{ .anonymous = "nope" }, null)) == null);
}

/// A mount `cron` for the inject/queue tests, with its handler and a queue
/// of `slots` events bound to it.
fn TestMount(comptime slots: usize) type {
    const Rs = struct {
        pub fn @"tick 0 0 12 * * *"() void {}
        pub fn @"fired 0 0 12 * * *"() void {}
    };
    return TestMountOf(slots, From(Rs));
}

/// `TestMount` with the routes `Rts`, which must have a `fired`.
fn TestMountOf(comptime slots: usize, comptime Rts: []const type) type {
    const Drv = Driver.new(.cron).listen(true).jobs(1).routes(Rts).build();
    const Ds = core.driver.Drivers.new().client(.{ .name = "test" }).registerHandler(Drv);
    return struct {
        pub const ET = Ds.EventList();
        pub const EV = Ds.EventValues();
        pub const E = Event(ET, EV);
        pub const Handler = Ds.Handlers(ET, EV)[1];
        pub const Queue = MPMCQueue(E);
        pub const RouteKeys = @FieldType(@FieldType(@FieldType(EV, "cron"), "trigger_job"), "route");

        slots: [slots]E = undefined,
        occupancy: [slots]Queue.Occupancy = undefined,
        queue: Queue = undefined,
        handler: Handler = undefined,

        /// Initialises in place: the queue points into `self`.
        pub fn init(self: *@This(), environ: *const std.process.Environ.Map) !void {
            self.queue = .init(&self.slots, &self.occupancy);
            self.handler = try Handler.init(std.testing.io, testTagged(std.testing.allocator), &test_persistent, environ);
            self.handler.bind(&self.queue);
        }

        pub fn deinit(self: *@This()) void {
            self.handler.deinit(std.testing.allocator);
            test_persistent.deinit();
        }

        pub fn routeEvent(route: RouteKeys) E {
            return .{ .event_type = .cron_trigger_job, .event_data = .{ .cron = .{ .trigger_job = .{ .route = route } } } };
        }

        pub fn routeOf(ev: E) RouteKeys {
            return ev.event_data.cron.trigger_job.route;
        }
    };
}

test "a full queue: trigger and inject fail with error.QueueFull and fire nothing, never a panic" {
    const M = TestMount(2);
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    var m: M = .{};
    try m.init(&env.environ);
    defer m.deinit();
    const scheduler = m.handler.scheduler();
    const io = std.testing.io;
    const id = CorrelationID.newSyntheticRoot(io, 0, CorrelationID.hash("harness"));

    // Room for two; then the queue is full and nobody drains it.
    try std.testing.expect((try scheduler.trigger(.{ .route = .tick }, .{})) != null);
    try m.handler.inject("tick:tick", id);
    try std.testing.expectError(error.QueueFull, scheduler.trigger(.{ .route = .tick }, .{}));
    try std.testing.expectError(error.QueueFull, m.handler.inject("tick:tick", id));

    // A dynamic job whose firing didn't fit stays scheduled, to be fired later.
    const job = try scheduler.after(30, M.routeEvent(.fired));
    var buf: [64]u8 = undefined;
    const fire = try std.fmt.bufPrint(&buf, "fire:{s}", .{job.anonymous});
    const job_name = try std.testing.allocator.dupe(u8, job.anonymous);
    defer std.testing.allocator.free(job_name);
    try std.testing.expectError(error.QueueFull, m.handler.inject(fire, id));
    _ = m.queue.tryPop(io, 0).?;
    try m.handler.inject(fire, id);
    try std.testing.expectEqual(@as(?JobInfo, null), try scheduler.query(.{ .anonymous = job_name }, std.testing.allocator));
}

test "inject fires a route job (it stays scheduled) or a dynamic job by id (it is gone), carrying the given correlation id" {
    const M = TestMount(8);
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    var m: M = .{};
    try m.init(&env.environ);
    var live = true;
    defer if (live) m.deinit();
    const scheduler = m.handler.scheduler();
    const io = std.testing.io;
    const a = std.testing.allocator;

    // A route job, by `tick:` and its name: its event carries the harness's
    // id as is.
    const tick_id = CorrelationID.newSyntheticRoot(io, 0, CorrelationID.hash("harness:tick"));
    try m.handler.inject("tick:tick", tick_id);
    const tick = m.queue.tryPop(io, 0).?;
    try std.testing.expectEqual(M.ET.cron_trigger_job, tick.event_type);
    try std.testing.expectEqual(.tick, M.routeOf(tick));
    try std.testing.expectEqual(tick_id, tick.properties.correlation_id);
    try std.testing.expect(tick.properties.correlation_id.isSynthetic());
    const ji = (try scheduler.query(.{ .route = .tick }, a)).?;
    a.free(ji.id);
    a.free(ji.on_invoke_action);

    // A dynamic job, by `fire:` and the id `after` returned; the app's event
    // names its trace, so the announcement carries it.
    const app_id = CorrelationID.newRoot(io, 0, CorrelationID.hash("app"));
    var planned = M.routeEvent(.fired);
    planned.properties.correlation_id = app_id;
    const before = std.Io.Clock.real.now(io).toSeconds();
    const job = try scheduler.after(30, planned);
    const after_ = std.Io.Clock.real.now(io).toSeconds();
    const job_name = try a.dupe(u8, job.anonymous);
    defer a.free(job_name);
    var buf: [64]u8 = undefined;
    const fire = try std.fmt.bufPrint(&buf, "fire:{s}", .{job_name});
    var wrong_buf: [64]u8 = undefined;
    const wrong_kind = try std.fmt.bufPrint(&wrong_buf, "tick:{s}", .{job_name});
    const fire_id = CorrelationID.newSyntheticRoot(io, 0, CorrelationID.hash("harness:fire"));
    // A bare id or the wrong kind names no job.
    try std.testing.expectError(error.UnknownEvent, m.handler.inject(job_name, fire_id));
    try std.testing.expectError(error.UnknownEvent, m.handler.inject(wrong_kind, fire_id));
    try m.handler.inject(fire, fire_id);
    const fired = m.queue.tryPop(io, 0).?;
    try std.testing.expectEqual(.fired, M.routeOf(fired));
    try std.testing.expectEqual(fire_id, fired.properties.correlation_id);
    // Fired once: gone.
    try std.testing.expectEqual(@as(?JobInfo, null), try scheduler.query(.{ .anonymous = job_name }, a));
    try std.testing.expectError(error.UnknownEvent, m.handler.inject(fire, fire_id));
    try std.testing.expectError(error.UnknownEvent, m.handler.inject("tick:nope", fire_id));
    try std.testing.expectError(error.UnknownEvent, m.handler.inject("tick", fire_id));
    try std.testing.expectEqual(@as(?M.E, null), m.queue.tryPop(io, 0));

    // A dynamic job cancelled before it fires; its event names no trace.
    const once = try scheduler.once("* * * * * *", M.routeEvent(.tick));
    const once_name = try a.dupe(u8, once.anonymous);
    defer a.free(once_name);
    try std.testing.expect(scheduler.cancel(once) != null);

    live = false;
    m.deinit();
    const bytes = try env.finish();
    defer a.free(bytes);
    if (!harness.test_client) {
        try std.testing.expectEqual(@as(usize, 0), bytes.len);
        return;
    }
    // Test client: the harness heard of both dynamic jobs, and of the
    // cancelled one's cancellation; a fired job is not cancelled.
    var r: core.reader.Reader(harness.Ops) = .{ .buffer = bytes, .allocator = a };
    const header = try r.header();
    try std.testing.expectEqualStrings(harness.driver_name, header.driver);

    const scheduled = (try r.next()).?;
    try std.testing.expectEqual(harness.Ops.scheduled, scheduled.op);
    try std.testing.expectEqualSlices(u8, &app_id.toBytes(), scheduled.correlation);
    try std.testing.expectEqualStrings(job_name, try r.str());
    try std.testing.expectEqualStrings("fired", try r.str());
    try std.testing.expectEqual(@as(?i64, 30), try r.intOpt(i64));
    const deadline = try r.int(i64);
    try std.testing.expect(deadline >= before + 30 and deadline <= after_ + 30);

    const once_scheduled = (try r.next()).?;
    try std.testing.expectEqual(harness.Ops.scheduled, once_scheduled.op);
    const once_cause = once_scheduled.correlation;
    try std.testing.expectEqualStrings(once_name, try r.str());
    try std.testing.expectEqualStrings("tick", try r.str());
    try std.testing.expectEqual(@as(?i64, null), try r.intOpt(i64));
    _ = try r.int(i64);

    const cancelled = (try r.next()).?;
    try std.testing.expectEqual(harness.Ops.cancelled, cancelled.op);
    try std.testing.expectEqualSlices(u8, once_cause, cancelled.correlation);
    try std.testing.expectEqualStrings(once_name, try r.str());
    try std.testing.expectEqual(null, try r.next());
}

test "inject: an `after` id equal to a route's name; `tick:` fires the route job, `fire:` the dynamic one" {
    const Rs = struct {
        pub fn @"shadow 0 0 12 * * *"() void {}
        pub fn @"fired 0 0 12 * * *"() void {}
    };
    const rts = comptime From(Rs);
    // The route takes the name of an `after` id this test reaches.
    const M = TestMountOf(8, &.{ rts[0].mod(.{ .name = "cron_trigger_job_after_100" }), rts[1] });
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    var m: M = .{};
    try m.init(&env.environ);
    defer m.deinit();
    const scheduler = m.handler.scheduler();
    const io = std.testing.io;
    const a = std.testing.allocator;
    const id = CorrelationID.newSyntheticRoot(io, 0, CorrelationID.hash("harness"));

    // `after` ids count up from one sequence, shared with the other tests:
    // schedule (and cancel) jobs until one gets the route's name.
    const job = for (0..101) |_| {
        const j = try scheduler.after(30, M.routeEvent(.fired));
        if (std.mem.eql(u8, j.anonymous, "cron_trigger_job_after_100")) break j;
        if (scheduler.cancel(j) == null) return error.TestUnexpectedResult;
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("cron_trigger_job_after_100", job.anonymous);

    // `tick:` is the route job: it fires, and the dynamic job is untouched.
    try m.handler.inject("tick:cron_trigger_job_after_100", id);
    try std.testing.expectEqual(.cron_trigger_job_after_100, M.routeOf(m.queue.tryPop(io, 0).?));
    const dynamic = (try scheduler.query(.{ .anonymous = "cron_trigger_job_after_100" }, a)).?;
    a.free(dynamic.id);
    a.free(dynamic.on_invoke_action);

    // `fire:` is the dynamic job: its event fires, and it is gone; the route
    // job stays.
    try m.handler.inject("fire:cron_trigger_job_after_100", id);
    try std.testing.expectEqual(.fired, M.routeOf(m.queue.tryPop(io, 0).?));
    try std.testing.expectEqual(@as(?JobInfo, null), try scheduler.query(.{ .anonymous = "cron_trigger_job_after_100" }, a));
    const route = (try scheduler.query(.{ .route = .cron_trigger_job_after_100 }, a)).?;
    a.free(route.id);
    a.free(route.on_invoke_action);
    try std.testing.expectError(error.UnknownEvent, m.handler.inject("fire:cron_trigger_job_after_100", id));
    try m.handler.inject("tick:cron_trigger_job_after_100", id);
    try std.testing.expectEqual(.cron_trigger_job_after_100, M.routeOf(m.queue.tryPop(io, 0).?));
}

test "once: two unnamed schedules of a mount get different ids" {
    const M = TestMount(8);
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    var m: M = .{};
    try m.init(&env.environ);
    defer m.deinit();
    const scheduler = m.handler.scheduler();
    const first = try scheduler.once("1 2 3 * * *", M.routeEvent(.fired));
    const second = try scheduler.once("4 5 6 * * *", M.routeEvent(.fired));
    try std.testing.expect(!std.mem.eql(u8, first.anonymous, second.anonymous));
    try std.testing.expect(scheduler.cancel(second) != null);
    try std.testing.expect(scheduler.cancel(first) != null);
}
