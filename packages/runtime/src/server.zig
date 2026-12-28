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

const builtin = @import("builtin");
const std = @import("std");
const klib = @import("klib");

const log = std.log.scoped(.server);

const core = @import("kw-core");
const metric_identity = core.metric_identity;
const metric_sources = core.metric_sources;
const allocator_metrics = @import("allocator_metrics.zig");
const Drivers = core.driver.Drivers;
const Event = core.event.Event;
const Props = core.event.Properties;
const dep = core.deps;

const shared = core.shared;
const MCMPQueue = core.queue.StaticStrict;

const kwev = @import("kw-kwev");
const recorder = kwev.recorder;
const control = @import("control.zig");
const CorrelationID = core.correlation.CorrelationID;

pub const Root = @This();

/// Configuration for the base server itself. Apps expose it in their config
/// file and register it like any other config subtree:
/// `.with(.all, kwatcher.default.config(kwatcher.server.Config, "server"), allocator)`.
/// When no app registers it, every option falls back to its default.
pub const Config = struct {
    kwev: struct {
        /// The directory event recordings are written to. Created on
        /// startup if missing.
        base_dir: []const u8 = ".",
    } = .{},
};

const MetricsIdentity = struct {
    client_id: metric_identity.ClientIdSource = .{ .fixed = metric_identity.unknown },
    host_buf: [256]u8 = undefined,
    host_len: usize = 0,

    pub fn init() MetricsIdentity {
        // The hostname helper returns a trimmed allocation on Windows. Own its
        // backing storage with an arena instead of freeing the trimmed slice.
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var result: MetricsIdentity = .{};
        if (klib.host.hostname(a)) |hostname| {
            if (hostname.len <= result.host_buf.len) {
                @memcpy(result.host_buf[0..hostname.len], hostname);
                result.host_len = hostname.len;
            }
        } else |err| log.warn("Could not read metrics hostname: {t}", .{err});

        return result;
    }

    pub fn bindClientId(self: *MetricsIdentity, deps: anytype) !void {
        // Resolve only the static source at startup. Captures never enter DI.
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        var ctx = try deps.compile(.internal, .static, arena.allocator());
        if (ctx.contains(metric_identity.ClientIdSource)) self.client_id = try ctx.require(metric_identity.ClientIdSource);
    }

    fn host(self: *const MetricsIdentity) []const u8 {
        return if (self.host_len > 0) self.host_buf[0..self.host_len] else metric_identity.unknown;
    }
};

pub fn Server(comptime _Deps: type, comptime D: Drivers) type {
    const EventType = D.EventList();
    const EventValues = D.EventValues();
    const E = Event(EventType, EventValues);
    const Handlers = D.Handlers(EventType, EventValues);
    const RouteSnapshots = blk: {
        var types: [Handlers.len]type = undefined;
        for (Handlers, 0..) |H, i| {
            types[i] = if (@hasDecl(H, "snapshotRouteMetrics")) @typeInfo(@TypeOf(H.snapshotRouteMetrics)).@"fn".return_type.? else void;
        }
        break :blk @Tuple(&types);
    };
    const DriverSnapshots = blk: {
        var types: [Handlers.len]type = undefined;
        for (Handlers, 0..) |H, i| {
            if (@hasDecl(H, "snapshotDriverMetrics")) {
                const Result = @typeInfo(@TypeOf(H.snapshotDriverMetrics)).@"fn".return_type.?;
                const Values = @typeInfo(Result).optional.child;
                types[i] = ?struct { driver: []const u8, values: Values };
            } else {
                types[i] = void;
            }
        }
        break :blk @Tuple(&types);
    };
    const SchCtx = D.SchedulerCtx();
    // The internal driver is always seeded, so its scheduler is always available
    // to bridge into the type-erased shim that framework-level routes depend on.
    const InternalScheduler = D.Schedulers()[@backingInt(@as(D.DriverKeys(), .internal))];
    const ShimCtx = core.scheduler.BridgeShimCtx(InternalScheduler);
    const Deps = comptime blk: {
        var Dm = _Deps;
        // The process I/O instance and environment, owned by main and handed
        // to every driver `init`/`watch` and to route handlers through DI.
        // Declared first because `bind` registers them first (the hub's
        // teardown relies on declaration order matching registration order).
        Dm = Dm.Static(.all, *core.IoCtx);
        Dm = Dm.Static(.all, *core.EnvCtx);
        for (SchCtx) |S| {
            Dm = Dm.Static(.all, *S);
        }
        Dm = Dm.Static(.all, *ShimCtx);
        break :blk Dm;
    };
    Deps.verify();
    return struct {
        const Self = @This();

        pub const MetricsSnapshot = struct {
            /// Inherited by every series in the capture. Producers contribute
            /// only source-specific data and cannot override these labels.
            labels: metric_identity.Labels,
            routes: RouteSnapshots,
            /// Native non-route values in mounted driver order. Each group
            /// contributes its required `driver` label to every series.
            drivers: DriverSnapshots,
            allocators: allocator_metrics.Snapshot,
            components: []const metric_sources.Group,
            component_arena: std.heap.ArenaAllocator,

            pub fn deinit(self: *MetricsSnapshot, scratch: std.mem.Allocator) void {
                self.allocators.deinit(scratch);
                self.component_arena.deinit();
                scratch.free(self.labels.client_id);
            }
        };

        should_run: bool,
        /// Publishes fully bound handlers and the live metric ID source to
        /// collectors. Teardown must not touch uninitialized handlers.
        bound: std.atomic.Value(bool) = .init(false),
        /// Who stops the handlers for a `stop`, so that it is done once:
        /// `serve` if the `stop` came before it (`.stopped`), else `stop`.
        handoff: std.atomic.Value(enum(u8) { starting, stopped, serving }) = .init(.starting),
        /// The I/O instance every blocking operation of the server goes through.
        io: std.Io,
        io_ctx: core.IoCtx,
        env_ctx: core.EnvCtx,
        /// Taken once at startup and prefixed onto every recorder file so
        /// runs never overwrite each other's recordings.
        run_stamp: i64,
        /// Where recorder files are written; a slice into the app's config,
        /// which outlives the server.
        kwev_base_dir: []const u8,
        consumers: u8,
        /// The control channel (KWSPEC design §5.4): RPCs from a test
        /// harness, in a test-client build only (`control.zig`).
        control: control.Endpoint,
        allocator: core.mem.TaggedAllocator,
        /// The handle the hub statics were registered with (`<root>:di`).
        di_allocator: core.mem.TaggedAllocator,
        queue_allocator: std.mem.Allocator,
        queue: MCMPQueue(E),
        handlers: @Tuple(&Handlers) = undefined,
        schedulers: @Tuple(&SchCtx) = std.mem.zeroInit(@Tuple(&SchCtx), .{}),
        shim_ctx: ShimCtx = .{},
        deps: Deps,
        metrics_identity: if (core.route_metrics.enabled) MetricsIdentity else void =
            if (core.route_metrics.enabled) .{} else {},
        allocator_metric_sources: if (core.route_metrics.enabled) allocator_metrics.Sources else void =
            if (core.route_metrics.enabled) .{} else {},
        component_sources: if (core.route_metrics.enabled) []const metric_sources.Source else void =
            if (core.route_metrics.enabled) &.{} else {},

        /// Configure before starting the server or collecting from another thread.
        pub fn bindAllocatorMetrics(self: *Self, sources: []const allocator_metrics.Source) !void {
            if (core.route_metrics.enabled) self.allocator_metric_sources = try .init(sources);
        }

        /// One non-draining capture. Before binding completes, only allocator
        /// values are available and client_id is unknown. Callers must finish
        /// before teardown and use scratch outside any allocator being collected.
        pub fn snapshotMetrics(self: *const Self, scratch: std.mem.Allocator) !?MetricsSnapshot {
            if (!core.route_metrics.enabled) return null;
            const client_name = D.client_name.?;
            const bound = self.bound.load(.acquire);
            const source: metric_identity.ClientIdSource = if (bound) self.metrics_identity.client_id else .{ .fixed = metric_identity.unknown };
            const client_id = try source.capture(self.io, scratch, client_name);
            errdefer scratch.free(client_id);
            var routes: RouteSnapshots = undefined;
            var drivers: DriverSnapshots = undefined;
            inline for (Handlers, 0..) |H, i| {
                routes[i] = if (@hasDecl(H, "snapshotRouteMetrics"))
                    if (bound) self.handlers[i].snapshotRouteMetrics() else null
                else {};
                drivers[i] = if (!@hasDecl(H, "snapshotDriverMetrics")) {} else if (!bound) null else if (self.handlers[i].snapshotDriverMetrics()) |values|
                    .{ .driver = @tagName(D.drivers[i].key), .values = values }
                else
                    null;
            }
            var arena = std.heap.ArenaAllocator.init(scratch);
            errdefer arena.deinit();
            var groups: std.ArrayList(metric_sources.Group) = .empty;
            if (bound) for (self.component_sources) |component| {
                if (try component.read(component.owner, arena.allocator())) |value| {
                    var group = value;
                    group.scope = component.scope;
                    try groups.append(arena.allocator(), group);
                }
            };
            return .{
                .labels = .{ .client_name = client_name, .client_id = client_id, .host = self.metrics_identity.host() },
                .routes = routes,
                .drivers = drivers,
                .allocators = try self.allocator_metric_sources.capture(scratch),
                .components = groups.items,
                .component_arena = arena,
            };
        }

        pub fn init(
            io: std.Io,
            environ: *const std.process.Environ.Map,
            alloc: core.mem.TaggedAllocator,
            context: _Deps,
            consumers: u8,
        ) !Self {
            // A test-client build without the harness's control fds fails
            // here, before anything is written.
            var control_endpoint = try control.Endpoint.open(io, try alloc.allocatorFor("control"), environ);
            errdefer control_endpoint.deinit();
            const run_stamp = std.Io.Clock.real.now(io).toMilliseconds();
            const kwev_base_dir = resolveKwevBaseDir(context);
            try std.Io.Dir.cwd().createDirPath(io, kwev_base_dir);

            // Stage the definitions file as .part and only give it its real
            // name once fully inscribed, so a crash can't leave a
            // half-written file under the name the event files link to.
            var name_buf: [256]u8 = undefined;
            const part_name = try std.fmt.bufPrint(
                &name_buf,
                "{s}/{d}-static.kwev.part",
                .{ kwev_base_dir, run_stamp },
            );
            const name = part_name[0 .. part_name.len - ".part".len];
            {
                var f = try kwev.KWEV.init(io, part_name, 512 * 1024);
                defer f.deinit(io);
                const fs = try kwev.inscribe(&f, D);
                try f.finalize(io, fs);
            }
            try std.Io.Dir.cwd().rename(part_name, .cwd(), name, io);

            const size = 1024;
            const queue_allocator = try alloc.allocatorFor("queue");
            return .{
                .should_run = true,
                .io = io,
                .io_ctx = .{ .io = io },
                .env_ctx = .{ .environ = environ },
                .run_stamp = run_stamp,
                .kwev_base_dir = kwev_base_dir,
                .control = control_endpoint,
                .allocator = alloc,
                .di_allocator = try alloc.suballocator("di"),
                .queue_allocator = queue_allocator,
                .queue = .init(try queue_allocator.alignedAlloc(
                    E,
                    std.mem.Alignment.@"16",
                    size,
                ), try queue_allocator.alloc(MCMPQueue(E).Occupancy, size)),
                .deps = context.become(Deps),
                .metrics_identity = if (core.route_metrics.enabled) MetricsIdentity.init() else {},
                .consumers = consumers,
            };
        }

        /// Pulls the server config out of the dependency graph the same way
        /// drivers get theirs. Apps that don't register it get defaults.
        ///
        /// The throwaway compile scales with everything registered at `.all`
        /// (schedulers, provide caches, per-driver statics), so the buffer
        /// is generous — and a compile/prepare failure is LOUD: it silently
        /// redirected recordings to '.' once, when the buffer was 8KiB and
        /// the `.all` surface outgrew it.
        fn resolveKwevBaseDir(context: _Deps) []const u8 {
            const default_dir = (Config{}).kwev.base_dir;
            var buffer: [64 * 1024]u8 = undefined;
            var fba = std.heap.FixedBufferAllocator.init(&buffer);
            var deps = context;
            var ctx = deps.compile(.internal, .scoped, fba.allocator()) catch |e| {
                log.warn(
                    "Failed to compile the config scope ({t}); kwev files go to '{s}'",
                    .{ e, default_dir },
                );
                return default_dir;
            };
            deps.prepare(&ctx, .internal, .scoped, fba.allocator()) catch |e| {
                log.warn(
                    "Failed to prepare the config scope ({t}); kwev files go to '{s}'",
                    .{ e, default_dir },
                );
                return default_dir;
            };
            defer _Deps.reset(&ctx, .internal, .scoped, fba.allocator());
            const conf = ctx.require(*Root.Config) catch {
                log.debug("No server config registered; kwev files go to '{s}'", .{default_dir});
                return default_dir;
            };
            return conf.kwev.base_dir;
        }

        pub fn deinit(self: *Self) void {
            self.control.deinit();
            if (core.route_metrics.enabled) self.allocator.allocator().free(self.component_sources);
            self.queue_allocator.free(self.queue.buffer);
            self.queue_allocator.free(self.queue.occupancy);
            self.deps.deinit(self.di_allocator);
            if (self.bound.load(.acquire)) {
                inline for (Handlers, 0..) |_, i| {
                    self.handlers[i].deinit(self.allocator.allocator());
                }
            }
            // TODO: deinit schedulers
        }

        fn bind(self: *Self) !void {
            // Drivers take the process Io (and environment) in `init`, so these
            // two statics must be visible before the handlers are constructed:
            // register them first and construct the handlers through a view of
            // the hub that declares exactly the app's statics plus these two
            // (the schedulers and the shim are only registered further down).
            self.deps.staticAssumeRegistered(.all, &self.io_ctx);
            self.deps.staticAssumeRegistered(.all, &self.env_ctx);
            const InitDeps = _Deps.Static(.all, *core.IoCtx).Static(.all, *core.EnvCtx);
            var od = self.deps.become(InitDeps);
            if (core.route_metrics.enabled) try self.metrics_identity.bindClientId(&od);
            if (core.route_metrics.enabled) self.component_sources = try od.bindMetricSources(self.allocator.allocator());
            self.handlers = try D.initAll(self.allocator.allocator(), &od, EventType, EventValues);
            errdefer inline for (Handlers, 0..) |_, i| self.handlers[i].deinit(self.allocator.allocator());
            if (core.route_metrics.enabled) {
                var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer scratch.deinit();
                inline for (Handlers, 0..) |H, i| {
                    if (@hasDecl(H, "bindDriverMetrics")) {
                        var ctx = try od.compile(D.drivers[i].key, .static, scratch.allocator());
                        try self.handlers[i].bindDriverMetrics(&ctx);
                        _ = scratch.reset(.retain_capacity);
                    }
                }
            }
            inline for (Handlers, 0..) |_, i| {
                var h = &self.handlers[i];
                h.bind(&self.queue);
                self.schedulers[i].scheduler = h.scheduler();
                self.deps.staticAssumeRegistered(.all, &self.schedulers[i]);
            }
            self.deps.staticAssumeRegistered(.all, &self.shim_ctx);
            self.bound.store(true, .release);
        }

        /// Spawns every driver's listener loops. Each loop is a `concurrent`
        /// task (never `async`: past `Io.Threaded`'s async limit an async task
        /// runs inline on the caller, which would stall this fan-out), so the
        /// `jobs` each driver declares is the number of dedicated tasks it gets.
        fn watch(self: *Self) !void {
            var group: std.Io.Group = .init;
            errdefer group.cancel(self.io);

            inline for (Handlers, 0..) |_, i| {
                log.info(
                    "[{d}] Starting {s}.{s}...",
                    .{ i, @tagName(D.drivers[i].kind), @tagName(D.drivers[i].key) },
                );
                const tag = comptime @tagName(D.drivers[i].kind) ++ ":" ++ @tagName(D.drivers[i].key) ++ ":watch";
                try self.handlers[i].watch(self.io, &group, &self.deps, try self.allocator.suballocator(tag));
            }

            try group.await(self.io);
        }

        fn EventOf(comptime ev: EventType) ?struct { type, usize } {
            inline for (Handlers, 0..) |H, i| {
                if (comptime H.accepts(ev)) return .{ H, i };
            }
            return null;
        }

        /// The control channel's `inject` (`control.zig`): the mount whose
        /// key is `driver` puts its event `event` on the queue, carrying
        /// `correlation`, through its handler's
        /// `inject(event, correlation) !void`. `error.UnknownEvent` when no
        /// mount has that key or the mount takes no injection; otherwise
        /// the handler's errors (`error.UnknownEvent`, `error.QueueFull`).
        pub fn inject(self: *Self, driver: []const u8, event: []const u8, correlation: CorrelationID) !void {
            inline for (Handlers, 0..) |H, i| {
                if (std.mem.eql(u8, @tagName(D.drivers[i].key), driver)) {
                    if (comptime !@hasDecl(H, "inject")) return error.UnknownEvent;
                    return self.handlers[i].inject(event, correlation);
                }
            }
            return error.UnknownEvent;
        }

        /// The harness's stream ended (`control.zig`, "Lifetime"): queues the
        /// internal `.shutdown`, unless the server is already stopping.
        pub fn controlEnded(self: *Self) void {
            if (!@atomicLoad(bool, &self.should_run, .acquire)) return;
            const internal_idx = comptime @backingInt(@as(D.DriverKeys(), .internal));
            // Only an injector (none here) can fail it.
            self.handlers[internal_idx].scheduler().shutdown(.{}) catch unreachable;
        }

        /// Runs the consumer loops: one `concurrent` task per configured
        /// consumer. Shutdown stays cooperative (`stop` + poison events); the
        /// group is only canceled on the error path.
        fn begin(self: *Self) !void {
            var group: std.Io.Group = .init;
            errdefer group.cancel(self.io);

            for (0..self.consumers) |_| {
                try group.concurrent(self.io, Self.run, .{self});
            }

            try group.await(self.io);
        }

        fn stopHandlers(self: *Self) void {
            inline for (Handlers, 0..) |_, i| {
                self.handlers[i].stop();
            }
        }

        pub fn stop(self: *Self) void {
            @atomicStore(bool, &self.should_run, false, .release);
            // Before `serve` the handlers may not be bound yet: it stops them.
            if (self.handoff.cmpxchgStrong(.starting, .stopped, .acq_rel, .acquire) == .serving) self.stopHandlers();
            for (0..self.consumers) |_| {
                log.debug("Poison", .{});
                _ = self.queue.pushUncancelable(self.io, .{
                    .event_type = .shutdownImminent,
                    .event_data = .{ .internal = .{ .shutdownImminent = .{} } },
                });
            }
        }

        fn run(self: *Self) void {
            var buffer: [D.drivers.len * 16 * 1024]u8 = undefined;
            var fba = std.heap.FixedBufferAllocator.init(&buffer);
            var driver_map: [D.drivers.len]dep.DepCtx = undefined;
            var rec: recorder.Recorder = undefined;
            var static_name_buf: [64]u8 = undefined;
            const static_name = std.fmt.bufPrint(
                &static_name_buf,
                "{d}-static.kwev",
                .{self.run_stamp},
            ) catch unreachable;
            recorder.Recorder.initPinned(
                &rec,
                self.io,
                std.Thread.getCurrentId(),
                256 * 1024,
                self.run_stamp,
                self.kwev_base_dir,
                static_name,
            ) catch unreachable;
            defer rec.deinit();
            inline for (D.drivers, 0..) |Driver, i| {
                driver_map[i] = self.deps.compile(Driver.key, .scoped, fba.allocator()) catch unreachable;
                self.deps.prepare(&driver_map[i], Driver.key, .scoped, fba.allocator()) catch unreachable;
            }

            defer {
                inline for (D.drivers, 0..) |Driver, i| {
                    defer Deps.reset(&driver_map[i], Driver.key, .scoped, fba.allocator());
                }
            }

            while (@atomicLoad(bool, &self.should_run, .acquire) or !self.queue.empty()) {
                self.handle(false, &driver_map, &rec) catch |e| switch (e) {
                    error.ShutdownImminent => {
                        log.debug("T{d} will now drain", .{std.Thread.getCurrentId()});
                        self.drain(&driver_map, &rec) catch {};
                        log.debug("T{d} has exited", .{std.Thread.getCurrentId()});
                        return;
                    },
                    error.Shutdown => {
                        log.debug("T{d} has been shutdown", .{std.Thread.getCurrentId()});
                        return;
                    },
                    else => log.err("Failure: {t}", .{e}),
                };
            }
        }

        fn drain(self: *Self, injmap: []dep.DepCtx, rec: *recorder.Recorder) !void {
            while (true) {
                const front = self.queue.peek();
                if (front) |_| {
                    log.debug("T{d}: Trying", .{std.Thread.getCurrentId()});
                    self.handle(true, injmap, rec) catch |e| switch (e) {
                        error.Empty => {
                            log.info("Queue drained. Shutting thread {d} down.", .{std.Thread.getCurrentId()});
                            return;
                        },
                        error.Shutdown => {
                            log.info("Shutdown thread {d} successfully.", .{std.Thread.getCurrentId()});
                            return;
                        },
                        else => log.err("Caught error while draining: {s}", .{@errorName(e)}),
                    };
                    log.debug("T{d}: Drained 1", .{std.Thread.getCurrentId()});
                } else {
                    log.info("Queue drained. Shutting thread {d} down.", .{std.Thread.getCurrentId()});
                    return;
                }
            }
        }

        fn handle(
            self: *Self,
            is_draining: bool,
            injmap: []dep.DepCtx,
            rec: *recorder.Recorder,
        ) !void {
            var maybe_next = if (is_draining)
                self.queue.tryPop(self.io, std.time.ns_per_ms * 5) orelse return error.Empty
            else
                self.queue.pop(self.io) catch return error.Shutdown;
            maybe_next.properties.begin(self.io);

            switch (maybe_next.event_type) {
                .noop => {
                    log.debug("Noop :)", .{});
                },
                .shutdown => {
                    self.dispatchEnd(&maybe_next, injmap, rec);
                    self.stop();
                },
                .shutdownImminent => {
                    if (!is_draining) {
                        log.debug("Shutting down thread. :)", .{});
                        return error.ShutdownImminent;
                    } else {
                        log.debug("Draining. :)", .{});
                        _ = try self.queue.push(self.io, maybe_next);
                        return error.Shutdown;
                    }
                },
                .record => {
                    // Pure transport: record the carried event in place of
                    // this one, then discard. Runs during drain too, so
                    // records relayed by END routes still land. A `.record`
                    // still queued when a consumer exits without draining
                    // leaks its heap event — same accepted class as
                    // scheduled event payload ownership.
                    const payload = @field(maybe_next.event_data, "internal").record;
                    const ev: *E = @ptrCast(@alignCast(payload.ptr));
                    defer payload.allocator.destroy(ev);
                    rec.append(ev.*) catch |e|
                        log.warn("Failed to record a relayed event: {t}", .{e});
                },
                inline else => |ev| {
                    const Handler = comptime EventOf(ev);

                    // `ev` is the event tag; hand the payload it names back to
                    // its owner once recorded. Payloads opt in with `release`.
                    defer if (comptime Handler != null) {
                        const Driver = comptime D.drivers[Handler.?[1]];
                        const inner = @field(maybe_next.event_data, @tagName(Driver.key));
                        const payload = @field(inner, eventName(Driver.key, ev));
                        if (comptime @hasDecl(@TypeOf(payload), "release")) payload.release();
                    };

                    const err: anyerror!void = fail: {
                        if (comptime Handler == null) {
                            @branchHint(.cold);
                            break :fail error.InvalidEvent;
                        } else {
                            @branchHint(.likely);
                            const H, const i = comptime Handler.?;
                            const handler = &self.handlers[i];
                            const Driver = comptime D.drivers[i];

                            const inj_ctx = &injmap[i];
                            self.deps.actualize(Driver.key, .scoped, inj_ctx) catch |e| break :fail e;
                            defer Deps.deactualize(inj_ctx, Driver.key, .scoped);
                            inj_ctx.clearOperation();

                            // The correlation id is stamped by the driver at
                            // dispatch, once the handling route is known:
                            // unset -> new trace root, set -> hop. The stamp
                            // mutates the scoped properties through the injector.
                            const props = inj_ctx.require(*Props) catch |e| break :fail e;
                            props.* = maybe_next.properties;

                            @call(.auto, H.handle, .{
                                handler,
                                ev,
                                maybe_next,
                                inj_ctx,
                            }) catch |e| switch (e) {
                                // The route cancelled itself (an optional
                                // result came back null, so nothing was
                                // published/answered) or its blocking wait
                                // was canceled. That is a normal outcome,
                                // not a failure: name it at debug and record
                                // the event like any other.
                                error.Canceled => {
                                    log.debug("[{s}] route cancelled; nothing emitted", .{@tagName(maybe_next.event_type)});
                                    props.finish(self.io, e);
                                    maybe_next.properties = props.*;
                                    if (!props.recorded_by_driver) try rec.append(maybe_next);
                                    break :fail {};
                                },
                                else => {
                                    // Record the properties as stamped at
                                    // dispatch even when the handler fails.
                                    maybe_next.properties = props.*;
                                    break :fail e;
                                },
                            };

                            // Record the properties as stamped at dispatch.
                            props.finish(self.io, null);
                            maybe_next.properties = props.*;
                            if (!props.recorded_by_driver) try rec.append(maybe_next);
                        }
                    };

                    err catch |e| {
                        maybe_next.properties.finish(self.io, e);
                        maybe_next.properties.recorded_by_driver = false;
                        try rec.append(maybe_next);
                        return e;
                    };
                },
            }
        }

        /// Fan out the internal driver's END lifecycle routes, then record
        /// the `.shutdown` event. Runs on the consumer thread that observed
        /// `.shutdown`, before `stop()` — every driver is still live, so END
        /// routes can still publish and their events drain normally.
        /// Every failure is logged and swallowed: shutdown proceeds regardless.
        fn dispatchEnd(self: *Self, ev: *E, injmap: []dep.DepCtx, rec: *recorder.Recorder) void {
            const internal_idx = comptime @backingInt(@as(D.DriverKeys(), .internal));
            const Driver = comptime D.drivers[internal_idx];
            const inj_ctx = &injmap[internal_idx];

            const err: anyerror!void = fail: {
                self.deps.actualize(Driver.key, .scoped, inj_ctx) catch |e| break :fail e;
                defer Deps.deactualize(inj_ctx, Driver.key, .scoped);
                inj_ctx.clearOperation();

                const props = inj_ctx.require(*Props) catch |e| break :fail e;
                props.* = ev.properties;

                self.handlers[internal_idx].runEnd(ev.*, inj_ctx) catch |e| {
                    ev.properties = props.*;
                    break :fail e;
                };
                ev.properties = props.*;
            };
            err catch |e| {
                log.warn("END dispatch failed ({t}); shutting down regardless", .{e});
                ev.properties.err = @errorName(e);
            };
            ev.properties.finish(self.io, null);
            rec.append(ev.*) catch |e| log.warn("Failed to record the shutdown event: {t}", .{e});
        }

        pub fn start(self: *@This()) !void {
            try self.bind();
            try self.serve();
        }

        /// The rest of `start`, once the handlers are bound.
        fn serve(self: *Self) !void {
            // A `stop` before this has left the handlers to it.
            if (self.handoff.swap(.serving, .acq_rel) == .stopped) self.stopHandlers();

            // The queue is empty here (but for the poison of such a `stop`),
            // so `.start` is guaranteed to be the first event any consumer
            // handles. Driver listeners spawn concurrently below — this is
            // first-in-queue, not a barrier.
            _ = self.queue.pushUncancelable(self.io, .{
                .event_type = .start,
                .event_data = .{ .internal = .{ .start = .{} } },
            });

            // The harness's calls are served once the handlers are bound,
            // until the server stops.
            try self.control.start(self);
            defer self.control.stop();

            // The listeners run as their own concurrent task so the consumer
            // loops can occupy this thread; both sides are awaited before
            // `start` returns.
            var watch_task = try self.io.concurrent(Self.watch, .{self});
            errdefer _ = watch_task.cancel(self.io) catch {};
            try self.begin();
            try watch_task.await(self.io);
        }
    };
}

/// The driver-local name of a composed event tag: `Drivers.EventList`
/// prefixes every non-internal driver's events with `<key>_`.
fn eventName(comptime key: anytype, comptime tag: anytype) []const u8 {
    const full = @tagName(tag);
    if (key == .internal) return full;
    return full[@tagName(key).len + 1 ..];
}

test "eventName strips the driver prefix except for the internal driver" {
    try std.testing.expectEqualStrings("raw", comptime eventName(.amqp, .amqp_raw));
    try std.testing.expectEqualStrings("send_owned", comptime eventName(.amqp, .amqp_send_owned));
    try std.testing.expectEqualStrings("noop", comptime eventName(.internal, .noop));
}

test "metric identity provider resolves with the server's startup dependencies" {
    const Provider = struct {
        const Owner = @This();
        config: Config,
        observations: u64 = 7,

        pub const metric_source = struct {
            pub fn bind(provider: *Owner) metric_sources.Source {
                return .{ .owner = provider, .read = read };
            }

            fn read(ptr: *const anyopaque, a: std.mem.Allocator) std.mem.Allocator.Error!?metric_sources.Group {
                const provider: *const Owner = @ptrCast(@alignCast(ptr));
                return .{
                    .labels = &.{},
                    .samples = try a.dupe(metric_sources.Sample, &.{.{
                        .definition = .{ .name = "test_component_total", .help = "Test observations.", .kind = .counter, .unit = "observations" },
                        .value = .{ .unsigned = provider.observations },
                    }}),
                };
            }
        };

        pub fn clientId(io: std.Io, environ: *const std.process.Environ.Map) !metric_identity.ClientIdSource {
            try std.testing.expectEqual(std.testing.io.vtable, io.vtable);
            return .{ .fixed = environ.get("TEST_METRICS_CLIENT") orelse return error.MissingTestIdentity };
        }
    };
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var environ = std.process.Environ.Map.init(a);
    defer environ.deinit();
    try environ.put("TEST_METRICS_CLIENT", "startup-id");
    // A test-client build needs the harness's control fds.
    var harness: control.Harness = undefined;
    if (control.enabled) {
        try harness.init(io, a);
        var buf: [64]u8 = undefined;
        try environ.put(core.test_client.control_env, try harness.fdsValue(&buf));
    }
    defer if (control.enabled) harness.deinit();
    var persistent = core.mem.PersistentAllocator.init(io, a);
    defer persistent.deinit();
    const root = try persistent.suballocator("test");
    const di = try root.suballocator("di");
    const registry = comptime Drivers.new().client(.{ .name = "metrics-startup" });
    var provider: Provider = .{ .config = .{ .kwev = .{ .base_dir = path } } };
    var deps = dep.DependencyContainer(struct {}).newBlank(io, registry, di).static(.all, &provider);
    var server = Server(@TypeOf(deps), registry).init(io, &environ, root, deps, 0) catch |err| {
        deps.deinit(di);
        return err;
    };
    defer server.deinit();

    if (core.route_metrics.enabled) {
        var before = (try server.snapshotMetrics(a)).?;
        defer before.deinit(a);
        try std.testing.expectEqualStrings("unknown", before.labels.client_id);
        try std.testing.expectEqual(0, before.components.len);
    }
    try server.bind();
    if (core.route_metrics.enabled) {
        var after = (try server.snapshotMetrics(a)).?;
        defer after.deinit(a);
        try std.testing.expectEqualStrings("startup-id", after.labels.client_id);
        try std.testing.expectEqualStrings("metrics-startup", after.labels.client_name);
        try std.testing.expect(after.labels.host.len > 0);
        try std.testing.expectEqual(1, after.components.len);
        try std.testing.expectEqualStrings("all", after.components[0].scope);
        try std.testing.expectEqual(7, after.components[0].samples[0].value.unsigned);
    } else {
        try std.testing.expectEqual(null, try server.snapshotMetrics(a));
    }
}

test "test-client build: the server serves the harness's control calls while it runs; a mount without inject is unknown-event" {
    if (!control.enabled) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var environ = std.process.Environ.Map.init(a);
    defer environ.deinit();
    var persistent = core.mem.PersistentAllocator.init(io, a);
    defer persistent.deinit();
    const root = try persistent.suballocator("test");
    const di = try root.suballocator("di");
    const registry = comptime Drivers.new().client(.{ .name = "control" });
    // The server config (KWEV to a temporary directory), a fixed user (no
    // host lookup for the start event's root) and per-event properties.
    const Statics = struct { config: Config, user: core.schema.UserInfo };
    const Scoped = struct { properties: Props = .{} };
    var statics: Statics = .{
        .config = .{ .kwev = .{ .base_dir = path } },
        .user = .{ .hostname = "host", .username = "user", .id = "user@host", .allocator = a },
    };
    var deps = dep.DependencyContainer(struct {}).newBlank(io, registry, di).static(.all, &statics).scoped(.all, Scoped);
    const S = Server(@TypeOf(deps), registry);

    // Without the harness's fds a test-client build doesn't start.
    try std.testing.expectError(error.TestClientFdsMissing, S.init(io, &environ, root, deps, 1));

    var harness: control.Harness = undefined;
    try harness.init(io, a);
    defer harness.deinit();
    var buf: [64]u8 = undefined;
    try environ.put(core.test_client.control_env, try harness.fdsValue(&buf));
    var server = S.init(io, &environ, root, deps, 1) catch |err| {
        deps.deinit(di);
        return err;
    };
    defer server.deinit();
    const Runner = struct {
        fn start(s: *S) anyerror!void {
            try s.start();
        }
    };
    var task = try io.concurrent(Runner.start, .{&server});
    var running = true;
    defer if (running) {
        server.stop();
        task.await(io) catch {};
    };

    const id = CorrelationID.newSyntheticRoot(io, 0, CorrelationID.hash("harness"));
    // The internal driver takes no injection; no mount is called `nope`.
    try std.testing.expectEqual(control.Outcome.@"unknown-event", try harness.inject("internal", "noop", id));
    try std.testing.expectEqual(control.Outcome.@"unknown-event", try harness.inject("nope", "tick", id));
    {
        const got = try harness.call(id, "in-flight", &.{});
        defer got.deinit(a);
        try std.testing.expectEqual(control.Outcome.@"unknown-rpc", got.outcome.?);
    }

    running = false;
    server.stop();
    try task.await(io);
}

/// A driver whose events end in every way an event can.
fn Outcomes(comptime block_start: u12) type {
    return struct {
        pub const jobs = 0;
        pub const key = .outcomes;
        pub const kind = .outcomes;
        pub const Dependencies: []const type = &.{};
        pub const EventType = enum(u12) { fine = block_start, failed, canceled, answered, elsewhere, elsewhere_failed };
        pub const EventValues = union(EventType) {
            fine: struct {},
            failed: struct {},
            canceled: struct {},
            answered: struct {},
            elsewhere: struct {},
            elsewhere_failed: struct {},
        };

        pub inline fn __block_end() u12 {
            return block_start + 6;
        }

        pub fn Yield(comptime ET: type, comptime EV: type, comptime client_name: []const u8) type {
            return struct {
                const Self = @This();
                const E = Event(ET, EV);

                pub const accepts = core.genAccepts(ET, EventType);
                pub const Scheduler = struct { parent: *Self };

                pub fn init() Self {
                    return .{};
                }

                pub fn deinit(_: *Self, _: std.mem.Allocator) void {}
                pub fn bind(_: *Self, _: *MCMPQueue(E)) void {}
                pub fn stop(_: *Self) void {}

                pub fn scheduler(self: *Self) Scheduler {
                    return .{ .parent = self };
                }

                pub fn watch(_: *Self, _: std.Io, _: *std.Io.Group, _: anytype, _: core.mem.TaggedAllocator) anyerror!void {}

                pub fn handle(_: *Self, comptime ehint: ET, _: E, inj: *dep.DepCtx) anyerror!void {
                    const et: EventType = comptime @fromBackingInt(@intCast(@backingInt(ehint)));
                    _ = try core.event.stampRoute(inj, client_name, "outcomes", "outcomes", @tagName(et));
                    const io = try inj.require(std.Io);
                    const props = try inj.require(*Props);
                    switch (et) {
                        .fine => try io.sleep(.fromMilliseconds(20), .awake),
                        .failed => return error.Boom,
                        .canceled => return error.Canceled,
                        // Swallows its error, and has work left afterwards.
                        .answered => {
                            props.http_status = 404;
                            props.finish(io, error.NotFound);
                            try io.sleep(.fromMilliseconds(20), .awake);
                        },
                        .elsewhere => props.recorded_by_driver = true,
                        .elsewhere_failed => {
                            props.recorded_by_driver = true;
                            return error.Boom;
                        },
                    }
                }
            };
        }
    };
}

test "every event is recorded with when it ran, how long it took and how it ended" {
    // Such a build needs a harness; the server's loop is the same.
    if (control.enabled) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var environ = std.process.Environ.Map.init(a);
    defer environ.deinit();
    var persistent = core.mem.PersistentAllocator.init(io, a);
    defer persistent.deinit();
    const root = try persistent.suballocator("test");
    const di = try root.suballocator("di");
    const registry = comptime Drivers.new().client(.{ .name = "outcomes" }).registerHandler(Outcomes);
    const Statics = struct { config: Config, user: core.schema.UserInfo, io: std.Io };
    const Scoped = struct { properties: Props = .{} };
    var statics: Statics = .{
        .config = .{ .kwev = .{ .base_dir = path } },
        .user = .{ .hostname = "host", .username = "user", .id = "user@host", .allocator = a },
        .io = io,
    };
    var deps = dep.DependencyContainer(struct {}).newBlank(io, registry, di).static(.all, &statics).scoped(.all, Scoped);
    const S = Server(@TypeOf(deps), registry);
    var server = S.init(io, &environ, root, deps, 1) catch |err| {
        deps.deinit(di);
        return err;
    };
    defer server.deinit();

    const ET = registry.EventList();
    const cause = CorrelationID.newRoot(io, 0, 1);
    const pushed_at = std.Io.Clock.real.now(io).toNanoseconds();
    // Before the server runs, so all of them wait at least this long.
    inline for (comptime std.meta.fieldNames(registry.drivers[1].EventType)) |name| {
        _ = try server.queue.push(io, .{
            .event_type = @field(ET, "outcomes_" ++ name),
            .event_data = .{ .outcomes = @unionInit(registry.drivers[1].EventValues, name, .{}) },
            .properties = .{ .correlation_id = cause },
        });
    }
    try io.sleep(.fromMilliseconds(20), .awake);

    // One consumer's loop (`run`), which would also log the failures.
    try server.bind();
    defer server.stop();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var ctxs: [registry.drivers.len]dep.DepCtx = undefined;
    inline for (registry.drivers, 0..) |Driver, i| {
        ctxs[i] = try server.deps.compile(Driver.key, .scoped, arena.allocator());
        try server.deps.prepare(&ctxs[i], Driver.key, .scoped, arena.allocator());
    }
    var rec: recorder.Recorder = undefined;
    try rec.initPinned(io, 1, 256 * 1024, 1, path, "static.kwev");
    while (!server.queue.empty()) server.handle(false, &ctxs, &rec) catch |e| try std.testing.expectEqual(error.Boom, e);
    rec.deinit();
    const ended_at = std.Io.Clock.real.now(io).toNanoseconds();

    var seen = std.enums.EnumMap(ET, kwev.properties.Properties){};
    var files = tmp.dir.iterate();
    while (try files.next(io)) |entry| {
        if (std.mem.indexOf(u8, entry.name, "-thread-") == null) continue;
        const file = try tmp.dir.openFile(io, entry.name, .{});
        defer file.close(io);
        var tail: kwev.Tail = .init(a, io, file);
        defer tail.deinit();
        while (try tail.next(arena.allocator(), .final)) |item| switch (item) {
            .record => |r| {
                const et = std.enums.fromInt(ET, r.event_id).?;
                try std.testing.expect(!seen.contains(et));
                seen.put(et, kwev.properties.parse(try arena.allocator().dupe(u8, r.properties)).?);
            },
            else => {},
        };
    }

    const ms = std.time.us_per_ms;
    var it = seen.iterator();
    while (it.next()) |e| {
        const p = e.value;
        errdefer std.debug.print("{t}: {any}\n", .{ e.key, p.* });
        try std.testing.expect(p.dur != null);
        try std.testing.expect(p.pickedUpNs().? <= ended_at);
        try std.testing.expect(p.correlation_id.sameTrace(cause));
        try std.testing.expect(p.pickedUpNs().? >= pushed_at);
        try std.testing.expect(p.wait.? >= 15 * ms);
        // The clocks of Windows tick coarsely.
        if (e.key == .outcomes_fine)
            try std.testing.expect(p.dur.? >= 5 * ms)
        else
            try std.testing.expect(p.dur.? < 15 * ms);
        try std.testing.expectEqual(@as(?u16, if (e.key == .outcomes_answered) 404 else null), p.http_status);
    }
    try std.testing.expectEqual(null, seen.get(.outcomes_fine).?.err);
    try std.testing.expectEqualStrings("Boom", seen.get(.outcomes_failed).?.err.?);
    try std.testing.expectEqualStrings("Canceled", seen.get(.outcomes_canceled).?.err.?);
    try std.testing.expectEqualStrings("NotFound", seen.get(.outcomes_answered).?.err.?);
    // The driver records it, unless it never got that far.
    try std.testing.expect(!seen.contains(.outcomes_elsewhere));
    try std.testing.expectEqualStrings("Boom", seen.get(.outcomes_elsewhere_failed).?.err.?);
}

/// How a test ends a running server.
const Ending = enum {
    /// The harness writes its header, then closes its stream.
    closed,
    /// The harness closes its stream before any header.
    closed_before_header,
    /// A record with a wrong checksum: a framing error, the stream open.
    broken,
    /// A route's `.shutdown`, the stream open.
    route_shutdown,
    /// `stop()`, the stream open.
    stopped,
    /// `stop()` before `start`, the stream open.
    stopped_before_start,
    /// `stop()` in `start`, between its `bind` and its `serve`, the stream
    /// open.
    stopped_once_bound,
};

/// A driver whose one task runs until the driver is stopped.
fn Listener(comptime block_start: u12) type {
    return struct {
        pub const jobs = 1;
        pub const key = .listener;
        pub const kind = .listener;
        pub const Dependencies: []const type = &.{};
        pub const EventType = enum(u12) { never = block_start };
        pub const EventValues = union(EventType) { never: struct {} };

        pub inline fn __block_end() u12 {
            return block_start + 1;
        }

        pub fn Yield(comptime ET: type, comptime EV: type, comptime client_name: []const u8) type {
            _ = client_name;
            return struct {
                const Self = @This();
                const E = Event(ET, EV);

                stops: std.atomic.Value(u32) = .init(0),

                pub const accepts = core.genAccepts(ET, EventType);
                pub const Scheduler = struct { parent: *Self };

                pub fn init() Self {
                    return .{};
                }

                pub fn deinit(_: *Self, _: std.mem.Allocator) void {}

                pub fn bind(_: *Self, _: *MCMPQueue(E)) void {}

                pub fn scheduler(self: *Self) Scheduler {
                    return .{ .parent = self };
                }

                pub fn watch(self: *Self, io: std.Io, group: *std.Io.Group, _: anytype, _: core.mem.TaggedAllocator) anyerror!void {
                    try group.concurrent(io, listen, .{ self, io });
                }

                fn listen(self: *Self, io: std.Io) void {
                    while (self.stops.load(.acquire) == 0) io.sleep(.fromMilliseconds(5), .awake) catch return;
                }

                pub fn stop(self: *Self) void {
                    _ = self.stops.fetchAdd(1, .release);
                }

                pub fn handle(_: *Self, comptime _: ET, _: E, _: *dep.DepCtx) anyerror!void {}
            };
        }
    };
}

/// Runs a server with an END route and a listening driver on a control
/// channel, ends it by `ending` and expects `start` to return within 5 s,
/// with the driver stopped once, and the END route run and the `.shutdown`
/// record closing the KWEV log `shutdowns` times.
fn expectEnding(ending: Ending, shutdowns: u32) !void {
    if (!control.enabled) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var environ = std.process.Environ.Map.init(a);
    defer environ.deinit();
    var persistent = core.mem.PersistentAllocator.init(io, a);
    defer persistent.deinit();
    const root = try persistent.suballocator("test");
    const di = try root.suballocator("di");
    const Ends = struct { count: u32 = 0 };
    const Routes = struct {
        pub fn @"END @count"(ends: *Ends) void {
            ends.count += 1;
        }
    };
    const registry = comptime Drivers.new().client(.{ .name = "control" }).lifecycle(core.lifecycle.From(Routes)).registerHandler(Listener);
    const Statics = struct { config: Config, user: core.schema.UserInfo, ends: Ends };
    const Scoped = struct { properties: Props = .{} };
    var statics: Statics = .{
        .config = .{ .kwev = .{ .base_dir = path } },
        .user = .{ .hostname = "host", .username = "user", .id = "user@host", .allocator = a },
        .ends = .{},
    };
    var deps = dep.DependencyContainer(struct {}).newBlank(io, registry, di).static(.all, &statics).scoped(.all, Scoped);
    const S = Server(@TypeOf(deps), registry);

    var harness: control.Harness = undefined;
    try harness.init(io, a);
    defer harness.deinit();
    if (ending == .closed_before_header) {
        // A stream with nothing in it, not even the header `init` wrote.
        const empty = try core.test_client.testPipe();
        empty[1].close(io);
        harness.sut_input.close(io);
        harness.sut_input = empty[0];
    }
    var buf: [64]u8 = undefined;
    try environ.put(core.test_client.control_env, try harness.fdsValue(&buf));
    var server = S.init(io, &environ, root, deps, 1) catch |err| {
        deps.deinit(di);
        return err;
    };
    defer server.deinit();
    const Runner = struct {
        fn start(s: *S, how: Ending, done: *std.atomic.Value(bool)) anyerror!void {
            defer done.store(true, .release);
            if (how != .stopped_once_bound) return s.start();
            // `start`, with a `stop()` that is over before `serve` begins.
            try s.bind();
            s.stop();
            try s.serve();
        }
    };
    var done: std.atomic.Value(bool) = .init(false);
    if (ending == .stopped_before_start) server.stop();
    var task = try io.concurrent(Runner.start, .{ &server, ending, &done });
    var running = true;
    defer if (running) {
        server.stop();
        task.await(io) catch {};
    };

    switch (ending) {
        .closed => harness.close(),
        .closed_before_header, .stopped_before_start, .stopped_once_bound => {},
        .broken => {
            // A record of 8 bytes, and a checksum that isn't theirs.
            try harness.writer.interface.writeInt(u32, 8, .little);
            try harness.writer.interface.writeAll(&@as([12]u8, @splat(0xff)));
            try harness.writer.interface.flush();
        },
        .route_shutdown, .stopped => {
            // An answered call: the channel is serving, so ending it has a
            // read to cancel.
            const id = CorrelationID.newSyntheticRoot(io, 0, CorrelationID.hash("harness"));
            try std.testing.expectEqual(control.Outcome.@"unknown-event", try harness.inject("nope", "tick", id));
            if (ending == .stopped) {
                server.stop();
            } else {
                const internal = comptime @backingInt(@as(registry.DriverKeys(), .internal));
                try server.handlers[internal].scheduler().shutdown(.{});
            }
        },
    }
    for (0..500) |_| {
        if (done.load(.acquire)) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.ServerStillRunning;
    running = false;
    try task.await(io);

    const listener = comptime @backingInt(@as(registry.DriverKeys(), .listener));
    try std.testing.expectEqual(1, server.handlers[listener].stops.load(.acquire));
    try std.testing.expectEqual(shutdowns, statics.ends.count);
    // Nothing is left for a second shutdown.
    try std.testing.expect(server.queue.empty());

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const shutdown_id: u16 = @backingInt(@as(registry.EventList(), .shutdown));
    var recorded: u32 = 0;
    var last: ?u16 = null;
    var files = tmp.dir.iterate();
    while (try files.next(io)) |entry| {
        // The one consumer's file.
        if (std.mem.indexOf(u8, entry.name, "-thread-") == null) continue;
        const file = try tmp.dir.openFile(io, entry.name, .{});
        defer file.close(io);
        var tail: kwev.Tail = .init(a, io, file);
        defer tail.deinit();
        while (try tail.next(arena.allocator(), .final)) |item| switch (item) {
            .record => |r| {
                last = r.event_id;
                if (r.event_id == shutdown_id) recorded += 1;
            },
            else => {},
        };
    }
    try std.testing.expectEqual(shutdowns, recorded);
    if (shutdowns > 0) try std.testing.expectEqual(shutdown_id, last.?);
}

test "test-client build: the end of the harness's stream shuts the server down" {
    try expectEnding(.closed, 1);
}

test "test-client build: a harness stream that ends before its header shuts the server down" {
    try expectEnding(.closed_before_header, 1);
}

test "test-client build: a broken record on the harness's stream shuts the server down" {
    try expectEnding(.broken, 1);
}

test "test-client build: a route's shutdown ends the channel and the server shuts down once" {
    try expectEnding(.route_shutdown, 1);
}

test "test-client build: stop() ends the channel without a shutdown" {
    try expectEnding(.stopped, 0);
}

test "test-client build: a stop() before start still stops the drivers" {
    try expectEnding(.stopped_before_start, 0);
}

test "test-client build: a stop() as start has bound the drivers stops them once" {
    try expectEnding(.stopped_once_bound, 0);
}
