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
const klib = @import("klib");
const core = @import("kw-core");

pub const Client = @import("client/client.zig");
pub const codec = core.codec;
pub const driver_metrics = @import("driver_metrics.zig");
const schema = core.schema;
const conftype = core.config.BaseConfig;
const cache = @import("kw-cache");
const mem = core.mem;
const InternFmtCache = core.InternFmtCache;
const AmqpTemplate = @import("template.zig");
const Settlements = @import("settlement.zig").Settlements;

const meta = core.meta;
const dep = core.deps;
const shared = core.shared;
const server = core;
const EventProperties = core.event.Properties;
const EventPropertiesEx = core.event.ExtendedProperties;
const Event = core.event.Event;
const MPMCQueue = core.queue.StaticStrict;

pub const kind = .amqp;

/// How long a consumer waits for a message before it looks at anything else.
const idle_poll = 1 * std.time.ns_per_s;
/// The same while handlers run: what they report goes out after a poll.
const busy_poll = 10 * std.time.ns_per_ms;
/// How long a stopping consumer waits for its handlers, to settle their
/// deliveries. The broker redelivers what is still open after that.
const stop_grace = std.Io.Duration.fromSeconds(10);

pub const default = @import("amqp/default.zig").default;
pub const defaultFor = @import("amqp/default.zig").defaultFor;
pub const Pool = @import("amqp/pool.zig").ClientPool;

pub const clients = @import("client/client.zig");
pub const replay = @import("recording/replay.zig");
pub const ReplayShim = @import("replay/shim.zig").ReplayShim;
pub const ReplayBridge = @import("replay/shim.zig").ReplayBridge;
pub const ReplayShimCtx = @import("replay/shim.zig").ReplayShimCtx;
pub const Replay = @import("replay/timers.zig").Replay;
pub const ReplayLifecycle = @import("replay/timers.zig").ReplayLifecycle;
const BreakerRegistry = @import("client/breaker_registry.zig");
const ReplayManager = @import("recording/replay.zig").ReplayManager;

/// What a consuming route can ask to know about its message, next to the
/// payload: a parameter of this type is filled in per delivery instead of
/// injected.
pub const Delivery = struct {
    /// The broker handed this message out before and never heard back: the
    /// consumer that had it died, froze or lost its connection. It may have
    /// done the work, or have died of it.
    redelivered: bool,
};

fn injectedCount(comptime params: []const type) usize {
    var n: usize = 0;
    for (params) |P| n += @intFromBool(P != Delivery);
    return n;
}

/// The parameters that come from the injector.
fn injected(comptime params: []const type) [injectedCount(params)]type {
    var out: [injectedCount(params)]type = undefined;
    var n: usize = 0;
    for (params) |P| if (P != Delivery) {
        out[n] = P;
        n += 1;
    };
    return out;
}

pub const Method = enum {
    publish,
    consume,
    reply,
    provide,
    unrouted,
    rejected,
};

const Root = @This();

pub const Driver = shared.DriverBuilder(DriverBuilder, true);

/// FIXME: This doesn't belong here.
pub fn Provided(comptime T: type) type {
    return struct {
        allocator: std.mem.Allocator,
        value: T,

        pub fn init(value: T, allocator: std.mem.Allocator) @This() {
            return .{
                .value = value,
                .allocator = allocator,
            };
        }

        pub fn deinit(self: *@This(), pool: *mem.PoolAllocator) void {
            pool.reset(self.allocator) catch {};
        }
    };
}

/// FIXME: This doesn't belong here.
fn FilterRoutes(comptime Rs: []const type, comptime method: anytype) []const type {
    const count = comptime blk: {
        var count = 0;
        for (Rs) |R| {
            if (R.method == method) count += 1;
        }
        break :blk count;
    };

    const Nrs = comptime blk: {
        var Nrs: [count]type = undefined;
        var i = 0;
        for (Rs) |R| {
            if (R.method == method) {
                Nrs[i] = R;
                i += 1;
            }
        }

        break :blk Nrs;
    };

    return &Nrs;
}

/// FIXME: This doesn't belong here.
fn ConstructProviders(comptime Rs: []const type) []const struct { type, type } {
    const Ts = comptime blk: {
        var Ts: [Rs.len]struct { type, type } = undefined;
        for (Rs, 0..) |R, i| {
            Ts[i] = .{ R.CallContext, R.Handler.Invariant };
        }

        break :blk Ts;
    };

    return &Ts;
}

/// FIXME: This doesn't belong here.
fn Unwrap(comptime I: type) []const type {
    switch (@typeInfo(I)) {
        .@"struct" => |s| {
            if (comptime !s.is_tuple) @compileError("Can only unwrap a tuple");
            const fields = metac.fieldsOf(s);
            const res = comptime blk: {
                var res: [fields.len]type = undefined;
                for (fields, 0..) |field, i| {
                    res[i] = field.type;
                }
                break :blk res;
            };
            return &res;
        },
        else => @compileError("Can only unwrap a tuple"),
    }
}

/// FIXME: This doesn't belong here.
fn EnsureProvider(comptime key: @EnumLiteral(), comptime R: type, comptime I: type) type {
    return struct {
        const Static = cache.context.memory.Container(
            cache.context.memory.Cache(Provided(R), Unwrap(I))
                .key(key)
                .evict(.none)
                .residency(.{ .unlimited = {} })
                .expiration(.{ .unlimited = {} }),
            "amqp:" ++ @tagName(key) ++ ":cache:" ++ @typeName(R),
        );

        pub fn apply(
            dephub: anytype,
            comptime category: anytype,
            allocator: mem.TaggedAllocator,
            comptime Config: type,
        ) Return(category, Config, @TypeOf(dephub)) {
            _ = allocator;
            const H = struct {
                var fixme_move_elsewhere_cache = Static{};
            };

            return dephub.static(category, &H.fixme_move_elsewhere_cache);
        }

        pub fn Return(comptime category: anytype, comptime Config: type, comptime DH: type) type {
            _ = Config;
            return DH.Static(category, *Static);
        }
    };
}

/// FIXME: This doesn't belong here.
fn ProvideAll(comptime Rs: []const struct { type, type }) type {
    return struct {
        fn applyNext(
            dephub: anytype,
            comptime category: anytype,
            allocator: mem.TaggedAllocator,
            comptime i: comptime_int,
        ) ReturnNext(category, @TypeOf(dephub), i) {
            if (comptime i >= Rs.len) {
                return dephub;
            } else {
                const Data, const Invariant = Rs[i];
                const C = EnsureProvider(.todo, Data, Invariant);
                return applyNext(
                    C.apply(dephub, category, allocator, void),
                    category,
                    allocator,
                    i + 1,
                );
            }
        }

        pub fn apply(
            dephub: anytype,
            comptime category: anytype,
            allocator: mem.TaggedAllocator,
            comptime Config: type,
        ) Return(category, Config, @TypeOf(dephub)) {
            return applyNext(dephub, category, allocator, 0);
        }

        fn ReturnNext(comptime category: anytype, comptime DH: type, comptime i: comptime_int) type {
            if (comptime i >= Rs.len) {
                return DH;
            } else {
                const Data, const Invariant = Rs[i];
                const C = EnsureProvider(.todo, Data, Invariant);
                return ReturnNext(category, C.Return(category, void, DH), i + 1);
            }
        }

        pub fn Return(comptime category: anytype, comptime Config: type, comptime DH: type) type {
            _ = Config;
            return ReturnNext(category, DH, 0);
        }
    };
}

/// The keys of the routes a received message can go to. A mount without such
/// routes still has the event that carries the message, and the server
/// compiles the dispatch of every event of a mount: `EnumerateRoutes`' empty
/// enum has no values, so a payload with a field of it can't be read there.
fn MessageRouteKeys(comptime Routes: []const type) type {
    return if (Routes.len == 0) enum(u8) { _ } else shared.EnumerateRoutes(Routes);
}

pub fn DriverBuilder(
    comptime driver_key: @EnumLiteral(),
    comptime config: []const u8,
    comptime listen: bool,
    comptime _jobs: comptime_int,
    comptime _Routes: []const type,
    comptime ErrorHandler: type,
) *const fn (comptime u12) type {
    _ = ErrorHandler;
    const H = struct {
        pub fn AmqpHandler(comptime block_start: u12) type {
            return struct {
                // FIXME: Sort this in a sane way.
                /// The type of the configuration file used by this driver.
                pub const ConfigType = conftype;
                /// The path in the global config object where our config can be found.
                pub const config_path = config;
                /// The amount of parallel workers listening for messages
                pub const jobs = _jobs;
                /// The kind of the driver. Always `amqp'.
                pub const kind = Root.kind;
                /// The user-defined unique driver identifier key.
                pub const key = driver_key;
                /// The entire list of routes that were provided to this driver.
                pub const Routes = _Routes;
                const Uniq = ConsRoutes ++ PubRoutes ++ .{ ReplayRoute, RawRoute };
                /// A key enum generated from the ids of all provided routes.
                pub const RouteKeys = shared.EnumerateRoutes(Uniq);

                /// The driver's own replay pass, shaped like a route so replay
                /// stays on the route path end to end: the id lands in
                /// `RouteKeys` (and thus the kwev ROPH mapping), the dispatch
                /// stamp derives from the route id, and the handler resolves
                /// its dependencies through the injector like any user route.
                /// Driver-internal: not part of `Routes`, so the pub/consume
                /// filters and docgen never see it.
                pub const ReplayRoute = struct {
                    pub const id = "replay";
                    pub const CallContext = struct {};
                    pub const Dependencies: []const type = &.{
                        Client,
                        *BreakerRegistry,
                        *conftype,
                        mem.TaggedAllocator,
                    };

                    pub fn call(inj: *dep.DepCtx, context: CallContext) anyerror!void {
                        _ = context;
                        return callWithMetrics(inj, if (driver_metrics.enabled and inj.contains(*driver_metrics.State))
                            try inj.require(*driver_metrics.State)
                        else
                            null);
                    }

                    fn callWithMetrics(inj: *dep.DepCtx, metrics: ?*driver_metrics.State) anyerror!void {
                        return inj.call_first(run, .{metrics});
                    }

                    fn run(
                        metrics: ?*driver_metrics.State,
                        io: std.Io,
                        client: Client,
                        breakers: *BreakerRegistry,
                        conf: *conftype,
                        persistent: mem.TaggedAllocator,
                    ) anyerror!void {
                        const allocator = persistent.allocator();
                        const breaker = breakers.breakerOf(client) orelse {
                            std.log.warn("Replay skipped: injected client is not breaker-wrapped.", .{});
                            return;
                        };
                        if (breaker.currentState() != .closed) {
                            std.log.info("Replay skipped: circuit breaker is not closed.", .{});
                            return;
                        }

                        const replay_client = breaker.main_client;

                        var manager = try ReplayManager.init(
                            io,
                            allocator,
                            conf.config.recording_dir,
                            replay_client,
                        );
                        defer manager.deinit();
                        if (driver_metrics.enabled) manager.metrics = metrics;
                        manager.replay() catch |e| {
                            std.log.warn("Replay aborted: {t}", .{e});
                            return;
                        };
                        std.log.info("Replay pass complete.", .{});
                    }
                };

                /// Pseudo-route for runtime-addressed publishes (`Scheduler.publishRaw`).
                /// Exists only so "raw" lands in `RouteKeys` (and thus the kwev route-op
                /// hash mapping) and `stampRoute`/TaggedAllocator attribution can name it.
                /// Never dispatched through `call`.
                pub const RawRoute = struct {
                    pub const id = "raw";
                    pub const CallContext = struct {};
                    pub const Dependencies: []const type = &.{};
                };
                /// The list of routes for the `publish` method.
                pub const PubRoutes = FilterRoutes(Routes, .publish);
                /// The route keys for the `publish` method.
                pub const PubRouteKeys = shared.EnumerateRoutes(PubRoutes);
                /// The CallContexts for `publish' routes. This is always the initial tuple argument.
                pub const PubCallContext = shared.UniteCallContext(PubRoutes);
                /// The list of routes for the `unrouted` method.
                pub const UnroutedRoutes = FilterRoutes(Routes, .unrouted);
                /// The route keys of all `unrouted` routes. These must all match a `publish` key.
                /// TODO: Verify that `unrouted` routes work for `reply` routes as well and update the comment above.
                pub const UnroutedRouteKeys = MessageRouteKeys(UnroutedRoutes);
                /// The call context for the `unrouted` routes.
                pub const UnroutedCallContext = shared.UniteCallContext(UnroutedRoutes);
                /// The routes for all consuming routes. This unites `.consume`, `.reply`, `.provide` and `.rejected` routes.
                pub const ConsRoutes = FilterRoutes(Routes, .consume) ++ FilterRoutes(Routes, .reply) ++ FilterRoutes(Routes, .provide) ++ FilterRoutes(Routes, .rejected);
                /// The routes for just the `provide` method.
                pub const ProviderRoutes = FilterRoutes(Routes, .provide);
                /// The route keys for all consuming routes.
                pub const ConsRouteKeys = MessageRouteKeys(ConsRoutes);
                /// The call contexts for all consuming routes.
                pub const ConsCallContext = shared.UniteCallContext(ConsRoutes);

                /// The list of dependencies that are hard-required by the driver implementation united with the
                /// dependencies of each route.
                /// Verification is comptime. If any of these cannot be provided by the DepHub compilation fails.
                pub const Dependencies = shared.MergeDeps(
                    Routes ++ .{ReplayRoute},
                    &.{
                        // We need a client to make AMQP requests.
                        // It's a vtable so the implementation is swappable.
                        Client,
                        // We need a persistent allocator.
                        *PersistentAllocator,
                    },
                );

                /// A list of all types provided by this driver.
                pub const Provides = ConstructProviders(ProviderRoutes);

                /// A dependency context generated from this driver.
                pub const DependencyContext = ProvideAll(Provides);

                /// A static lookup map for routes.
                /// FIXME: Internally this generates keys... again. We already have some.
                /// Let's give the compiler a little break and reuse them.
                pub const map = shared.RouteMap(Routes);

                /// The events that this driver emits and/or handles.
                pub const EventType = enum(u12) {
                    /// An event that sends an amqp message.
                    /// @trait trigger
                    send = block_start,
                    /// An event that handles a received message.
                    /// @trait produce
                    recv,
                    /// An event that handles a message that was previously
                    /// published by us but nobody was listening for it.
                    /// FIXME: These should be recorded for replay if we do not handle them.
                    /// We should also expose a way for the user to record the message
                    /// even if they handle it.
                    unrouted,
                    /// An event that runs replays, publishing messages that
                    /// could not initially be sent to a target.
                    replay,
                    /// An event that publishes caller-supplied bytes to a runtime-chosen
                    /// exchange/routing key. See `Scheduler.publishRaw`.
                    /// @trait trigger
                    raw,
                    /// A `send` whose call context is owned by the event and released after
                    /// recording. See `Scheduler.publishOwned`.
                    /// @trait trigger
                    send_owned,
                };

                fn writeMessage(
                    w: *std.Io.Writer,
                    comptime what: @EnumLiteral(),
                    exchange: []const u8,
                    routing_key: []const u8,
                    body: []const u8,
                    props: *const Client.Properties,
                    redelivered: bool,
                ) !void {
                    try w.print(".{{.type=.{t},.exchange=\"{f}\",.routing_key=\"{f}\",.body_len={d}", .{
                        what, std.zig.fmtString(exchange), std.zig.fmtString(routing_key), body.len,
                    });
                    if (props.content_type) |t| try w.print(",.content_type=\"{f}\"", .{std.zig.fmtString(t)});
                    if (redelivered) try w.writeAll(",.redelivered=true");
                    try w.writeAll("}");
                }

                /// The payload for `send` events.
                /// It's an union keyed by the publish route id.
                pub const PublishData = PubCallContext;

                /// The payload for `recv` events.
                const ConsumeData = struct {
                    consumer_tag: ConsRouteKeys,
                    body: []const u8,
                    internal: Client.Response,
                    /// Where its consumer learns how it went.
                    settlements: *Settlements,
                    io: std.Io,

                    fn settle(self: ConsumeData, outcome: @import("settlement.zig").Outcome) void {
                        const in = &self.internal.incoming;
                        self.settlements.settle(self.io, in.connection, in.delivery_tag, outcome);
                    }

                    /// Runs once the event is over, however that went. A
                    /// delivery that isn't settled by now never reached its
                    /// handler: it goes back to the queue, but only once, so
                    /// that a lasting failure doesn't send it round forever.
                    pub fn release(self: ConsumeData) void {
                        self.settle(if (self.internal.incoming.redelivered) .reject else .requeue);
                        var internal = self.internal;
                        internal.deinit();
                    }

                    /// kwev record: where the message came from and what it
                    /// was like, but not the body, which may hold secrets.
                    pub fn write(self: ConsumeData, w: *std.Io.Writer) !void {
                        const in = &self.internal.incoming;
                        try writeMessage(w, .AmqpConsume, in.exchange, in.routing_key, self.body, &in.message.basic_properties, in.redelivered);
                    }
                };

                /// The payload for `unrouted` events.
                /// Mostly equivalent to `ConsumeData` but is backed by a different source.
                const UnroutedData = struct {
                    publisher_tag: UnroutedRouteKeys,
                    body: []const u8,
                    internal: Client.ReturnedMessage,

                    /// Called by the runtime after the event has been recorded.
                    pub fn release(self: UnroutedData) void {
                        var internal = self.internal;
                        internal.deinit();
                    }

                    /// As `ConsumeData.write`: where the message should have gone.
                    pub fn write(self: UnroutedData, w: *std.Io.Writer) !void {
                        const m = &self.internal;
                        try writeMessage(w, .AmqpUnrouted, m.exchange, m.routing_key, self.body, &m.message.basic_properties, false);
                    }
                };

                /// The payload for `replay ` events.
                /// Empty.
                const ReplayData = struct {
                    pub fn write(self: ReplayData, w: *std.Io.Writer) !void {
                        _ = self;
                        try w.writeAll(".{.type=.AmqpReplay}");
                    }
                };

                /// The payload for `raw` events: a publish whose exchange, routing
                /// key and body were chosen at runtime. Owns its slices; the
                /// runtime calls `release` once the event has been recorded.
                pub const RawData = struct {
                    exchange: []const u8,
                    routing_key: []const u8,
                    body: []const u8,
                    /// Comptime/static string; lands in the x-publisher-key header. Not owned.
                    publisher_key: []const u8,
                    norecord: bool,
                    encoding: schema.Encoding,
                    owner: std.mem.Allocator,

                    const RecordType = enum { AmqpRaw };

                    /// kwev record. Exchange and routing key come from user input
                    /// (URL captures and the like), so go through the ZON
                    /// serializer for escaping. Never writes the body: records are
                    /// u16-length-prefixed and the body may be anything.
                    pub fn write(self: RawData, w: *std.Io.Writer) !void {
                        try std.zon.stringify.serialize(.{
                            .type = RecordType.AmqpRaw,
                            .exchange = self.exchange,
                            .routing_key = self.routing_key,
                            .publisher_key = self.publisher_key,
                            .body_len = self.body.len,
                            .norecord = self.norecord,
                        }, .{ .whitespace = false }, w);
                    }

                    /// Called by the runtime after the event has been recorded.
                    pub fn release(self: RawData) void {
                        self.owner.free(self.exchange);
                        self.owner.free(self.routing_key);
                        self.owner.free(self.body);
                    }
                };

                /// The payload for `send_owned` events: a `send` whose call
                /// context was deep-copied at enqueue (`Scheduler.publishOwned`).
                pub const OwnedPublishData = struct {
                    data: PublishData,
                    owner: std.mem.Allocator,

                    /// Same record body as a plain `send` so tooling sees one shape.
                    pub fn write(self: OwnedPublishData, w: *std.Io.Writer) !void {
                        try core.redact.serialize(self.data, .{ .whitespace = false, .emit_default_optional_fields = false }, w);
                    }

                    /// Called by the runtime after the event has been recorded.
                    pub fn release(self: OwnedPublishData) void {
                        if (comptime metac.fields(PublishData).len == 0) return;
                        switch (self.data) {
                            inline else => |ctx| {
                                // A route whose context is not ownable can never
                                // have been enqueued: `publishOwned` refuses it at
                                // comptime. Keep `release` compiling for such apps.
                                if (comptime core.owned.isOwnable(@TypeOf(ctx))) {
                                    core.owned.deepFree(self.owner, ctx);
                                } else unreachable;
                            },
                        }
                    }
                };

                /// The actual event payload union.
                pub const EventValues = union(EventType) {
                    send: PublishData,
                    recv: ConsumeData,
                    unrouted: UnroutedData,
                    replay: ReplayData,
                    raw: RawData,
                    send_owned: OwnedPublishData,
                };

                /// TODO: This should be removed.
                pub inline fn __block_end() u12 {
                    comptime {
                        return block_start + meta.count(EventType);
                    }
                }

                /// Construct a type-safe closure around the entire event set.
                /// This is the runtime handler.
                pub fn Yield(comptime ET: type, comptime EV: type, comptime client_name: []const u8) type {
                    const E = Event(ET, EV);
                    return struct {
                        /// The same queue used by the server.
                        queue: ?*MPMCQueue(E) = null,
                        io: std.Io,
                        /// Interrupts the consumer's 500 ms retry wait after dependency scope
                        /// creation fails. `stop` broadcasts to wake waiting consumers.
                        cond: std.Io.Condition = .init,
                        /// Mutex used for `cond` waits and held during route template cleanup.
                        /// The shutdown flag is accessed atomically, independently of this mutex.
                        mutex: std.Io.Mutex = .init,
                        should_run: bool = true,
                        /// One for each consumer loop. Here, as handlers may
                        /// still report to them after the loops are gone.
                        settlements: [jobs]Settlements = @splat(.{}),
                        metric_state: driver_metrics.State = .{},
                        mounted_metrics: if (driver_metrics.enabled) ?*driver_metrics.State else void = if (driver_metrics.enabled) null else {},

                        const Self = @This();

                        pub fn snapshotDriverMetrics(self: *const Self) ?driver_metrics.Snapshot {
                            if (driver_metrics.enabled) if (self.mounted_metrics) |state| return state.snapshot();
                            return self.metric_state.snapshot();
                        }

                        pub fn bindDriverMetrics(self: *Self, inj: *dep.DepCtx) !void {
                            if (driver_metrics.enabled and inj.contains(*driver_metrics.State)) {
                                self.mounted_metrics = try inj.require(*driver_metrics.State);
                            }
                        }

                        inline fn metrics(self: *Self) *driver_metrics.State {
                            if (driver_metrics.enabled) if (self.mounted_metrics) |state| return state;
                            return &self.metric_state;
                        }

                        /// A function that lets the server know what events we accept.
                        /// We use their helper to tell them we just handle our own set.
                        pub const accepts = server.genAccepts(ET, EventType);

                        /// The scheduler is the main point of interaction the outside world has with the driver.
                        /// It lets us sneak out the event types in places where they would be otherwise unknowable.
                        /// This means that any interaction with the driver is type-safe and compiler-checked.
                        pub const Scheduler = struct {
                            /// We hold a reference to the initial driver.
                            parent: *Self,

                            /// Publish a message with the given payload.
                            /// Optionally accepts an injector to propagate the current correlation id with a new hop.
                            /// FIXME: The above should not be optional. Always require the injector.
                            pub fn publish(self: @This(), data: PublishData, extra: struct { inj: ?*dep.DepCtx = null }) !void {
                                const value = @unionInit(
                                    EV,
                                    @tagName(key),
                                    .{
                                        .send = data,
                                    },
                                );

                                var ev = E{
                                    .event_data = value,
                                    .event_type = @field(ET, @tagName(key) ++ "_send"),
                                };

                                if (extra.inj) |inj| {
                                    const p = try inj.require(EventProperties);
                                    if (p.correlation_id.isUnset()) {
                                        std.log.err("scheduling a publish from a handler without a correlation id (bug)", .{});
                                    }
                                    ev.properties.correlation_id = p.correlation_id;
                                }

                                _ = self.parent.queue.?.tryPush(
                                    self.parent.io,
                                    ev,
                                    std.time.ns_per_ms * 1,
                                ) catch |e| switch (e) {
                                    error.WouldBlock => {
                                        // The queue did not gain a free slot within 1 ms.
                                        // Executing the send handler inline would require an
                                        // injector for this AMQP driver's dependency scope;
                                        // extra.inj belongs to the caller and may have a
                                        // different scope. Until the dependency system can
                                        // provide the target scope here, queue saturation
                                        // remains fatal.
                                        @panic("Preemptive execution is not implemented!");
                                    },
                                    else => return e,
                                };
                            }

                            /// Construct an event that can publish a message with the given payload.
                            /// This does NOT schedule the event with the queue. That is the responsibility of the caller.
                            /// Optionally accepts an injector to propagate the current correlation id with a new hop.
                            /// FIXME: The above should not be optional. Always require the injector.
                            pub fn publishLater(self: @This(), data: PublishData, extra: struct { inj: ?*dep.DepCtx = null }) !E {
                                _ = self;
                                const value = @unionInit(
                                    EV,
                                    @tagName(key),
                                    .{
                                        .send = data,
                                    },
                                );

                                var ev = E{
                                    .event_data = value,
                                    .event_type = @field(ET, @tagName(key) ++ "_send"),
                                };

                                if (extra.inj) |inj| {
                                    const p = try inj.require(EventProperties);
                                    if (p.correlation_id.isUnset()) {
                                        std.log.err("scheduling a publish from a handler without a correlation id (bug)", .{});
                                    }
                                    ev.properties.correlation_id = p.correlation_id;
                                }

                                return ev;
                            }

                            /// Queue a replay pass over the recording dir..
                            /// Optionally accepts an injector to propagate the current correlation id with a new hop.
                            /// FIXME: The above should not be optional. Always require the injector.
                            pub fn replay(self: @This(), extra: struct { inj: ?*dep.DepCtx = null }) !void {
                                var ev = E{
                                    .event_data = @unionInit(EV, @tagName(key), .{ .replay = .{} }),
                                    .event_type = @field(ET, @tagName(key) ++ "_replay"),
                                };

                                if (extra.inj) |inj| {
                                    const p = try inj.require(EventProperties);
                                    ev.properties.correlation_id = p.correlation_id;
                                }

                                _ = self.parent.queue.?.tryPush(
                                    self.parent.io,
                                    ev,
                                    std.time.ns_per_ms * 1,
                                ) catch |e| switch (e) {
                                    // It's fine if a replay can't be scheduled.
                                    // We can just do it again next time. No data is lost.
                                    error.WouldBlock => std.log.warn(
                                        "Event queue full; replay trigger dropped.",
                                        .{},
                                    ),
                                    else => return e,
                                };
                            }

                            /// Arguments for `publishRaw`.
                            pub const RawArgs = struct {
                                exchange: []const u8,
                                routing_key: []const u8,
                                body: []const u8,
                                norecord: bool = false,
                                encoding: schema.Encoding = .json,
                            };

                            /// Publish caller-supplied bytes to a runtime-chosen exchange/routing key.
                            /// Everything is copied at enqueue and released after the event is recorded.
                            ///
                            /// Returns `error.NameTooLong` when either name exceeds the AMQP
                            /// shortstr limit and `error.QueueFull` when the event queue stays
                            /// full for 1 ms (see `enqueueOwned`).
                            pub fn publishRaw(
                                self: @This(),
                                args: RawArgs,
                                comptime publisher_key: []const u8,
                                extra: struct { inj: *dep.DepCtx },
                            ) !void {
                                if (args.exchange.len > 255 or args.routing_key.len > 255) return error.NameTooLong;

                                const p = try extra.inj.require(EventProperties);
                                if (p.correlation_id.isUnset()) {
                                    std.log.err("scheduling a raw publish from a handler without a correlation id (bug)", .{});
                                }

                                const owner = try ownedAllocator(extra.inj, "raw");
                                const exchange = try owner.dupe(u8, args.exchange);
                                errdefer owner.free(exchange);
                                const routing_key = try owner.dupe(u8, args.routing_key);
                                errdefer owner.free(routing_key);
                                const body = try owner.dupe(u8, args.body);
                                errdefer owner.free(body);

                                const data = RawData{
                                    .exchange = exchange,
                                    .routing_key = routing_key,
                                    .body = body,
                                    .publisher_key = publisher_key,
                                    .norecord = args.norecord,
                                    .encoding = args.encoding,
                                    .owner = owner,
                                };

                                try self.enqueueOwned(.{
                                    .event_data = @unionInit(EV, @tagName(key), .{ .raw = data }),
                                    .event_type = @field(ET, @tagName(key) ++ "_raw"),
                                    .properties = .{ .correlation_id = p.correlation_id },
                                });
                            }

                            /// `publish`, but the call context is deep-copied at enqueue and released
                            /// after the event is recorded, so callers may pass request-scoped slices.
                            /// Every publish route's call context must be accepted by
                            /// `core.owned.deepDupe`; the compile error names the offending field.
                            pub fn publishOwned(
                                self: @This(),
                                data: PublishData,
                                extra: struct { inj: *dep.DepCtx },
                            ) !void {
                                const p = try extra.inj.require(EventProperties);
                                if (p.correlation_id.isUnset()) {
                                    std.log.err("scheduling an owned publish from a handler without a correlation id (bug)", .{});
                                }

                                const owner = try ownedAllocator(extra.inj, "owned");
                                const copy: PublishData = switch (data) {
                                    inline else => |ctx, tag| @unionInit(
                                        PublishData,
                                        @tagName(tag),
                                        try core.owned.deepDupe(owner, ctx),
                                    ),
                                };
                                const owned = OwnedPublishData{ .data = copy, .owner = owner };
                                errdefer owned.release();

                                try self.enqueueOwned(.{
                                    .event_data = @unionInit(EV, @tagName(key), .{ .send_owned = owned }),
                                    .event_type = @field(ET, @tagName(key) ++ "_send_owned"),
                                    .properties = .{ .correlation_id = p.correlation_id },
                                });
                            }

                            /// The allocator that owns copied payloads. A fixed per-driver
                            /// tag rather than the route-attributed `mem.TaggedAllocator`:
                            /// that factory needs an operation on the injector, which
                            /// lifecycle and some cron callers do not have.
                            fn ownedAllocator(inj: *dep.DepCtx, comptime suffix: []const u8) !std.mem.Allocator {
                                const persistent = try inj.require(*PersistentAllocator);
                                return persistent.allocatorFor(comptime @tagName(Root.kind) ++ ":" ++ @tagName(key) ++ ":" ++ suffix);
                            }

                            /// Queue an event whose payload owns heap memory. Unlike
                            /// `publish`, a full queue is reported as `error.QueueFull`
                            /// rather than a panic: these callers are synchronous (an HTTP
                            /// handler can answer 503) and a gateway must not die on a
                            /// burst. The caller's errdefers release the copies.
                            fn enqueueOwned(self: @This(), ev: E) !void {
                                _ = self.parent.queue.?.tryPush(
                                    self.parent.io,
                                    ev,
                                    std.time.ns_per_ms * 1,
                                ) catch |e| switch (e) {
                                    error.WouldBlock => return error.QueueFull,
                                    else => return e,
                                };
                            }
                        };

                        pub fn init(io: std.Io) @This() {
                            return .{ .io = io };
                        }

                        pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
                            self.mutex.lockUncancelable(self.io);
                            defer self.mutex.unlock(self.io);
                            _ = allocator;

                            inline for (ConsRoutes) |CR| {
                                const RRT = @TypeOf(CR.routing_key).TemplateType;
                                const RET = @TypeOf(CR.exchange).TemplateType;
                                if (comptime RRT == .dependant) {
                                    CR.routing_key.deinit();
                                }
                                if (comptime RET == .dependant) {
                                    CR.exchange.deinit();
                                }
                                if (comptime CR.meta.Queue.TemplateType == .dependant) {
                                    CR.queue.deinit();
                                }
                            }
                        }

                        fn dispatchPublish(
                            k: PubRouteKeys,
                            inj: *dep.DepCtx,
                            ctx: PubCallContext,
                            evprop: EventPropertiesEx,
                        ) anyerror!schema.SendMessage {
                            switch (k) {
                                inline else => |e| {
                                    const idx = comptime @backingInt(e);
                                    const R = comptime PubRoutes[idx];
                                    const rctx = @field(ctx, @tagName(e));
                                    return try @call(
                                        .auto,
                                        R.call,
                                        .{ inj, rctx, evprop },
                                    );
                                },
                            }
                        }

                        fn dispatchUnrouted(
                            k: UnroutedRouteKeys,
                            inj: *dep.DepCtx,
                            event: *const UnroutedData,
                            evprop: EventPropertiesEx,
                        ) anyerror!void {
                            if (comptime UnroutedRoutes.len == 0) return;
                            switch (k) {
                                inline else => |e| {
                                    const idx = comptime @backingInt(e);
                                    const R = comptime UnroutedRoutes[idx];
                                    const RCtx = comptime @FieldType(UnroutedCallContext, @tagName(e));
                                    const allocator = try (try inj.require(mem.TaggedAllocator)).allocatorFor("payload");
                                    const rctx = try codec.decodePayload(
                                        RCtx,
                                        allocator,
                                        event.body,
                                        event.internal.message.basic_properties.content_type,
                                    );
                                    defer rctx.deinit();
                                    return @call(
                                        .auto,
                                        R.call,
                                        .{ inj, rctx.value, evprop },
                                    );
                                },
                            }
                        }

                        fn dispatchConsume(
                            self: *Self,
                            k: ConsRouteKeys,
                            inj: *dep.DepCtx,
                            ctx: []const u8,
                            evprop: EventPropertiesEx,
                            event: *const ConsumeData,
                            client: Client,
                        ) anyerror!void {
                            if (comptime ConsRoutes.len == 0) return;
                            switch (k) {
                                inline else => |e| {
                                    std.debug.assert(std.meta.activeTag(event.internal) == .incoming);
                                    const idx = comptime @backingInt(e);
                                    const R = comptime ConsRoutes[idx];
                                    const RCtx = comptime @FieldType(ConsCallContext, @tagName(e));
                                    const allocator = try (try inj.require(mem.TaggedAllocator)).allocatorFor("payload");
                                    const rctx = try codec.decodePayload(
                                        RCtx,
                                        allocator,
                                        ctx,
                                        event.internal.incoming.message.basic_properties.content_type,
                                    );
                                    defer rctx.deinit();
                                    const delivery: Delivery = .{ .redelivered = event.internal.incoming.redelivered };

                                    if (comptime R.method == .reply) {
                                        // A null reply (optional return) is a deliberate
                                        // decline: stay silent instead of erroring out.
                                        var h = self.callConsumerRoute(R, inj, rctx.value, evprop, delivery) catch |err| switch (err) {
                                            error.Canceled => {
                                                std.log.debug("Reply route '{s}' declined; staying silent.", .{@tagName(e)});
                                                if (inj.require(*EventProperties)) |p| p.err = @errorName(err) else |_| {}
                                                return;
                                            },
                                            else => return err,
                                        };

                                        const route = event.internal.incoming.message.basic_properties.reply_to;

                                        if (route) |r| {
                                            h.options.routing_key = r;
                                        } else {
                                            h.options.routing_key = event.internal.incoming.routing_key;
                                        }

                                        // Function scope: `h` keeps pointing into
                                        // this buffer through `client.publish`.
                                        var correlation_id: [128]u8 = undefined;
                                        if (h.options.correlation_id == null) {
                                            h.options.correlation_id = std.fmt.bufPrint(
                                                &correlation_id,
                                                "{f}",
                                                .{evprop.correlation_id},
                                            ) catch unreachable;
                                        }

                                        try self.publishToClient(client, h, evprop.correlation_id);
                                    } else {
                                        return self.callConsumerRoute(R, inj, rctx.value, evprop, delivery);
                                    }
                                },
                            }
                        }

                        fn callConsumerRoute(self: *Self, comptime R: type, inj: *dep.DepCtx, ctx: R.CallContext, evprop: EventPropertiesEx, delivery: Delivery) klib.meta.Return(R.call) {
                            const result = R.call(inj, ctx, evprop, delivery) catch |err| {
                                self.metrics().increment(if (err == error.Canceled) .consumer_routes_canceled else .consumer_route_errors);
                                return err;
                            };
                            self.metrics().increment(.consumer_routes_completed);
                            return result;
                        }

                        pub fn bind(self: *@This(), queue: *MPMCQueue(E)) void {
                            self.queue = queue;
                        }

                        pub fn scheduler(self: *@This()) Scheduler {
                            return .{
                                .parent = self,
                            };
                        }

                        /// Services the client pool until the driver stops: a
                        /// client that only publishes, or waits for a slow
                        /// handler, would lose its connection otherwise.
                        fn servicePool(self: *@This(), deps: anytype, allocator: mem.TaggedAllocator) void {
                            const alloc = allocator.allocator();
                            var ctx = deps.compile(key, .static, alloc) catch |e| {
                                std.log.warn("[{s}] Idle connections won't be kept alive: {t}.", .{ @tagName(key), e });
                                return;
                            };
                            defer ctx.cache.deinit(alloc);
                            // An application may bring clients of its own.
                            if (!ctx.contains(*Pool)) return;
                            const pool = ctx.require(*Pool) catch return;
                            const interval = pool.service_interval orelse return;
                            while (@atomicLoad(bool, &self.should_run, .acquire)) {
                                {
                                    self.mutex.lockUncancelable(self.io);
                                    defer self.mutex.unlock(self.io);
                                    self.cond.waitTimeout(self.io, &self.mutex, .{ .duration = .{ .raw = interval, .clock = .awake } }) catch |e| switch (e) {
                                        error.Timeout => {},
                                        error.Canceled => return,
                                    };
                                }
                                pool.service();
                            }
                        }

                        /// Spawn all the jobs that will be consuming messages,
                        /// if listening, and the pool's upkeep.
                        pub fn watch(
                            self: *@This(),
                            io: std.Io,
                            group: *std.Io.Group,
                            deps: anytype,
                            allocator: mem.TaggedAllocator,
                        ) anyerror!void {
                            const Upkeep = struct {
                                fn run(s: *Self, d: @TypeOf(deps), a: @TypeOf(allocator)) void {
                                    s.servicePool(d, a);
                                }
                            };
                            try group.concurrent(io, Upkeep.run, .{ self, deps, allocator });
                            if (!listen or jobs == 0) return;

                            // Long-lived consumer loops: always `concurrent`, never
                            // `async` (which may run inline once the Io's async
                            // limit is reached and would stall the server's fan-out).
                            const HandlerSelf = @This();
                            // `Io.Group.concurrent` needs a non-generic function
                            // (it builds an ArgsTuple), so bind the deps type here.
                            const Runner = struct {
                                fn run(s: *HandlerSelf, d: @TypeOf(deps), a: @TypeOf(allocator), job: usize) void {
                                    s.watch_inner(d, a, &s.settlements[job]);
                                }
                            };
                            for (0..jobs) |job| {
                                try group.concurrent(io, Runner.run, .{ self, deps, allocator, job });
                            }
                        }

                        /// FIXME: Should this be pub? I don't think this should be pub.
                        pub fn watch_inner(self: *@This(), deps: anytype, allocator: mem.TaggedAllocator, settlements: *Settlements) void {
                            // FIXME: Fuck this function. It needs to be broken up into, like, 8.
                            outer: while (@atomicLoad(bool, &self.should_run, .acquire)) {
                                var sc = dep.scope(deps, key, allocator.allocator()) catch |e| {
                                    std.log.warn(
                                        "[{s},{d}] Failed to actualize scoped context: {t}; retrying.",
                                        .{ @tagName(key), std.Thread.getCurrentId(), e },
                                    );
                                    self.mutex.lockUncancelable(self.io);
                                    defer self.mutex.unlock(self.io);
                                    self.cond.waitTimeout(self.io, &self.mutex, .{ .duration = .{
                                        .raw = .fromMilliseconds(500),
                                        .clock = .awake,
                                    } }) catch |wait_err| switch (wait_err) {
                                        error.Timeout => {},
                                        error.Canceled => return,
                                    };
                                    continue :outer;
                                };

                                defer sc.deinit();
                                const inj: *dep.DepCtx = &sc.ctx;

                                const client = inj.require(Client) catch |e| {
                                    std.log.err(
                                        "[{s},{d}] Client unavailable after actualization: {t}",
                                        .{ @tagName(key), std.Thread.getCurrentId(), e },
                                    );
                                    continue :outer;
                                };
                                const persistent = inj.require(*PersistentAllocator) catch unreachable;
                                const alloc = allocator.allocator();
                                const template_alloc = persistent.allocatorFor(comptime @tagName(Root.kind) ++ ":" ++ @tagName(key) ++ ":template") catch unreachable;
                                var dependant_bindings = std.ArrayList(*shared.DTValue).empty;
                                defer {
                                    for (dependant_bindings.items) |arcval| {
                                        arcval.unref();
                                    }
                                    dependant_bindings.deinit(alloc);
                                }
                                // Whatever ends this turn, no consumer may
                                // stay bound on a client that goes back to
                                // the pool: nobody would read its deliveries.
                                // The broker takes the open ones back.
                                defer {
                                    client.disconnect() catch {};
                                    settlements.deinit(self.io, alloc);
                                }
                                // Every consumer gets its own copy of a dead
                                // letter, and one of them has to do.
                                const reads_rejected = jobs > 0 and settlements == &self.settlements[0];
                                inline for (ConsRoutes, 0..) |CR, i| {
                                    const r = CR.routing_key.get(inj, template_alloc) catch unreachable;
                                    const rstr = if (@TypeOf(r) == *shared.DTValue) blk: {
                                        dependant_bindings.append(alloc, r) catch unreachable;
                                        break :blk r.ref().data.value;
                                    } else r;
                                    const e = CR.exchange.get(inj, template_alloc) catch unreachable;
                                    const estr = if (@TypeOf(e) == *shared.DTValue) blk: {
                                        dependant_bindings.append(alloc, e) catch unreachable;
                                        break :blk e.ref().data.value;
                                    } else e;

                                    const q = CR.queue.get(inj, template_alloc) catch unreachable;
                                    const qstr = if (@TypeOf(q) == *shared.DTValue) blk: {
                                        dependant_bindings.append(alloc, q) catch unreachable;
                                        break :blk q.ref().data.value;
                                    } else q;

                                    const tag: ConsRouteKeys = comptime @fromBackingInt(@intCast(i));
                                    const static = comptime @tagName(tag);
                                    const dyn = static;
                                    if (CR.method != .rejected or reads_rejected) {
                                        std.log.info("[{d},{d}] Binding {s}({s}): {s},{s}", .{
                                            i,
                                            std.Thread.getCurrentId(),
                                            static,
                                            dyn,
                                            rstr,
                                            estr,
                                        });
                                        _ = client.bind(
                                            if (CR.meta.queue == null) null else qstr,
                                            rstr,
                                            estr,
                                            .{
                                                .channel_name = null,
                                                .consumer_tag = dyn,
                                                .own = CR.method == .rejected,
                                            },
                                        ) catch continue :outer;
                                    }
                                }
                                // The breaker hides a lost connection, and
                                // the client makes a new one by itself; the
                                // consumers are on neither. Null while the
                                // broker is away and the fallback stands in.
                                const bound = client.connection();
                                inner: while (@atomicLoad(bool, &self.should_run, .acquire)) {
                                    var u: usize = 0;
                                    inline for (ConsRoutes, 0..) |CR, i| {
                                        const r = CR.routing_key.get(inj, template_alloc) catch unreachable;
                                        const e = CR.exchange.get(inj, template_alloc) catch unreachable;
                                        const RRT = @TypeOf(r);
                                        const RET = @TypeOf(e);
                                        const q = CR.queue.get(inj, template_alloc) catch unreachable;
                                        const RQT = @TypeOf(q);
                                        if (RRT == []const u8 and RET == []const u8 and RQT == []const u8) continue;
                                        var should_update_r = false;
                                        var should_update_e = false;
                                        var should_update_q = false;
                                        const rstr = if (@TypeOf(r) == *shared.DTValue) blk: {
                                            defer u += 1;
                                            const exisiting = dependant_bindings.items[u];

                                            if (exisiting.data.data.invariant == r.data.data.invariant) {
                                                break :blk exisiting.data.data.value;
                                            }
                                            should_update_r = true;

                                            exisiting.unref();
                                            dependant_bindings.items[u] = r;

                                            break :blk r.ref().data.value;
                                        } else r;
                                        const estr = if (@TypeOf(e) == *shared.DTValue) blk: {
                                            defer u += 1;
                                            const exisiting = dependant_bindings.items[u];

                                            if (exisiting.data.data.invariant == e.data.data.invariant) {
                                                break :blk exisiting.data.data.value;
                                            }
                                            should_update_e = true;

                                            exisiting.unref();
                                            dependant_bindings.items[u] = e;

                                            break :blk e.ref().data.value;
                                        } else e;
                                        const qstr = if (@TypeOf(q) == *shared.DTValue) blk: {
                                            defer u += 1;
                                            const exisiting = dependant_bindings.items[u];

                                            if (exisiting.data.data.invariant == q.data.data.invariant) {
                                                break :blk exisiting.data.data.value;
                                            }
                                            should_update_q = true;

                                            exisiting.unref();
                                            dependant_bindings.items[u] = q;

                                            break :blk q.ref().data.value;
                                        } else q;

                                        if (should_update_e or should_update_r or should_update_q) {
                                            const tag: ConsRouteKeys = comptime @fromBackingInt(@intCast(i));
                                            const static = comptime @tagName(tag);
                                            const dyn = static;
                                            client.unbind(dyn, .{ .channel_name = null }) catch {};
                                            _ = client.bind(
                                                if (CR.meta.queue == null) null else qstr,
                                                rstr,
                                                estr,
                                                .{
                                                    .channel_name = null,
                                                    .consumer_tag = dyn,
                                                },
                                            ) catch continue :outer;
                                        }
                                    }
                                    self.sendSettled(client, settlements) catch continue :outer;
                                    const poll: i64 = if (settlements.open(self.io)) busy_poll else idle_poll;
                                    const msg = client.consume(poll) catch |e| {
                                        std.log.warn(
                                            "Encountered an error '{s}' while consuming from queue.",
                                            .{@errorName(e)},
                                        );
                                        continue :outer;
                                    };
                                    if (client.connection() != bound) {
                                        std.log.info("[{s}] The broker connection changed; binding the consumers again.", .{@tagName(key)});
                                        if (msg) |m| {
                                            var unread = m;
                                            unread.deinit();
                                        }
                                        continue :outer;
                                    }
                                    if (msg == null) continue;

                                    switch (msg.?) {
                                        .returned => |ret| {
                                            self.metrics().increment(.returned);
                                            // Owned until handed off to the queue: every path that doesn't push must deinit.
                                            var returned = ret;
                                            const headers = returned.message.basic_properties.headers;
                                            const pub_key = headers.get(Client.publisher_header) orelse {
                                                std.log.warn("Dropping returned message without a publisher key.", .{});
                                                returned.deinit();
                                                continue :inner;
                                            };
                                            std.log.info("Unrouted to: {s}", .{pub_key});
                                            //FIXME: Validate that the the context is the same as the output of the publisher. This feels like the wrong place for that though.
                                            const unroute_key = std.meta.stringToEnum(UnroutedRouteKeys, pub_key) orelse {
                                                std.log.warn("Dropping unhandled unrouted message: {s}", .{pub_key});
                                                returned.deinit();
                                                continue :inner;
                                            };
                                            const data = UnroutedData{
                                                .body = returned.message.body,
                                                .publisher_tag = unroute_key,
                                                .internal = returned,
                                            };
                                            const val = @unionInit(
                                                EV,
                                                @tagName(key),
                                                .{ .unrouted = data },
                                            );

                                            _ = self.queue.?.tryPush(self.io, .{
                                                .event_type = @field(ET, @tagName(key) ++ "_unrouted"),
                                                .event_data = val,
                                                .properties = returned.eventProperties(),
                                            }, std.time.ns_per_ms * 1) catch {
                                                // The handler will never see it; free it here.
                                                returned.deinit();
                                                continue :inner;
                                            };
                                        },
                                        .incoming => |in| self.acceptDelivery(alloc, client, settlements, in) catch continue :outer,
                                    }
                                }
                                self.settleRemaining(client, settlements);
                            }
                        }

                        /// Tells the broker what the handlers reported since
                        /// the last call.
                        fn sendSettled(self: *Self, client: Client, settlements: *Settlements) !void {
                            const connection = settlements.connection;
                            while (settlements.next(self.io)) |action| switch (action) {
                                .ack => |a| client.ack(a.tag, .{ .connection = connection, .multiple = a.multiple }) catch |err| {
                                    std.log.warn("Encountered an error '{s}' while acking message {d}.", .{ @errorName(err), a.tag });
                                    return err;
                                },
                                .reject => |r| client.reject(r.tag, r.requeue, .{ .connection = connection }) catch |err| {
                                    std.log.warn("Encountered an error '{s}' while rejecting message {d}.", .{ @errorName(err), r.tag });
                                    return err;
                                },
                            };
                        }

                        /// On the way out: the server still drains its queue,
                        /// and what those handlers did must not be delivered
                        /// to someone else as well.
                        fn settleRemaining(self: *Self, client: Client, settlements: *Settlements) void {
                            const deadline = std.Io.Clock.awake.now(self.io).addDuration(stop_grace);
                            while (true) {
                                self.sendSettled(client, settlements) catch return;
                                if (!settlements.open(self.io)) return;
                                if (std.Io.Clock.awake.now(self.io).durationTo(deadline).toNanoseconds() <= 0) break;
                                self.io.sleep(.fromMilliseconds(10), .awake) catch break;
                            }
                            std.log.warn("[{s}] Stopping with deliveries still in their handlers; the broker will redeliver them.", .{@tagName(key)});
                        }

                        /// Owns the delivery until admission transfers it to
                        /// the queue. It is settled once its handler ran
                        /// (`ConsumeData.settle`), through `settlements`.
                        fn acceptDelivery(
                            self: *Self,
                            allocator: std.mem.Allocator,
                            client: Client,
                            settlements: *Settlements,
                            delivery: Client.MessageResponse,
                        ) !void {
                            self.metrics().increment(.delivered);
                            if (delivery.redelivered) self.metrics().increment(.redelivered);
                            const consumer_tag = std.meta.stringToEnum(ConsRouteKeys, delivery.consumer_tag) orelse @panic("Unknown message");
                            const data: ConsumeData = .{
                                .body = delivery.message.body,
                                .consumer_tag = consumer_tag,
                                .internal = .{ .incoming = delivery },
                                .settlements = settlements,
                                .io = self.io,
                            };
                            defer client.reset();
                            settlements.deliver(self.io, allocator, delivery.connection, delivery.delivery_tag) catch |err| {
                                std.log.warn("Can't keep track of message {d} ({t}); reconnecting.", .{ delivery.delivery_tag, err });
                                var owned = delivery;
                                owned.deinit();
                                return err;
                            };
                            const val = @unionInit(EV, @tagName(key), .{ .recv = data });
                            _ = self.queue.?.tryPush(self.io, .{
                                .event_type = @field(ET, @tagName(key) ++ "_recv"),
                                .event_data = val,
                                .properties = delivery.eventProperties(),
                            }, std.time.ns_per_ms) catch {
                                self.metrics().increment(.admission_failures);
                                data.settle(.requeue);
                                var owned = delivery;
                                owned.deinit();
                                return;
                            };
                            self.metrics().increment(.admitted);
                        }

                        /// Stop the driver.
                        /// This will do it's best to wake up if they are asleep.
                        /// Still, there is a chance that it takes a full cycle for the message to arrive.
                        pub fn stop(self: *@This()) void {
                            @atomicStore(bool, &self.should_run, false, .release);
                            self.cond.broadcast(self.io);
                        }

                        /// Handle an event.
                        /// This is techninally monomorphised to a direct call of the correct event handler.
                        pub fn handle(self: *@This(), comptime ehint: ET, event: E, inj: *dep.DepCtx) anyerror!void {
                            const et: EventType = comptime @fromBackingInt(@intCast(@backingInt(ehint)));
                            const ev: EventValues = @field(event.event_data, @tagName(key));

                            const ep = event.properties.extend(comptime @tagName(ehint), comptime @tagName(key));

                            try switch (et) {
                                inline .send => inj.call_first(publish, .{
                                    self,
                                    ev.send,
                                    ep,
                                }),
                                inline .recv => inj.call_first(consume, .{
                                    self,
                                    ev.recv,
                                    ep,
                                }),
                                inline .unrouted => inj.call_first(unrouted, .{
                                    self,
                                    ev.unrouted,
                                    ep,
                                }),
                                inline .replay => inj.call_first(replayEvent, .{
                                    self,
                                    ev.replay,
                                    ep,
                                }),
                                inline .raw => inj.call_first(publishRawEvent, .{
                                    self,
                                    ev.raw,
                                    ep,
                                }),
                                inline .send_owned => inj.call_first(publish, .{
                                    self,
                                    ev.send_owned.data,
                                    ep,
                                }),
                            };
                        }

                        /// Handles a raw publish event. The payload is not freed
                        /// here: the runtime releases it after recording, which
                        /// also covers the case where resolving `client` fails
                        /// before this body runs.
                        fn publishRawEvent(
                            self: *@This(),
                            event: RawData,
                            evprop: EventPropertiesEx,
                            inj: *dep.DepCtx,
                            client: Client,
                        ) anyerror!void {
                            var evp = evprop;
                            evp.correlation_id = (try core.event.stampRoute(inj, client_name, @tagName(Root.kind), @tagName(key), RawRoute.id)).correlation_id;

                            var correlation_id: [128]u8 = undefined;
                            const msg = schema.SendMessage{
                                .body = event.body,
                                .options = .{
                                    .exchange = event.exchange,
                                    .routing_key = event.routing_key,
                                    .norecord = event.norecord,
                                    .publisher_key = event.publisher_key,
                                    .content_type = switch (event.encoding) {
                                        .json => schema.content_type_json,
                                        .zpack => schema.content_type_zpack,
                                    },
                                    .correlation_id = std.fmt.bufPrint(
                                        &correlation_id,
                                        "{f}",
                                        .{evp.correlation_id},
                                    ) catch unreachable,
                                },
                            };
                            try self.publishToClient(client, msg, evp.correlation_id);
                            try self.handleReturns(client);
                        }

                        /// Handles a replay event by dispatching the driver's
                        /// internal replay route.
                        fn replayEvent(
                            self: *@This(),
                            event: ReplayData,
                            evprop: EventPropertiesEx,
                            inj: *dep.DepCtx,
                        ) anyerror!void {
                            _ = event;
                            _ = evprop;
                            _ = try core.event.stampRoute(inj, client_name, @tagName(Root.kind), @tagName(key), ReplayRoute.id);
                            try ReplayRoute.callWithMetrics(inj, if (driver_metrics.enabled) self.metrics() else null);
                        }

                        /// Handles a publish event.
                        fn publish(
                            self: *@This(),
                            event: PublishData,
                            evprop: EventPropertiesEx,
                            inj: *dep.DepCtx,
                            client: Client,
                        ) anyerror!void {
                            const route = std.meta.activeTag(event);
                            var evp = evprop;
                            switch (route) {
                                inline else => |e| {
                                    const R = comptime PubRoutes[@backingInt(e)];
                                    evp.correlation_id = (try core.event.stampRoute(inj, client_name, @tagName(Root.kind), @tagName(key), R.id)).correlation_id;
                                },
                            }
                            var h = try dispatchPublish(
                                route,
                                inj,
                                event,
                                evp,
                            );
                            // Function scope: `h` keeps pointing into this
                            // buffer through `client.publish` below.
                            var correlation_id: [128]u8 = undefined;
                            if (h.options.correlation_id == null) {
                                h.options.correlation_id = std.fmt.bufPrint(
                                    &correlation_id,
                                    "{f}",
                                    .{evp.correlation_id},
                                ) catch unreachable;
                            }
                            // std.log.info("Publish: {t}", .{route});
                            try self.publishToClient(client, h, evp.correlation_id);
                            try self.handleReturns(client);
                        }

                        /// `cause` is the correlation id of the event the
                        /// publish belongs to; a recording client records it,
                        /// apart from the message's own `correlation_id`.
                        fn publishToClient(self: *Self, client: Client, msg: schema.SendMessage, cause: core.event.CorrelationID) !void {
                            const cause_bytes = cause.toBytes();
                            const opts: Client.ChannelOpts = .{ .correlation = if (cause.isUnset()) "" else &cause_bytes };
                            client.publish(msg, opts) catch |err| {
                                self.metrics().increment(.publish_errors);
                                return err;
                            };
                            self.metrics().publishAccepted();
                        }

                        /// Pick up a message the broker returned for the publish
                        /// that just happened and dispatch it as an `unrouted`
                        /// event. A raw publish whose `publisher_key` equals an
                        /// `unrouted:<id>` route id is handed to that route and
                        /// decoded as its schema; any other key is logged and dropped.
                        fn handleReturns(self: *@This(), client: Client) anyerror!void {
                            const ret = try client.getReturns(0);

                            if (ret == null) return;
                            self.metrics().increment(.returned);
                            // Owned until handed off to the queue: every path
                            // that doesn't push must deinit.
                            var returned = ret.?;

                            const headers = returned.message.basic_properties.headers;
                            const pub_key = headers.get(Client.publisher_header) orelse {
                                std.log.warn("Dropping returned message without a publisher key.", .{});
                                returned.deinit();
                                return;
                            };
                            std.log.info("Unrouted to: {s}", .{pub_key});
                            //FIXME: Validate that the the context is the same as the output of the publisher. This feels like the wrong place for that though.
                            const unroute_key = std.meta.stringToEnum(UnroutedRouteKeys, pub_key) orelse {
                                std.log.warn("Dropping unhandled unrouted message: {s}", .{pub_key});
                                returned.deinit();
                                return;
                            };
                            const data = UnroutedData{
                                .body = returned.message.body,
                                .publisher_tag = unroute_key,
                                .internal = returned,
                            };
                            const val = @unionInit(
                                EV,
                                @tagName(key),
                                .{ .unrouted = data },
                            );

                            _ = self.queue.?.tryPush(self.io, .{
                                .event_type = @field(ET, @tagName(key) ++ "_unrouted"),
                                .event_data = val,
                                .properties = returned.eventProperties(),
                            }, std.time.ns_per_ms * 1) catch unreachable;
                        }

                        /// Handle an unrouted event.
                        fn unrouted(
                            self: *@This(),
                            event: UnroutedData,
                            evprop: EventPropertiesEx,
                            injector: *dep.DepCtx,
                        ) anyerror!void {
                            _ = self;
                            var evp = evprop;
                            if (comptime UnroutedRoutes.len != 0) {
                                switch (event.publisher_tag) {
                                    inline else => |e| {
                                        const R = comptime UnroutedRoutes[@backingInt(e)];
                                        evp.correlation_id = (try core.event.stampRoute(injector, client_name, @tagName(Root.kind), @tagName(key), R.id)).correlation_id;
                                    },
                                }
                            }
                            try dispatchUnrouted(
                                event.publisher_tag,
                                injector,
                                &event,
                                evp,
                            );
                        }

                        /// Handle a consume event. The delivery is acked when
                        /// its route is done with it, declining included, and
                        /// rejected when it fails. With `error.Requeue` the
                        /// broker hands it out again, at once and to anybody:
                        /// for a route that can't go on, at shutdown for
                        /// example. `release` frees it.
                        fn consume(
                            self: *@This(),
                            event: ConsumeData,
                            evprop: EventPropertiesEx,
                            injector: *dep.DepCtx,
                            client: Client,
                        ) anyerror!void {
                            self.runConsumer(event, evprop, injector, client) catch |err| {
                                event.settle(switch (err) {
                                    error.Canceled => .ack,
                                    error.Requeue => .requeue,
                                    else => .reject,
                                });
                                return err;
                            };
                            event.settle(.ack);
                        }

                        fn runConsumer(
                            self: *@This(),
                            event: ConsumeData,
                            evprop: EventPropertiesEx,
                            injector: *dep.DepCtx,
                            client: Client,
                        ) anyerror!void {
                            const route = event.consumer_tag;
                            var evp = evprop;
                            if (comptime ConsRoutes.len != 0) {
                                switch (route) {
                                    inline else => |e| {
                                        const R = comptime ConsRoutes[@backingInt(e)];
                                        evp.correlation_id = (try core.event.stampRoute(injector, client_name, @tagName(Root.kind), @tagName(key), R.id)).correlation_id;
                                    },
                                }
                            }
                            try dispatchConsume(
                                self,
                                route,
                                injector,
                                event.body,
                                evp,
                                &event,
                                client,
                            );
                        }
                    };
                }
            };
        }
    };

    return H.AmqpHandler;
}

/// The capabilities of the routes.
/// These are queryable and modifyable by middleware.
/// An effort should be made to keep their naming consistent
/// and types generic so that brave middleware may attempt to
/// support multiple backends with one implementation.
pub const CapabilityType = enum {
    method,
    routing_key,
    exchange,
};

/// The actual capability types
pub fn Capability(comptime ET: type, comptime RT: type) type {
    return union(CapabilityType) {
        method: Method,
        routing_key: RT,
        exchange: ET,
    };
}

/// Parses a container into route, baking in `Context' for parameterized route lookups.
pub fn From(comptime Container: type, comptime Context: type) []type {
    const routes = comptime blk: {
        var rp = RouteParser(Context){ .routes = &.{} };

        for (std.meta.declarations(Container)) |d| {
            if (@typeInfo(@TypeOf(@field(Container, d))) != .@"fn") continue;
            rp = rp.parse(Container, d);
        }

        break :blk rp.routes;
    };

    return routes;
}

/// Static, comptime-introspectable description of a route.
/// FIXME: This does not belong here.
pub const Meta = struct {
    /// The handler's full declaration name.
    raw: []const u8,
    /// The event type.
    event: []const u8,
    /// Raw form; may contain `{param}` placeholders.
    exchange: []const u8,
    /// Raw form; may contain `{param}` placeholders.
    routing_key: []const u8,
    /// The durable queue it consumes from. Every consumer that names it
    /// shares its messages: each goes to one of them. Null is a queue of the
    /// consumer's own, gone with its connection. May contain `{param}`
    /// placeholders; the queues of earlier values stay behind.
    queue: ?[]const u8 = null,
    /// The template of `queue`.
    Queue: type = shared.ComptimeTemplate(""),
    /// Incoming payload (consume/provide/unrouted/rejected/reply).
    PayloadIn: ?type = null,
    /// Outgoing payload (publish/reply).
    PayloadOut: ?type = null,
};

/// The template of a route's queue name (`expr`, if the route names one).
fn QueueTemplate(comptime Context: type, comptime expr: anytype) type {
    const q = expr orelse return shared.ComptimeTemplate("");
    if (q.params.len == 0) return shared.ComptimeTemplate(q.raw);
    return shared.DependantTemplate(Context, q.raw, q.fmt, q.params);
}

fn hasParams(comptime expr: anytype) bool {
    const q = expr orelse return false;
    return q.params.len != 0;
}

/// The message payload schema behind a handler's result type: strips an optional
/// and the `Message(T)` envelope (`{ schema, options }`); a bare schema passes through.
/// FIXME: This does not belong here.
fn MessagePayload(comptime T: type) type {
    const U = switch (@typeInfo(T)) {
        .optional => |o| o.child,
        else => T,
    };
    switch (@typeInfo(U)) {
        .@"struct" => {
            if (@hasField(U, "schema") and @hasField(U, "options")) {
                if (@FieldType(U, "options") == schema.ConfigurableMessageOptions) {
                    return @FieldType(U, "schema");
                }
            }
        },
        else => {},
    }
    return U;
}

/// FIXME: This does not belong here? maybe?
/// A generic instantiation of an AMQP route.
/// It's a distinct shape from any other route
/// whist inheriting the baseline Route contract.
pub fn RouteBase(
    comptime m: Method,
    comptime exchange_template: anytype,
    comptime routing_key_template: anytype,
    comptime HandlerFac: anytype,
    comptime parsed_id: []const u8,
    comptime ev_id: @EnumLiteral(),
    comptime route_meta: Meta,
) type {
    const ET = @TypeOf(exchange_template);
    const RT = @TypeOf(routing_key_template);
    return struct {
        pub const Handler = HandlerFac(@This());
        /// FIXME: This should be a capability?
        pub const event_id = ev_id;
        pub const method = m;
        pub var exchange = exchange_template;
        pub var routing_key = routing_key_template;
        /// FIXME: This should be a capability?
        pub const id = parsed_id;
        /// FIXME: This should be a capability
        pub const meta = route_meta;
        /// The queue its consumer binds, if `meta.queue` names one.
        pub var queue: route_meta.Queue = .{};

        pub const CallContext = Handler.CallContext;
        pub const Dependencies = Handler.Dependencies;
        pub const call = Handler.call;
        pub const name = Handler.name;

        pub fn swap(comptime NextHandler: anytype) type {
            return RouteBase(
                m,
                exchange_template,
                routing_key_template,
                NextHandler,
                parsed_id,
                event_id,
                route_meta,
            );
        }

        pub fn wrap(comptime NextHandlerFac: anytype) type {
            return RouteBase(
                m,
                exchange_template,
                routing_key_template,
                NextHandlerFac(HandlerFac).make, // NOTE: This is very gross but it gives us the flexibility we need.
                parsed_id,
                event_id,
                route_meta,
            );
        }

        pub fn requires(comptime ct: anytype) void {
            if (comptime !core.meta.hasKey(CapabilityType, ct)) {
                @compileError(
                    "Required capability '" ++ @tagName(ct) ++ "' is not supported by AMQP routes.",
                );
            }
        }

        pub fn satisfies(comptime ct: anytype) bool {
            return core.meta.hasKey(CapabilityType, ct);
        }

        pub fn mod(
            comptime capability: Capability(ET, RT),
        ) type {
            return switch (capability) {
                inline .method => |mt| RouteBase(
                    mt,
                    exchange_template,
                    routing_key_template,
                    HandlerFac,
                    parsed_id,
                    ev_id,
                    route_meta,
                ),
                inline .exchange => |ex| RouteBase(
                    m,
                    ex,
                    routing_key_template,
                    HandlerFac,
                    parsed_id,
                    ev_id,
                    route_meta,
                ),
                inline .routing_key => |rk| RouteBase(
                    m,
                    exchange_template,
                    rk,
                    HandlerFac,
                    parsed_id,
                    ev_id,
                    route_meta,
                ),
            };
        }

        pub fn query(comptime ct: anytype) @FieldType(
            Capability(ET, RT),
            @tagName(ct),
        ) {
            requires(ct);
            return switch (ct) {
                .method => m,
                .exchange => exchange_template,
                .routing_key => routing_key_template,
                else => unreachable,
            };
        }
    };
}

/// FIXME: This might need to move into it's own file maybe?
pub fn RouteParser(comptime Context: type) type {
    return struct {
        /// FIXME: There is probably a lot of opportunity for deduplication here.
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

        fn handlePublish(
            comptime ResultType: type,
            result: anytype,
            alloc: std.mem.Allocator,
            exchange: []const u8,
            route: []const u8,
            comptime norecord: bool,
            comptime pub_key: []const u8,
        ) !schema.SendMessage {
            const ActualResultType =
                switch (comptime @typeInfo(ResultType)) {
                    .optional => |o| o.child,
                    else => ResultType,
                };

            const actual_result =
                try @as(anyerror!ActualResultType, switch (comptime @typeInfo(ResultType)) {
                    .optional => result orelse error.Canceled,
                    else => result,
                });

            if (comptime @hasField(ActualResultType, "schema") and
                @hasField(ActualResultType, "options") and
                @FieldType(ActualResultType, "options") == schema.ConfigurableMessageOptions)
            {
                const opts: schema.ConfigurableMessageOptions = actual_result.options;
                const encoded = try codec.encodePayload(actual_result.schema, alloc, opts.encoding);
                return .{
                    .body = encoded.body,
                    .options = .{
                        .exchange = exchange,
                        .routing_key = route,
                        .reply_to = opts.reply_to,
                        .correlation_id = opts.correlation_id,
                        .expiration = opts.expiration,
                        .norecord = norecord,
                        .publisher_key = pub_key,
                        .content_type = encoded.content_type,
                    },
                };
            } else {
                const encoded = try codec.encodePayload(actual_result, alloc, null);
                return .{
                    .body = encoded.body,
                    .options = .{
                        .exchange = exchange,
                        .routing_key = route,
                        .norecord = norecord,
                        .publisher_key = pub_key,
                        .content_type = encoded.content_type,
                    },
                };
            }
        }

        fn withPublish(
            comptime self: @This(),
            comptime pubexpr: AmqpTemplate.PublishExpr,
            comptime f: anytype,
            comptime fnname: []const u8,
        ) @This() {
            const exch = pubexpr.exchange;
            const exch_is_dynamically_bound = exch.params.len != 0;
            const ExType = if (exch_is_dynamically_bound)
                shared.FreeTemplate(Context, exch.raw, exch.fmt, exch.params)
            else
                shared.ComptimeTemplate(exch.raw);
            const ex_value: ExType = .{};
            const parsed_routing_key = pubexpr.route;
            const route_is_dynamically_bound = parsed_routing_key.params.len != 0;
            const RtType = if (route_is_dynamically_bound)
                shared.FreeTemplate(
                    Context,
                    parsed_routing_key.raw,
                    parsed_routing_key.fmt,
                    parsed_routing_key.params,
                )
            else
                shared.ComptimeTemplate(parsed_routing_key.raw);
            const rt_value: RtType = .{};

            const fargs = metac.params(@TypeOf(f));
            const has_context = comptime fargs.len > 0 and blk: {
                const ti = @typeInfo(fargs[0].type.?);
                switch (ti) {
                    .@"struct" => |s| break :blk s.is_tuple,
                    else => break :blk false,
                }
            };

            const di_start_idx = if (has_context) 1 else 0;
            const __CallContext = if (has_context) fargs[0].type.? else struct {};

            const __Dependencies = comptime blk: {
                var deps: [fargs.len - di_start_idx]type = undefined;
                for (fargs[di_start_idx..fargs.len], 0..) |a, i| {
                    deps[i] = a.type orelse @compileError("Never use varargs again.");
                }
                break :blk deps;
            };

            const H = struct {
                pub fn make(comptime Base: type) type {
                    return struct {
                        pub const CallContext = __CallContext;
                        /// TODO: This is cute but I would really like to see it paired with a name or something that we can use to construct better error messages in the Graph Analyser
                        /// Right now we now *something* wanted these but which exact one? God only knows.
                        pub const Dependencies = __Dependencies ++ .{mem.ScopedAllocator} ++ if (exch_is_dynamically_bound or route_is_dynamically_bound) .{ *InternFmtCache, Context } else .{};

                        pub fn name(inj: *dep.DepCtx) ![]const u8 {
                            const allocator = (try inj.require(mem.TaggedAllocator)).allocator();
                            return allocator.print(
                                "ampq: {t} {s}/{s}",
                                .{
                                    Base.method,
                                    try Base.exchange.get(inj, allocator),
                                    try Base.routing_key.get(inj, allocator),
                                },
                            );
                        }

                        pub fn call(
                            inj: *dep.DepCtx,
                            context: CallContext,
                            evprop: EventPropertiesEx,
                        ) anyerror!schema.SendMessage {
                            // TODO: If any of the requested types for injection are
                            // EventProperties we should inject this instead of pushing it to the
                            // injector.
                            _ = evprop;
                            var args: std.meta.ArgsTuple(@TypeOf(f)) = undefined;
                            const ReturnType = klib.meta.Result(f);

                            inline for (0..di_start_idx) |i| {
                                args[i] = context;
                            }

                            inline for (di_start_idx..args.len) |i| {
                                args[i] = try inj.require(@TypeOf(args[i]));
                            }

                            const maybe_result = @call(.auto, f, args);

                            const result =
                                switch (comptime @typeInfo(klib.meta.Return(f))) {
                                    .error_union => try maybe_result,
                                    else => maybe_result,
                                };

                            switch (comptime @typeInfo(ReturnType)) {
                                .optional => {
                                    if (result == null) return error.Canceled;
                                },
                                else => {},
                            }

                            // FIXME: Ideally we don't need this
                            const arena = try inj.require(mem.ScopedAllocator);
                            const alloc = arena.value;
                            const template_alloc = try (try inj.require(mem.TaggedAllocator)).allocatorFor("template");
                            return handlePublish(
                                ReturnType,
                                result,
                                alloc,
                                try Base.exchange.get(inj, template_alloc),
                                try Base.routing_key.get(inj, template_alloc),
                                pubexpr.norecord,
                                pubexpr.event.raw,
                            );
                        }
                    };
                }
            };

            const RB = RouteBase(
                .publish,
                ex_value,
                rt_value,
                H.make,
                pubexpr.event.raw,
                .send,
                .{
                    .raw = fnname,
                    .event = pubexpr.event.raw,
                    .exchange = pubexpr.exchange.raw,
                    .routing_key = pubexpr.route.raw,
                    .PayloadOut = MessagePayload(klib.meta.Result(f)),
                },
            );

            return self.extend(RB);
        }

        fn withConsume(
            comptime self: @This(),
            comptime consexpr: AmqpTemplate.ConsumeExpr,
            comptime f: anytype,
            comptime fnname: []const u8,
        ) @This() {
            return self.withConsumer(.consume, consexpr, consexpr.event.raw, consexpr.route.raw, f, fnname);
        }

        /// A consumer of the grave that only gets the dead letters of its own
        /// mount's `expr.event` publishes: the binding key is their publisher
        /// key, which `BindOpts.own` matches. It has an id of its own, as the
        /// publish route has the event's name for one, and its meta has no
        /// routing key, as the message could have had any.
        fn withRejected(
            comptime self: @This(),
            comptime expr: AmqpTemplate.RejectedExpr,
            comptime f: anytype,
            comptime fnname: []const u8,
        ) @This() {
            return self.withConsumer(.rejected, .{
                .event = expr.event,
                .exchange = .{ .raw = Client.grave, .fmt = Client.grave, .params = &.{} },
                .route = .{ .raw = expr.event.raw, .fmt = expr.event.raw, .params = &.{} },
                .queue = null,
            }, expr.event.raw ++ ".rejected", "", f, fnname);
        }

        fn withConsumer(
            comptime self: @This(),
            comptime method: Method,
            comptime consexpr: AmqpTemplate.ConsumeExpr,
            comptime id: []const u8,
            comptime meta_routing_key: []const u8,
            comptime f: anytype,
            comptime fnname: []const u8,
        ) @This() {
            const exch = consexpr.exchange;
            const exch_is_dynamically_bound = exch.params.len != 0;
            const ExType = if (exch_is_dynamically_bound)
                shared.DependantTemplate(Context, exch.raw, exch.fmt, exch.params)
            else
                shared.ComptimeTemplate(exch.raw);
            const ex_value: ExType = .{};
            const parsed_routing_key = consexpr.route;
            const route_is_dynamically_bound = parsed_routing_key.params.len != 0;
            const RtType = if (route_is_dynamically_bound)
                shared.DependantTemplate(
                    Context,
                    parsed_routing_key.raw,
                    parsed_routing_key.fmt,
                    parsed_routing_key.params,
                )
            else
                shared.ComptimeTemplate(parsed_routing_key.raw);
            const rt_value: RtType = .{};

            const fargs = metac.params(@TypeOf(f));

            const __CallContext = fargs[0].type.?;

            const __Dependencies = comptime blk: {
                var deps: [fargs.len - 1]type = undefined;
                for (fargs[1..fargs.len], 0..) |a, i| {
                    deps[i] = a.type orelse @compileError("Never use varargs again.");
                }
                break :blk deps;
            };

            const H = struct {
                pub fn make(comptime Base: type) type {
                    return struct {
                        pub const CallContext = __CallContext;
                        pub const Dependencies = injected(&__Dependencies) ++ if (exch_is_dynamically_bound or route_is_dynamically_bound or hasParams(consexpr.queue)) .{ mem.TaggedAllocator, Context } else .{};

                        pub fn name(inj: *dep.DepCtx) ![]const u8 {
                            const allocator = (try inj.require(mem.TaggedAllocator)).allocator();
                            return allocator.print(
                                "ampq: {t} {s}/{s}",
                                .{
                                    Base.method,
                                    try Base.exchange.get(inj, allocator),
                                    try Base.routing_key.get(inj, allocator),
                                },
                            );
                        }

                        pub fn call(
                            inj: *dep.DepCtx,
                            context: CallContext,
                            evprop: EventPropertiesEx,
                            delivery: Delivery,
                        ) anyerror!void {
                            // TODO: If any of the requested types for injection are
                            // EventProperties we should inject this instead of pushing it to the
                            // injector.
                            _ = evprop;
                            var args: std.meta.ArgsTuple(@TypeOf(f)) = undefined;
                            if (comptime metac.fields(@TypeOf(args)).len == 0) {
                                @compileError("Consumer routes need at least one parameter for the incoming message");
                            }

                            if (comptime !@hasField(@TypeOf(args[0]), "schema_name") or
                                !@hasField(@TypeOf(args[0]), "schema_version"))
                            {
                                @compileError("The first parameter of a consumer route has to be a schema.");
                            }

                            args[0] = context;

                            inline for (1..args.len) |i| {
                                args[i] = if (comptime @TypeOf(args[i]) == Delivery) delivery else try inj.require(@TypeOf(args[i]));
                            }

                            if (comptime klib.meta.canBeError(f)) {
                                try @call(.auto, f, args);
                            } else {
                                @call(.auto, f, args);
                            }
                        }
                    };
                }
            };

            const RB = RouteBase(
                method,
                ex_value,
                rt_value,
                H.make,
                id,
                .recv,
                .{
                    .raw = fnname,
                    .event = consexpr.event.raw,
                    .exchange = consexpr.exchange.raw,
                    .routing_key = meta_routing_key,
                    .queue = if (consexpr.queue) |q| q.raw else null,
                    .Queue = QueueTemplate(Context, consexpr.queue),
                    .PayloadIn = __CallContext,
                },
            );

            return self.extend(RB);
        }

        fn withUnrouted(
            comptime self: @This(),
            comptime expr: AmqpTemplate.UnroutedExpr,
            comptime f: anytype,
            comptime fnname: []const u8,
        ) @This() {
            const fargs = metac.params(@TypeOf(f));

            const __CallContext = fargs[0].type.?;

            const __Dependencies = comptime blk: {
                var deps: [fargs.len - 1]type = undefined;
                for (fargs[1..fargs.len], 0..) |a, i| {
                    deps[i] = a.type orelse @compileError("Never use varargs again.");
                }
                break :blk deps;
            };

            const H = struct {
                pub fn make(comptime Base: type) type {
                    return struct {
                        pub const CallContext = __CallContext;
                        pub const Dependencies = __Dependencies;

                        pub fn name(inj: *dep.DepCtx) ![]const u8 {
                            const allocator = (try inj.require(mem.TaggedAllocator)).allocator();
                            return allocator.print(
                                "ampq: {t} depends on {s},{s}",
                                .{
                                    Base.method,
                                    try Base.exchange.get(inj, allocator),
                                    try Base.routing_key.get(inj, allocator),
                                },
                            );
                        }

                        pub fn call(
                            inj: *dep.DepCtx,
                            context: CallContext,
                            evprop: EventPropertiesEx,
                        ) anyerror!void {
                            // TODO: If any of the requested types for injection are
                            // EventProperties we should inject this instead of pushing it to the
                            // injector.
                            _ = evprop;
                            var args: std.meta.ArgsTuple(@TypeOf(f)) = undefined;
                            if (comptime metac.fields(@TypeOf(args)).len == 0) {
                                @compileError("Unrouted routes need at least one parameter for the unrouted message");
                            }

                            if (comptime !@hasField(@TypeOf(args[0]), "schema_name") or
                                !@hasField(@TypeOf(args[0]), "schema_version"))
                            {
                                @compileError("The first parameter of an unrouted route has to be a schema.");
                            }

                            args[0] = context;

                            inline for (1..args.len) |i| {
                                args[i] = try inj.require(@TypeOf(args[i]));
                            }

                            if (comptime klib.meta.canBeError(f)) {
                                try @call(.auto, f, args);
                            } else {
                                @call(.auto, f, args);
                            }
                        }
                    };
                }
            };

            const RB = RouteBase(
                .unrouted,
                shared.LinkedTemplate(expr.event.raw){},
                shared.LinkedTemplate(expr.event.raw){},
                H.make,
                expr.event.raw,
                .unrouted,
                .{
                    .raw = fnname,
                    .event = expr.event.raw,
                    .exchange = "",
                    .routing_key = "",
                    .PayloadIn = __CallContext,
                },
            );

            return self.extend(RB);
        }

        fn withProvide(
            comptime self: @This(),
            comptime consexpr: AmqpTemplate.ProvideExpr,
            comptime f: anytype,
            comptime fnname: []const u8,
        ) @This() {
            const exch = consexpr.exchange;
            const exch_is_dynamically_bound = exch.params.len != 0;
            const ExType = if (exch_is_dynamically_bound)
                shared.DependantTemplate(Context, exch.raw, exch.fmt, exch.params)
            else
                shared.ComptimeTemplate(exch.raw);
            const ex_value: ExType = .{};
            const parsed_routing_key = consexpr.route;
            const route_is_dynamically_bound = parsed_routing_key.params.len != 0;
            const RtType = if (route_is_dynamically_bound)
                shared.DependantTemplate(
                    Context,
                    parsed_routing_key.raw,
                    parsed_routing_key.fmt,
                    parsed_routing_key.params,
                )
            else
                shared.ComptimeTemplate(parsed_routing_key.raw);
            const rt_value: RtType = .{};

            const fargs = metac.params(@TypeOf(f));

            const __CallContext = fargs[0].type.?;

            const __Dependencies = comptime blk: {
                var deps: [fargs.len - 1]type = undefined;
                for (fargs[1..fargs.len], 0..) |a, i| {
                    deps[i] = a.type orelse @compileError("Never use varargs again.");
                }
                break :blk deps;
            };

            const H = struct {
                pub fn make(comptime Base: type) type {
                    return struct {
                        pub const CallContext = __CallContext;
                        pub const Invariant = klib.meta.Result(f);
                        pub const Dependencies = injected(&__Dependencies) ++ .{cache.Cache(Provided(CallContext))} ++ if (exch_is_dynamically_bound or route_is_dynamically_bound or hasParams(consexpr.queue)) .{ mem.TaggedAllocator, Context } else .{};

                        pub fn name(inj: *dep.DepCtx) ![]const u8 {
                            const allocator = (try inj.require(mem.TaggedAllocator)).allocator();
                            return allocator.print(
                                "ampq: {t} {s}/{s}",
                                .{
                                    Base.method,
                                    try Base.exchange.get(inj, allocator),
                                    try Base.routing_key.get(inj, allocator),
                                },
                            );
                        }

                        pub fn call(
                            inj: *dep.DepCtx,
                            context: CallContext,
                            evprop: EventPropertiesEx,
                            delivery: Delivery,
                        ) anyerror!void {
                            // TODO: If any of the requested types for injection are
                            // EventProperties we should inject this instead of pushing it to the
                            // injector.
                            _ = evprop;
                            var args: std.meta.ArgsTuple(@TypeOf(f)) = undefined;
                            if (comptime metac.fields(@TypeOf(args)).len == 0) {
                                @compileError("Provider routes need at least one parameter for the incoming message");
                            }

                            if (comptime !@hasField(@TypeOf(args[0]), "schema_name") or
                                !@hasField(@TypeOf(args[0]), "schema_version"))
                            {
                                @compileError("The first parameter of a provider route has to be a schema.");
                            }

                            const cch = try inj.require(cache.Cache(Provided(CallContext)));
                            const palloc = try inj.require(*mem.PoolAllocator);

                            args[0] = context;

                            inline for (1..args.len) |i| {
                                args[i] = if (comptime @TypeOf(args[i]) == Delivery) delivery else try inj.require(@TypeOf(args[i]));
                            }

                            const inv = if (comptime klib.meta.canBeError(f))
                                try @call(.auto, f, args)
                            else
                                @call(.auto, f, args);

                            // FIXME: There has to be a better way
                            var buf: [4096]u8 = undefined;
                            var fba = std.heap.FixedBufferAllocator.init(&buf);
                            var wr = std.Io.Writer.Allocating.init(fba.allocator());
                            try std.zon.stringify.serialize(context, .{}, &wr.writer);

                            const tiny_allocator = if (cch.get(inv)) |old|
                                try palloc.recycle(old.allocator)
                            else |_|
                                try palloc.suballocator();
                            if (core.event.currentOperation(inj)) |operation|
                                try palloc.identify(tiny_allocator, operation);

                            var zon_diag: std.zon.parse.Diagnostics = undefined;
                            const copy = try std.zon.parse.fromSlice(CallContext, .{
                                .gpa = tiny_allocator,
                                .arena = tiny_allocator,
                                .source = try wr.toOwnedSliceSentinel(0),
                                .diagnostics = &zon_diag,
                            });

                            _ = try cch.push(.init(copy, tiny_allocator), inv);
                        }
                    };
                }
            };

            const RB = RouteBase(
                .provide,
                ex_value,
                rt_value,
                H.make,
                consexpr.event.raw,
                .recv,
                .{
                    .raw = fnname,
                    .event = consexpr.event.raw,
                    .exchange = consexpr.exchange.raw,
                    .routing_key = consexpr.route.raw,
                    .queue = if (consexpr.queue) |q| q.raw else null,
                    .Queue = QueueTemplate(Context, consexpr.queue),
                    .PayloadIn = __CallContext,
                },
            );

            return self.extend(RB);
        }

        fn withReply(
            comptime self: @This(),
            comptime consexpr: AmqpTemplate.ReplyExpr,
            comptime f: anytype,
            comptime fnname: []const u8,
        ) @This() {
            const exch = consexpr.exchange;
            const exch_is_dynamically_bound = exch.params.len != 0;
            const ExType = if (exch_is_dynamically_bound)
                shared.DependantTemplate(Context, exch.raw, exch.fmt, exch.params)
            else
                shared.ComptimeTemplate(exch.raw);
            const ex_value: ExType = .{};
            const parsed_routing_key = consexpr.route;
            const route_is_dynamically_bound = parsed_routing_key.params.len != 0;
            const RtType = if (route_is_dynamically_bound)
                shared.DependantTemplate(
                    Context,
                    parsed_routing_key.raw,
                    parsed_routing_key.fmt,
                    parsed_routing_key.params,
                )
            else
                shared.ComptimeTemplate(parsed_routing_key.raw);
            const rt_value: RtType = .{};

            const fargs = metac.params(@TypeOf(f));

            const __CallContext = fargs[0].type.?;

            const __Dependencies = comptime blk: {
                var deps: [fargs.len - 1]type = undefined;
                for (fargs[1..fargs.len], 0..) |a, i| {
                    deps[i] = a.type orelse @compileError("Never use varargs again.");
                }
                break :blk deps;
            };

            const H = struct {
                pub fn make(comptime Base: type) type {
                    return struct {
                        pub const CallContext = __CallContext;
                        pub const Dependencies = injected(&__Dependencies) ++ if (exch_is_dynamically_bound or route_is_dynamically_bound or hasParams(consexpr.queue)) .{ mem.TaggedAllocator, Context } else .{};

                        pub fn name(inj: *dep.DepCtx) ![]const u8 {
                            const allocator = (try inj.require(mem.TaggedAllocator)).allocator();
                            return allocator.print(
                                "ampq: {t} {s}/{s}",
                                .{
                                    Base.method,
                                    try Base.exchange.get(inj, allocator),
                                    try Base.routing_key.get(inj, allocator),
                                },
                            );
                        }

                        pub fn call(
                            inj: *dep.DepCtx,
                            context: CallContext,
                            evprop: EventPropertiesEx,
                            delivery: Delivery,
                        ) anyerror!schema.SendMessage {
                            // TODO: If any of the requested types for injection are
                            // EventProperties we should inject this instead of pushing it to the
                            // injector.
                            _ = evprop;
                            var args: std.meta.ArgsTuple(@TypeOf(f)) = undefined;
                            const ReturnType = klib.meta.Result(f);
                            if (comptime metac.fields(@TypeOf(args)).len == 0) {
                                @compileError("Reply routes need at least one parameter for the incoming message");
                            }

                            if (comptime !@hasField(@TypeOf(args[0]), "schema_name") or
                                !@hasField(@TypeOf(args[0]), "schema_version"))
                            {
                                @compileError("The first parameter of a reply route has to be a schema.");
                            }

                            args[0] = context;

                            inline for (1..args.len) |i| {
                                args[i] = if (comptime @TypeOf(args[i]) == Delivery) delivery else try inj.require(@TypeOf(args[i]));
                            }

                            const maybe_result = @call(.auto, f, args);

                            const result =
                                switch (comptime @typeInfo(klib.meta.Return(f))) {
                                    .error_union => try maybe_result,
                                    else => maybe_result,
                                };

                            // FIXME: Ideally we don't need this
                            const arena = try inj.require(mem.ScopedAllocator);
                            const alloc = arena.value;
                            const template_alloc = try (try inj.require(mem.TaggedAllocator)).allocatorFor("template");
                            return handlePublish(
                                ReturnType,
                                result,
                                alloc,
                                try Base.exchange.get(inj, template_alloc),
                                "__placeholder__",
                                false,
                                consexpr.event.raw,
                            );
                        }
                    };
                }
            };

            const RB = RouteBase(
                .reply,
                ex_value,
                rt_value,
                H.make,
                consexpr.event.raw,
                .recv,
                .{
                    .raw = fnname,
                    .event = consexpr.event.raw,
                    .exchange = consexpr.exchange.raw,
                    .routing_key = consexpr.route.raw,
                    .queue = if (consexpr.queue) |q| q.raw else null,
                    .Queue = QueueTemplate(Context, consexpr.queue),
                    .PayloadIn = __CallContext,
                    .PayloadOut = MessagePayload(klib.meta.Result(f)),
                },
            );

            return self.extend(RB);
        }

        pub fn parse(
            comptime self: @This(),
            comptime Container: type,
            comptime fnname: []const u8,
        ) @This() {
            return self.parseAs(fnname, @field(Container, fnname));
        }

        pub fn parseAs(
            comptime self: @This(),
            comptime template: []const u8,
            comptime f: anytype,
        ) @This() {
            comptime {
                // FIXME: This should depend on the amount of types we are parsing maybe?
                // Or should this be hoisted one layer up?
                @setEvalBranchQuota(100000);
                if (@typeInfo(@TypeOf(f)) != .@"fn") {
                    @compileError("parseAs expects a function handler for route '" ++ template ++ "'");
                }
                var tmpl = AmqpTemplate.Template(Context).init(template);
                const expression = tmpl.parseTokens();

                switch (expression.method) {
                    .provide => {
                        return self.withProvide(expression, f, template);
                    },
                    .publish => {
                        return self.withPublish(expression, f, template);
                    },
                    .consume => {
                        return self.withConsume(expression, f, template);
                    },
                    .reply => {
                        return self.withReply(expression, f, template);
                    },
                    .rejected => {
                        return self.withRejected(expression, f, template);
                    },
                    .unrouted => {
                        return self.withUnrouted(expression, f, template);
                    },
                }
            }
        }
    };
}

/// A shim for the amqp scheduler over a specific set of routes.
/// Can be used by libraries to access the scheduler since the final type
/// is not known until the end-user's application is contructed.
/// FIXME: This does not belong here.
pub fn AmqpSchedulerShim(comptime Routes: []const type) type {
    const PubRoutes = FilterRoutes(Routes, .publish);
    const ShimPD = shared.UniteCallContext(PubRoutes);

    return struct {
        pub const PublishData = ShimPD;
        pub const PublishExtra = struct { inj: ?*dep.DepCtx = null };

        _publishFn: *const fn (*anyopaque, ShimPD, PublishExtra) anyerror!void,
        _ctx: *anyopaque,

        pub fn publish(self: @This(), data: ShimPD, extra: PublishExtra) !void {
            return self._publishFn(self._ctx, data, extra);
        }
    };
}

/// Bind a real scheduler to a shim
/// FIXME: This does not belong here.
pub fn SchedulerBridge(comptime Shim: type, comptime RealScheduler: type) type {
    // Extract the real PublishData type from the Scheduler's publish method signature.
    const RealPublishData = metac.params(@TypeOf(RealScheduler.publish))[1].type.?;

    return struct {
        real: RealScheduler,

        fn publishImpl(ctx: *anyopaque, data: Shim.PublishData, extra: Shim.PublishExtra) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (data) {
                inline else => |val, tag| {
                    try self.real.publish(
                        @unionInit(RealPublishData, @tagName(tag), val),
                        .{ .inj = extra.inj },
                    );
                },
            }
        }

        pub fn toShim(self: *@This()) Shim {
            return .{ ._publishFn = &publishImpl, ._ctx = @ptrCast(self) };
        }
    };
}

/// Register a shim scheduler with DI.
/// FIXME: This does not belong here.
pub fn BridgeShimCtx(comptime Shim: type, comptime RealScheduler: type) type {
    const BridgeType = SchedulerBridge(Shim, RealScheduler);
    return struct {
        bridge: ?BridgeType = null,

        pub fn shimSchedulerFac(self: *@This(), real_sched: RealScheduler) Shim {
            if (self.bridge == null) {
                self.bridge = .{ .real = real_sched };
            }
            return self.bridge.?.toShim();
        }
    };
}

comptime {
    const Drv = Driver
        .new(.amqp)
        .config("null")
        .listen(false)
        .jobs(0)
        .routes(&.{})
        .build();

    core.driver.AssertDriver(Drv, .amqp);
}

// Ref all decls
comptime {
    const Context = struct { client_id: []const u8 = "" };

    const Schema = struct {
        schema_version: u32 = 1,
        schema_name: []const u8 = "ref",
        value: u64,
    };

    const Rs = struct {
        pub fn @"publish:refpub amq.direct/refkey"(ctx: struct { i64 }) Schema {
            return .{ .value = @intCast(ctx.@"0") };
        }
        pub fn @"consume:refcons amq.direct/refkey"(msg: Schema, _: Delivery) void {
            _ = msg;
        }
        pub fn @"reply:refrep amq.direct/refkey"(msg: Schema, _: Delivery) Schema {
            return msg;
        }
        pub fn @"provide:refprov amq.direct/refkey"(msg: Schema, _: Delivery) u64 {
            return msg.value;
        }
        pub fn @"unrouted:refother"(msg: Schema) void {
            _ = msg;
        }
        pub fn @"rejected:refpub"(msg: Schema, _: Delivery) void {
            _ = msg;
        }
    };

    const Rts = From(Rs, Context);

    // Force analysis of the (otherwise lazy) route call bodies.
    for (Rts) |R| {
        _ = &R.call;
        // A delivery isn't something the injector has.
        for (R.Dependencies) |D| if (D == Delivery) @compileError("BUG: Delivery is a dependency");
    }

    // Driver + registry plumbing.
    const Drv = Driver
        .new(.amqp)
        .config("null")
        .listen(false)
        .jobs(0)
        .routes(Rts)
        .build();

    const Ds = core.driver.Drivers.new().client(.{ .name = "test" }).registerHandler(Drv);

    const ET = Ds.EventList();
    const EV = Ds.EventValues();
    const E = Event(ET, EV);
    _ = E;

    _ = Ds.Handlers(ET, EV)[0];
    const Sch = Ds.SchedulerMap();
    const RealSched = Sch(.amqp);

    // Force the amqp-specific (otherwise lazy) handler decls, incl. the provider machinery.
    const AmqpH = Drv(100);
    _ = AmqpH.PubRoutes;
    _ = AmqpH.ConsRoutes;
    _ = AmqpH.UnroutedRoutes;
    _ = AmqpH.ProviderRoutes;
    _ = AmqpH.Provides;
    _ = AmqpH.DependencyContext;

    // Owned payloads and runtime-addressed publishes. `publishRaw` takes a
    // comptime parameter, so it is instantiated by its tests instead.
    _ = &RealSched.publishOwned;
    _ = AmqpH.RawRoute;
    _ = AmqpH.RawData;
    _ = AmqpH.OwnedPublishData;
    _ = AmqpH.EventType.raw;
    _ = AmqpH.EventType.send_owned;
    _ = @field(AmqpH.RouteKeys, "raw");

    // Helper generics.
    _ = FilterRoutes(Rts, .publish);
    const P = Provided(u8);
    _ = &P.init;
    _ = &P.deinit;

    // Scheduler shim/bridge.
    const Shim = AmqpSchedulerShim(Rts);
    _ = &Shim.publish;
    const Bridge = SchedulerBridge(Shim, RealSched);
    _ = &Bridge.publishImpl;
    _ = &Bridge.toShim;
    const BSC = BridgeShimCtx(Shim, RealSched);
    _ = &BSC.shimSchedulerFac;

    const R1 = Rts[0];
    R1.requires(.method);
    R1.requires(.exchange);
    R1.requires(.routing_key);
    if (R1.satisfies(.nothing)) @compileError("BUG: Incorrect constraint return");

    _ = R1.mod(.{ .method = .reply });
    _ = R1.query(.method);
    _ = R1.meta;
}

test "parseAs builds routes from comptimePrint-computed templates" {
    const Context = struct {
        client: struct { id: []const u8 } = .{ .id = "" },
        shard: u8 = 0,
    };

    const Schema = struct {
        schema_version: u32 = 1,
        schema_name: []const u8 = "spike",
        value: u64,
    };

    const Kind = struct {
        pub const name = "file";
    };

    const H = struct {
        fn query(msg: Schema) Schema {
            return msg;
        }
        fn announce(ctx: struct { i64 }) Schema {
            return .{ .value = @intCast(ctx.@"0") };
        }
        fn consumeShard(msg: Schema) void {
            _ = msg;
        }
        fn provideKind(msg: Schema) u64 {
            return msg.value;
        }
        fn unroutedKind(msg: Schema) void {
            _ = msg;
        }
    };

    const reply_tmpl = comptime std.fmt.comptimePrint(
        "reply:{s}-query amq.topic/media.{s}.query.file.v1/{{client.id}}",
        .{ Kind.name, Kind.name },
    );
    const publish_tmpl = comptime std.fmt.comptimePrint(
        "publish:{s}-announce amq.direct/media.{s}.announce",
        .{ Kind.name, Kind.name },
    );
    const consume_tmpl = comptime std.fmt.comptimePrint(
        "consume:{s}-shard amq.topic/media.{s}.shard.{{shard}}",
        .{ Kind.name, Kind.name },
    );
    const provide_tmpl = comptime std.fmt.comptimePrint(
        "provide:{s}-provide amq.direct/media.{s}.provide",
        .{ Kind.name, Kind.name },
    );
    const unrouted_tmpl = comptime std.fmt.comptimePrint("unrouted:{s}-announce", .{Kind.name});

    const Rts = comptime blk: {
        var rp = RouteParser(Context){ .routes = &.{} };
        rp = rp.parseAs(reply_tmpl, H.query);
        rp = rp.parseAs(publish_tmpl, H.announce);
        rp = rp.parseAs(consume_tmpl, H.consumeShard);
        rp = rp.parseAs(provide_tmpl, H.provideKind);
        rp = rp.parseAs(unrouted_tmpl, H.unroutedKind);
        break :blk rp.routes;
    };

    try std.testing.expectEqual(5, Rts.len);

    comptime {
        for (Rts) |R| {
            _ = &R.call;
        }
    }

    const Reply = Rts[0];
    const Publish = Rts[1];
    const Consume = Rts[2];

    try std.testing.expectEqual(.reply, Reply.method);
    try std.testing.expectEqualStrings("file-query", Reply.id);
    try std.testing.expectEqualStrings("reply:file-query amq.topic/media.file.query.file.v1/{client.id}", Reply.meta.raw);
    try std.testing.expectEqualStrings("file-query", Reply.meta.event);
    try std.testing.expectEqualStrings("amq.topic", Reply.meta.exchange);
    try std.testing.expectEqualStrings("media.file.query.file.v1", Reply.meta.routing_key);
    try std.testing.expectEqualStrings("{client.id}", Reply.meta.queue.?);
    try std.testing.expectEqual(Schema, Reply.meta.PayloadIn.?);
    try std.testing.expectEqual(Schema, Reply.meta.PayloadOut.?);

    try std.testing.expectEqual(.publish, Publish.method);
    try std.testing.expectEqualStrings("file-announce", Publish.id);
    try std.testing.expectEqualStrings(publish_tmpl, Publish.meta.raw);
    try std.testing.expectEqualStrings("media.file.announce", Publish.meta.routing_key);

    try std.testing.expectEqual(.consume, Consume.method);
    try std.testing.expectEqualStrings("media.file.shard.{shard}", Consume.meta.routing_key);
    try std.testing.expectEqual(.dependant, @TypeOf(Consume.routing_key).TemplateType);
    try std.testing.expectEqual(.constant, @TypeOf(Consume.exchange).TemplateType);
    const consume_needs_context = comptime blk: {
        for (Consume.Dependencies) |D| {
            if (D == Context) break :blk true;
        }
        break :blk false;
    };
    try std.testing.expect(consume_needs_context);

    const publish_needs_context = comptime blk: {
        for (Publish.Dependencies) |D| {
            if (D == Context) break :blk true;
        }
        break :blk false;
    };
    try std.testing.expect(!publish_needs_context);

    const Decl = struct {
        pub fn @"publish:file-announce amq.direct/media.file.announce"(ctx: struct { i64 }) Schema {
            return .{ .value = @intCast(ctx.@"0") };
        }
    };
    const FromRts = comptime From(Decl, Context);
    try std.testing.expectEqualStrings(FromRts[0].id, Publish.id);
    try std.testing.expectEqualStrings(FromRts[0].meta.raw, Publish.meta.raw);
    try std.testing.expectEqualStrings(FromRts[0].meta.routing_key, Publish.meta.routing_key);

    comptime {
        const Drv = Driver
            .new(.amqp)
            .config("null")
            .listen(false)
            .jobs(0)
            .routes(Rts)
            .build();

        const Ds = core.driver.Drivers.new().client(.{ .name = "test" }).registerHandler(Drv);

        const ET = Ds.EventList();
        const EV = Ds.EventValues();
        _ = Event(ET, EV);
        _ = Ds.Handlers(ET, EV)[0];
        _ = Ds.SchedulerMap()(.amqp);

        const AmqpH = Drv(100);
        _ = AmqpH.PubRoutes;
        _ = AmqpH.ConsRoutes;
        _ = AmqpH.UnroutedRoutes;
        _ = AmqpH.ProviderRoutes;
        _ = AmqpH.Provides;
        _ = AmqpH.DependencyContext;

        const Keys = AmqpH.RouteKeys;
        _ = @field(Keys, "file-query");
        _ = @field(Keys, "file-announce");
        _ = @field(Keys, "file-shard");
        _ = @field(Keys, "file-provide");
        _ = @field(Keys, "raw");
        _ = AmqpH.RawData;
        _ = AmqpH.OwnedPublishData;
        _ = AmqpH.EventType.raw;
        _ = AmqpH.EventType.send_owned;
    }
}

/// Fixture for the owned-payload scheduler tests: one publish route whose
/// call context carries slices, a real event queue, and a dummy injector that
/// exposes exactly what `publishRaw`/`publishOwned` require.
const owned_fixture = struct {
    const Context = struct { client_id: []const u8 = "" };

    const Schema = struct {
        schema_version: u32 = 1,
        schema_name: []const u8 = "owned",
        value: u64,
    };

    const Rs = struct {
        pub fn @"publish:owned-pub amq.direct/owned"(ctx: struct { i64, []const u8, ?[]const u8 }) Schema {
            return .{ .value = @intCast(ctx.@"0") };
        }

        pub fn @"consume:delivery amq.direct/owned"(msg: Schema, _: std.Io, delivery: Delivery) !void {
            if (msg.value == 1) return error.HandlerFailed;
            if (msg.value == 5) return error.Requeue;
            if (delivery.redelivered) return error.SeenBefore;
        }

        pub fn @"unrouted:owned-pub"(msg: Schema) !void {
            if (msg.value == 3) return error.ReturnHandled;
        }
    };

    const Rts = From(Rs, Context);
    const Drv = Driver
        .new(.amqp)
        .config("null")
        .listen(false)
        .jobs(0)
        .routes(Rts)
        .build();
    const Ds = core.driver.Drivers.new().client(.{ .name = "test" }).registerHandler(Drv);
    const ET = Ds.EventList();
    const EV = Ds.EventValues();
    const E = Event(ET, EV);
    /// Index 0 is the always-seeded internal driver.
    const H = Ds.Handlers(ET, EV)[1];
    const Queue = MPMCQueue(E);

    const noop = E{ .event_type = .noop, .event_data = .{ .internal = .{ .noop = .{} } } };

    const Injector = struct {
        props: EventProperties = .{},
        persistent: PersistentAllocator = undefined,
        io_ctx: core.IoCtx = .{ .io = std.testing.io },
        tagged: mem.TaggedAllocator = undefined,
        binders: [4]dep.StaticBinder = undefined,
        cache: dep.Cache = .{},
        ctx: dep.DepCtx = undefined,

        /// In place: the binders point back into `self`.
        fn init(self: *@This()) !void {
            // A set id: the schedulers log an error on an unset one, and
            // the test runner counts logged errors as failures.
            self.props = .{ .correlation_id = core.event.CorrelationID.newRoot(std.testing.io, 1, 2) };
            self.persistent = PersistentAllocator.init(std.testing.io, std.testing.allocator);
            self.tagged = try self.persistent.suballocator("test:route");
            self.binders = .{
                .{ .ptr = @ptrCast(&self.props), .tag = "all" },
                .{ .ptr = @ptrCast(&self.persistent), .tag = "all" },
                .{ .ptr = @ptrCast(&self.io_ctx), .tag = "all" },
                .{ .ptr = @ptrCast(&self.tagged), .tag = "all" },
            };
            try self.cache.put(std.testing.allocator, klib.meta.typeId(EventProperties), .{ .static_ctx = 0 });
            try self.cache.put(std.testing.allocator, klib.meta.typeId(*EventProperties), .{ .static_ctx = 0 });
            try self.cache.put(std.testing.allocator, klib.meta.typeId(*PersistentAllocator), .{ .static_ctx = 1 });
            try self.cache.put(std.testing.allocator, klib.meta.typeId(std.Io), .{ .static = .{ .ctx = 2, .offset = @offsetOf(core.IoCtx, "io"), .isPtr = false } });
            try self.cache.put(std.testing.allocator, klib.meta.typeId(mem.TaggedAllocator), .{ .static = .{ .ctx = 3, .offset = 0, .isPtr = false } });
            self.ctx = .{ .cache = self.cache, .static = &self.binders, .value = &.{} };
        }

        fn deinit(self: *@This()) void {
            self.cache.deinit(std.testing.allocator);
            self.persistent.deinit();
        }
    };
};

test "a mount that only publishes compiles the dispatch of all its events" {
    const Drv = comptime Driver
        .new(.amqp)
        .config("null")
        .listen(false)
        .jobs(0)
        .routes(From(struct {
            pub fn @"publish:only amq.direct/only"(ctx: struct { u64 }) struct { n: u64 } {
                return .{ .n = ctx.@"0" };
            }
        }, struct {}))
        .build();
    const Ds = comptime core.driver.Drivers.new().client(.{ .name = "test" }).registerHandler(Drv);
    const ET = Ds.EventList();
    const EV = Ds.EventValues();
    const H = Ds.Handlers(ET, EV)[1];
    inline for (comptime std.enums.values(ET)) |tag| {
        if (comptime !H.accepts(tag)) continue;
        // As the server does with each event of a mount.
        _ = &struct {
            fn dispatch(h: *H, event: Event(ET, EV), inj: *dep.DepCtx) anyerror!void {
                return h.handle(tag, event, inj);
            }
        }.dispatch;
    }
}

test "RawData.write records the names and body length but never the body" {
    const RawData = owned_fixture.Drv(100).RawData;
    const data = RawData{
        .exchange = "amq.direct",
        .routing_key = "key\"quoted",
        .body = "SECRET",
        .publisher_key = "pushway",
        .norecord = false,
        .encoding = .json,
        .owner = std.testing.allocator,
    };

    var buf: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try data.write(&w);
    const out = w.buffered();

    try std.testing.expect(std.mem.find(u8, out, "SECRET") == null);
    try std.testing.expect(std.mem.find(u8, out, ".type=.AmqpRaw") != null);
    try std.testing.expect(std.mem.find(u8, out, ".exchange=\"amq.direct\"") != null);
    try std.testing.expect(std.mem.find(u8, out, ".routing_key=\"key\\\"quoted\"") != null);
    try std.testing.expect(std.mem.find(u8, out, ".publisher_key=\"pushway\"") != null);
    try std.testing.expect(std.mem.find(u8, out, ".body_len=6") != null);
}

test "publishRaw rejects over-long names before touching the queue" {
    const F = owned_fixture;
    var inj: F.Injector = .{};
    try inj.init();
    defer inj.deinit();

    var buf: [1]F.E = undefined;
    var occ: [1]F.Queue.Occupancy = undefined;
    var queue = F.Queue.init(&buf, &occ);
    var h = F.H.init(std.testing.io);
    h.bind(&queue);
    const sched = F.H.Scheduler{ .parent = &h };

    const long: [256]u8 = @splat('x');
    try std.testing.expectError(error.NameTooLong, sched.publishRaw(
        .{ .exchange = &long, .routing_key = "k", .body = "b" },
        "pushway",
        .{ .inj = &inj.ctx },
    ));
    try std.testing.expectError(error.NameTooLong, sched.publishRaw(
        .{ .exchange = "amq.direct", .routing_key = &long, .body = "b" },
        "pushway",
        .{ .inj = &inj.ctx },
    ));
    try std.testing.expect(queue.tryPop(std.testing.io, 0) == null);
}

test "publishRaw reports a full queue and releases its copies" {
    const F = owned_fixture;
    var inj: F.Injector = .{};
    try inj.init();
    defer inj.deinit();

    var buf: [1]F.E = undefined;
    var occ: [1]F.Queue.Occupancy = undefined;
    var queue = F.Queue.init(&buf, &occ);
    _ = try queue.push(std.testing.io, F.noop);
    var h = F.H.init(std.testing.io);
    h.bind(&queue);
    const sched = F.H.Scheduler{ .parent = &h };

    // std.testing.allocator reports the leak if the copies are not freed.
    try std.testing.expectError(error.QueueFull, sched.publishRaw(
        .{ .exchange = "amq.direct", .routing_key = "k", .body = "payload" },
        "pushway",
        .{ .inj = &inj.ctx },
    ));
}

test "publishRaw copies at enqueue and release frees the copies" {
    const F = owned_fixture;
    var inj: F.Injector = .{};
    try inj.init();
    defer inj.deinit();

    var buf: [2]F.E = undefined;
    var occ: [2]F.Queue.Occupancy = undefined;
    var queue = F.Queue.init(&buf, &occ);
    var h = F.H.init(std.testing.io);
    h.bind(&queue);
    const sched = F.H.Scheduler{ .parent = &h };

    var exchange = "amq.direct".*;
    var routing_key = "some.key".*;
    var body = "{\"hello\":1}".*;
    try sched.publishRaw(
        .{ .exchange = &exchange, .routing_key = &routing_key, .body = &body, .norecord = true, .encoding = .zpack },
        "pushway",
        .{ .inj = &inj.ctx },
    );

    const ev = try queue.pop(std.testing.io);
    try std.testing.expectEqual(F.ET.amqp_raw, ev.event_type);
    try std.testing.expect(ev.properties.correlation_id.sameTrace(inj.props.correlation_id));
    const raw = ev.event_data.amqp.raw;
    defer raw.release();

    try std.testing.expect(raw.exchange.ptr != &exchange);
    try std.testing.expect(raw.routing_key.ptr != &routing_key);
    try std.testing.expect(raw.body.ptr != &body);

    @memset(&exchange, '#');
    @memset(&routing_key, '#');
    @memset(&body, '#');

    try std.testing.expectEqualStrings("amq.direct", raw.exchange);
    try std.testing.expectEqualStrings("some.key", raw.routing_key);
    try std.testing.expectEqualStrings("{\"hello\":1}", raw.body);
    try std.testing.expectEqualStrings("pushway", raw.publisher_key);
    try std.testing.expect(raw.norecord);
    try std.testing.expectEqual(schema.Encoding.zpack, raw.encoding);
}

test "publishOwned deep-copies the call context and release frees it" {
    const F = owned_fixture;
    var inj: F.Injector = .{};
    try inj.init();
    defer inj.deinit();

    var buf: [2]F.E = undefined;
    var occ: [2]F.Queue.Occupancy = undefined;
    var queue = F.Queue.init(&buf, &occ);
    var h = F.H.init(std.testing.io);
    h.bind(&queue);
    const sched = F.H.Scheduler{ .parent = &h };

    var name = "heartbeat".*;
    var props = "{\"k\":1}".*;
    try sched.publishOwned(
        .{ .@"owned-pub" = .{ 7, &name, &props } },
        .{ .inj = &inj.ctx },
    );

    const ev = try queue.pop(std.testing.io);
    try std.testing.expectEqual(F.ET.amqp_send_owned, ev.event_type);
    const owned = ev.event_data.amqp.send_owned;
    defer owned.release();

    const ctx = owned.data.@"owned-pub";
    try std.testing.expect(ctx.@"1".ptr != &name);
    try std.testing.expect(ctx.@"2".?.ptr != &props);

    @memset(&name, '!');
    @memset(&props, '!');

    try std.testing.expectEqual(@as(i64, 7), ctx.@"0");
    try std.testing.expectEqualStrings("heartbeat", ctx.@"1");
    try std.testing.expectEqualStrings("{\"k\":1}", ctx.@"2".?);

    // Same record shape as a plain `send`.
    var wbuf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&wbuf);
    try owned.write(&w);
    try std.testing.expect(std.mem.find(u8, w.buffered(), "heartbeat") != null);

    // A full queue releases the copy before reporting.
    _ = try queue.push(std.testing.io, F.noop);
    _ = try queue.push(std.testing.io, F.noop);
    try std.testing.expectError(error.QueueFull, sched.publishOwned(
        .{ .@"owned-pub" = .{ 1, "x", null } },
        .{ .inj = &inj.ctx },
    ));
}

test "receive admission and consumer route outcome are independent" {
    const F = owned_fixture;
    const io = std.testing.io;
    var inj: F.Injector = .{};
    try inj.init();
    defer inj.deinit();
    var buf: [1]F.E = undefined;
    var occ: [1]F.Queue.Occupancy = undefined;
    var queue = F.Queue.init(&buf, &occ);
    var h = F.H.init(io);
    h.bind(&queue);
    const SimulatedBroker = struct {
        acknowledged: ?u64 = null,
        rejected: ?u64 = null,
        requeued: bool = false,
        fn ack(ptr: *anyopaque, tag: u64, _: Client.ChannelOpts) !void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.acknowledged = tag;
        }
        fn reject(ptr: *anyopaque, tag: u64, requeue: bool, _: Client.ChannelOpts) !void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.rejected = tag;
            self.requeued = requeue;
        }
        fn reset(_: *anyopaque) void {}
    };
    var broker: SimulatedBroker = .{};
    var log_writer = std.Io.Writer.failing;
    var logging = Client.Logging.init(io, &log_writer);
    var v = logging.client().vtable.*;
    v.ack = SimulatedBroker.ack;
    v.reject = SimulatedBroker.reject;
    v.reset = SimulatedBroker.reset;
    const client: Client = .{ .ptr = &broker, .vtable = &v };
    const ep: EventPropertiesEx = .{ .type = "amqp_recv", .driver = "amqp" };
    const make = struct {
        fn delivery(tag: u64) !Client.MessageResponse {
            const a = std.testing.allocator;
            const body = try a.dupe(u8, if (tag == 5) "{\"schema_name\":\"owned\",\"schema_version\":1,\"value\":5}" else "{\"schema_name\":\"owned\",\"schema_version\":1,\"value\":1}");
            errdefer a.free(body);
            const route = try a.dupe(u8, "owned");
            errdefer a.free(route);
            const exchange = try a.dupe(u8, "amq.direct");
            errdefer a.free(exchange);
            return .{
                .allocator = a,
                .consumer_tag = try a.dupe(u8, "delivery"),
                .delivery_tag = tag,
                .redelivered = tag == 2,
                .routing_key = route,
                .exchange = exchange,
                .message = .{ .basic_properties = .{}, .body = body },
            };
        }
    };

    var settlements: Settlements = .{};
    defer settlements.deinit(io, std.testing.allocator);
    try h.acceptDelivery(std.testing.allocator, client, &settlements, try make.delivery(1));
    // The full queue forces a requeue and does not increase admitted.
    try h.acceptDelivery(std.testing.allocator, client, &settlements, try make.delivery(2));
    try h.sendSettled(client, &settlements);
    // Admission alone settles nothing.
    try std.testing.expectEqual(null, broker.acknowledged);
    try std.testing.expectEqual(@as(?u64, 2), broker.rejected);
    try std.testing.expect(broker.requeued);
    if (driver_metrics.enabled) {
        const before = h.snapshotDriverMetrics().?;
        try std.testing.expectEqual(2, before.get(.delivered));
        try std.testing.expectEqual(1, before.get(.redelivered));
        try std.testing.expectEqual(1, before.get(.admitted));
        try std.testing.expectEqual(1, before.get(.admission_failures));
        try std.testing.expectEqual(0, before.get(.consumer_route_errors));
    }
    const event = try queue.pop(io);
    try std.testing.expectError(error.HandlerFailed, h.consume(event.event_data.amqp.recv, ep, &inj.ctx, client));
    event.event_data.amqp.recv.release();
    try h.sendSettled(client, &settlements);
    // The handler failed: rejected for good, whatever `release` says after.
    try std.testing.expectEqual(null, broker.acknowledged);
    try std.testing.expectEqual(@as(?u64, 1), broker.rejected);
    try std.testing.expect(!broker.requeued);

    // Unless it asks for the message to be handed out again.
    try h.acceptDelivery(std.testing.allocator, client, &settlements, try make.delivery(5));
    const again = try queue.pop(io);
    try std.testing.expectError(error.Requeue, h.consume(again.event_data.amqp.recv, ep, &inj.ctx, client));
    again.event_data.amqp.recv.release();
    try h.sendSettled(client, &settlements);
    try std.testing.expectEqual(null, broker.acknowledged);
    try std.testing.expectEqual(@as(?u64, 5), broker.rejected);
    try std.testing.expect(broker.requeued);

    // An event whose handler never ran goes back once.
    for ([_]u64{ 3, 4 }) |tag| {
        var delivery = try make.delivery(tag);
        delivery.redelivered = tag == 4;
        try h.acceptDelivery(std.testing.allocator, client, &settlements, delivery);
        (try queue.pop(io)).event_data.amqp.recv.release();
        try h.sendSettled(client, &settlements);
        try std.testing.expectEqual(tag, broker.rejected.?);
        try std.testing.expectEqual(tag == 3, broker.requeued);
    }
    if (driver_metrics.enabled) {
        const after = h.snapshotDriverMetrics().?;
        try std.testing.expectEqual(4, after.get(.admitted));
        try std.testing.expectEqual(2, after.get(.consumer_route_errors));
        try std.testing.expectEqual(0, after.get(.consumer_routes_completed));
        // A simulated ACK isn't a broker-transport ACK.
        try std.testing.expectEqual(0, after.get(.acked));
    } else try std.testing.expectEqual(null, h.snapshotDriverMetrics());
}

test "a route that asks for its delivery learns whether it is a redelivery" {
    const F = owned_fixture;
    const io = std.testing.io;
    const a = std.testing.allocator;
    var inj: F.Injector = .{};
    try inj.init();
    defer inj.deinit();
    var buf: [2]F.E = undefined;
    var occ: [2]F.Queue.Occupancy = undefined;
    var queue = F.Queue.init(&buf, &occ);
    var h = F.H.init(io);
    h.bind(&queue);
    var broker: LoopBroker = .{};
    defer broker.deinit();
    var vtable: Client.VTable = undefined;
    const client = broker.client(&vtable);
    var settlements: Settlements = .{};
    defer settlements.deinit(io, a);
    const ep: EventPropertiesEx = .{ .type = "amqp_recv", .driver = "amqp" };

    for ([_]bool{ false, true }, 1..) |redelivered, tag| {
        try h.acceptDelivery(a, client, &settlements, .{
            .allocator = a,
            .consumer_tag = try a.dupe(u8, "delivery"),
            .delivery_tag = tag,
            .redelivered = redelivered,
            .routing_key = try a.dupe(u8, "owned"),
            .exchange = try a.dupe(u8, "amq.direct"),
            .message = .{
                .basic_properties = .{},
                .body = try a.dupe(u8, "{\"schema_name\":\"owned\",\"schema_version\":1,\"value\":2}"),
            },
        });
        const event = try queue.pop(io);
        defer event.event_data.amqp.recv.release();
        const result = h.consume(event.event_data.amqp.recv, ep, &inj.ctx, client);
        if (redelivered) try std.testing.expectError(error.SeenBefore, result) else try result;
    }
}

test "raw publish acceptance can differ from sends and durable writes" {
    const F = owned_fixture;
    const io = std.testing.io;
    const a = std.testing.allocator;
    var inj: F.Injector = .{};
    try inj.init();
    defer inj.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var storage = try Client.DurableCache.init(io, a, .{
        .credentials = .{ .username = "", .password = "" },
        .config = .{ .recording_dir = path },
    });
    defer storage.deinit();
    var h = F.H.init(io);
    if (driver_metrics.enabled) storage.metrics = h.metrics();
    const client = storage.client();
    var buf: [1]F.E = undefined;
    var occ: [1]F.Queue.Occupancy = undefined;
    var queue = F.Queue.init(&buf, &occ);
    h.bind(&queue);
    try h.scheduler().publishRaw(.{ .exchange = "test", .routing_key = "route", .body = "{}", .norecord = true }, "test", .{ .inj = &inj.ctx });
    const raw = (try queue.pop(io)).event_data.amqp.raw;
    defer raw.release();
    const ep: EventPropertiesEx = .{ .type = "amqp_raw", .driver = "amqp" };
    try std.testing.expectError(error.InvalidState, h.publishRawEvent(raw, ep, &inj.ctx, client));
    try client.connect();
    try h.publishRawEvent(raw, ep, &inj.ctx, client);
    if (driver_metrics.enabled) {
        const sample = h.snapshotDriverMetrics().?;
        try std.testing.expectEqual(1, sample.publishes_accepted);
        try std.testing.expectEqual(1, sample.get(.publish_errors));
        try std.testing.expectEqual(0, sample.get(.broker_publishes));
        try std.testing.expectEqual(0, sample.recorded_operations[@backingInt(@import("recording/ops.zig").Ops.publish)]);
    }
}

test "a raw publish records its event's correlation id as the KWRC record's cause" {
    const F = owned_fixture;
    const Ops = @import("recording/ops.zig").Ops;
    const io = std.testing.io;
    const a = std.testing.allocator;
    var inj: F.Injector = .{};
    try inj.init();
    defer inj.deinit();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var storage = try Client.DurableCache.init(io, a, .{
        .credentials = .{ .username = "", .password = "" },
        .config = .{ .recording_dir = path },
    });
    defer storage.deinit();
    var h = F.H.init(io);
    const client = storage.client();
    var buf: [1]F.E = undefined;
    var occ: [1]F.Queue.Occupancy = undefined;
    var queue = F.Queue.init(&buf, &occ);
    h.bind(&queue);
    try h.scheduler().publishRaw(.{ .exchange = "test", .routing_key = "route", .body = "{}" }, "test", .{ .inj = &inj.ctx });
    const raw = (try queue.pop(io)).event_data.amqp.raw;
    defer raw.release();
    const ep: EventPropertiesEx = .{ .type = "amqp_raw", .driver = "amqp" };
    try client.connect();
    try h.publishRawEvent(raw, ep, &inj.ctx, client);
    try client.disconnect();

    var it = tmp.dir.iterate();
    const name = while (try it.next(io)) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".rcd")) break try a.dupe(u8, entry.name);
    } else return error.NoRecording;
    defer a.free(name);
    const full = try std.fs.path.join(a, &.{ path, name });
    defer a.free(full);
    var r = try core.reader.Reader(Ops).init(io, a, full);
    defer r.deinit();
    _ = try r.header();
    const record = (try r.next()).?;
    try std.testing.expectEqual(Ops.publish, record.op);
    const IdBytes = @typeInfo(@TypeOf(core.event.CorrelationID.toBytes)).@"fn".return_type.?;
    try std.testing.expectEqual(@sizeOf(IdBytes), record.correlation.len);
    const cause = core.event.CorrelationID.fromBytes(record.correlation[0..@sizeOf(IdBytes)].*);
    try std.testing.expect(!cause.isUnset());
    _ = try r.strOpt(); // channel
    try std.testing.expectEqualStrings("{}", try r.str());
    _ = try r.str(); // routing key
    _ = try r.str(); // exchange
    _ = try r.strOpt(); // reply_to
    // A raw publish's own correlation_id property is its event's id.
    const text = try std.fmt.allocPrint(a, "{f}", .{cause});
    defer a.free(text);
    try std.testing.expectEqualStrings(text, (try r.strOpt()).?);
}

test "scheduled and direct ReplayRoute calls collect into the same mount" {
    const F = owned_fixture;
    const io = std.testing.io;
    const a = std.testing.allocator;
    var inj: F.Injector = .{};
    try inj.init();
    defer inj.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var conf: conftype = .{ .credentials = .{ .username = "", .password = "" }, .config = .{ .recording_dir = path } };
    var storage = try Client.DurableCache.init(io, a, conf);
    defer storage.deinit();
    var buf: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    var broker = Client.Logging.init(io, &writer);
    var breakers = BreakerRegistry.init(io, a);
    defer breakers.deinit();
    const storage_client = storage.client();
    var client = try breakers.wrap(broker.client(), storage_client);
    var mount: driver_metrics.State = .{};
    var bindings = [_]dep.StaticBinder{
        .{ .ptr = @ptrCast(&client), .tag = "amqp" },
        .{ .ptr = @ptrCast(&breakers), .tag = "amqp" },
        .{ .ptr = @ptrCast(&conf), .tag = "amqp" },
        .{ .ptr = @ptrCast(&mount), .tag = "amqp" },
    };
    var ctx: dep.DepCtx = .{ .cache = .{}, .static = &bindings, .value = &.{}, .parent = &inj.ctx };
    defer ctx.cache.deinit(a);
    inline for (.{ Client, *BreakerRegistry, *conftype, *driver_metrics.State }, 0..) |T, i| {
        if (T != *driver_metrics.State or driver_metrics.enabled) {
            try ctx.cache.put(a, klib.meta.typeId(T), .{ .static_ctx = i });
        }
    }
    var h = F.H.init(io);
    try h.bindDriverMetrics(&ctx);
    var events: [1]F.E = undefined;
    var occ: [1]F.Queue.Occupancy = undefined;
    var queue = F.Queue.init(&events, &occ);
    h.bind(&queue);
    const R = F.Drv(100).ReplayRoute;
    for ([_]bool{ true, false }) |scheduled| {
        try storage_client.connect();
        try storage_client.publish(.{ .body = if (scheduled) "scheduled" else "direct", .options = .{
            .exchange = "test",
            .routing_key = "route",
            .publisher_key = "test",
            .norecord = false,
        } }, .{});
        try storage_client.disconnect();
        if (scheduled) {
            try h.scheduler().replay(.{ .inj = &ctx });
            try h.handle(.amqp_replay, try queue.pop(io), &ctx);
        } else try R.call(&ctx, .{});
    }
    try std.testing.expect(std.mem.find(u8, writer.buffered(), "scheduled") != null);
    try std.testing.expect(std.mem.find(u8, writer.buffered(), "direct") != null);
    if (driver_metrics.enabled) {
        const sample = h.snapshotDriverMetrics().?;
        try std.testing.expectEqual(2, sample.get(.recordings_replayed));
        try std.testing.expectEqual(0, sample.publishes_accepted);
    }
}

test "the test client under the driver: a publish comes out as a record, its return reaches the unrouted route, a deliver reaches the consume route" {
    const F = owned_fixture;
    const io = std.testing.io;
    const a = std.testing.allocator;
    const TestHarness = Client.Test.TestHarness;
    var inj: F.Injector = .{};
    try inj.init();
    defer inj.deinit();
    var harness: TestHarness = undefined;
    try harness.init(io, a);
    defer harness.deinit();
    const factory = try harness.factory(0);
    defer factory.deinit();
    const member = try factory.make("amqp-0");
    defer member.deinit();
    const client = member.client;

    var buf: [2]F.E = undefined;
    var occ: [2]F.Queue.Occupancy = undefined;
    var queue = F.Queue.init(&buf, &occ);
    var h = F.H.init(io);
    h.bind(&queue);

    // A publish goes to the harness as a publish record carrying its
    // event's trace; the harness returns it unroutable.
    try h.scheduler().publishRaw(.{
        .exchange = "amq.direct",
        .routing_key = "owned",
        .body = "{\"schema_name\":\"owned\",\"schema_version\":1,\"value\":3}",
    }, "owned-pub", .{ .inj = &inj.ctx });
    const raw = (try queue.pop(io)).event_data.amqp.raw;
    defer raw.release();
    const Publisher = struct {
        fn run(hd: *F.H, data: @TypeOf(raw), ep: EventPropertiesEx, ctx: *dep.DepCtx, c: Client) anyerror!void {
            return hd.publishRawEvent(data, ep, ctx, c);
        }
    };
    var publishing = try io.concurrent(Publisher.run, .{ &h, raw, EventPropertiesEx{ .type = "amqp_raw", .driver = "amqp" }, &inj.ctx, client });
    try harness.acceptConnect();
    const IdBytes = @typeInfo(@TypeOf(core.event.CorrelationID.toBytes)).@"fn".return_type.?;
    const cause = cause: {
        const req = try harness.expect(.publish);
        defer req.deinit(a);
        const p = req.entry.record.publish;
        try std.testing.expectEqualStrings(raw.body, p.body);
        try std.testing.expectEqualStrings("amq.direct", p.exchange);
        try std.testing.expectEqualStrings("owned", p.routing_key);
        try std.testing.expectEqualStrings("owned-pub", p.publisher_key);
        try std.testing.expectEqual(@sizeOf(IdBytes), req.entry.correlation.len);
        const id = core.event.CorrelationID.fromBytes(req.entry.correlation[0..@sizeOf(IdBytes)].*);
        try std.testing.expect(id.sameTrace(inj.props.correlation_id));
        try harness.returnPublish(req);
        break :cause id;
    };
    try publishing.await(io);
    // basic.return handling: the publish's unrouted route gets the message,
    // under the trace of the harness's `return` (the publish's).
    const returned = try queue.pop(io);
    try std.testing.expectEqual(F.ET.amqp_unrouted, returned.event_type);
    try std.testing.expectEqual(cause, returned.properties.correlation_id);
    try std.testing.expectError(error.ReturnHandled, h.handle(.amqp_unrouted, returned, &inj.ctx));
    // The message is still there for the recorder, which comes after.
    var record: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&record);
    try returned.event_data.amqp.unrouted.write(&w);
    try std.testing.expect(std.mem.startsWith(u8, w.buffered(), ".{.type=.AmqpUnrouted,.exchange=\"amq.direct\",.routing_key=\""));
    returned.event_data.amqp.unrouted.release();

    // The consume route's consumer binds; the harness delivers to it.
    const Binder = struct {
        fn run(c: Client) anyerror![]const u8 {
            return c.bind(null, "owned", "amq.direct", .{ .consumer_tag = "delivery" });
        }
    };
    var binding = try io.concurrent(Binder.run, .{client});
    {
        const req = try harness.expect(.bind);
        defer req.deinit(a);
        try std.testing.expectEqualStrings("delivery", req.entry.record.bind.consumer_tag);
        try harness.ack(req);
    }
    _ = try binding.await(io);
    const origin_id = core.event.CorrelationID.newRoot(io, 5, 6);
    const origin = origin_id.toBytes();
    // The message's own correlation id is the application's, not a trace:
    // the event still enters under the deliver record's.
    try harness.send(&origin, .{ .deliver = .{
        .consumer_tag = "delivery",
        .delivery_tag = 41,
        .redelivered = false,
        .exchange = "amq.direct",
        .routing_key = "owned",
        .body = "{\"schema_name\":\"owned\",\"schema_version\":1,\"value\":1}",
        .properties = .{ .content_type = schema.content_type_json, .correlation_id = "app-order-42" },
    } });
    const delivered = (try client.consume(5 * std.time.ns_per_s)).?;
    var settlements: Settlements = .{};
    defer settlements.deinit(io, a);
    try h.acceptDelivery(a, client, &settlements, delivered.incoming);
    const event = try queue.pop(io);
    try std.testing.expectEqual(origin_id, event.properties.correlation_id);
    const ep: EventPropertiesEx = .{ .type = "amqp_recv", .driver = "amqp" };
    try std.testing.expectError(error.HandlerFailed, h.consume(event.event_data.amqp.recv, ep, &inj.ctx, client));
    // Where it came from, but nothing of what it said.
    w = std.Io.Writer.fixed(&record);
    try event.event_data.amqp.recv.write(&w);
    try std.testing.expectEqualStrings(
        ".{.type=.AmqpConsume,.exchange=\"amq.direct\",.routing_key=\"owned\",.body_len=52,.content_type=\"application/json\"}",
        w.buffered(),
    );
    event.event_data.amqp.recv.release();
    // The failed handler's delivery is rejected: the nack carries the
    // deliver's trace.
    try h.sendSettled(client, &settlements);
    const settled = try harness.expect(.nack);
    defer settled.deinit(a);
    try std.testing.expectEqual(41, settled.entry.record.nack.tag);
    try std.testing.expect(!settled.entry.record.nack.requeue);
    try std.testing.expectEqualSlices(u8, &origin, settled.entry.correlation);
}

/// A client whose broker is in this process: deliveries are handed to
/// whoever is bound on the live connection.
const LoopBroker = struct {
    const a = std.testing.allocator;

    mutex: std.Io.Mutex = .init,
    connected: ?u64 = null,
    last: u64 = 0,
    bound: bool = false,
    binds: usize = 0,
    queue: ?[]const u8 = null,
    /// Messages ready on the queue, by the value in their body.
    ready: std.ArrayList(u8) = .empty,
    /// Delivered on this connection and not settled, by tag from 1.
    open: std.ArrayList(?u8) = .empty,
    acked: std.ArrayList(u8) = .empty,

    fn deinit(self: *LoopBroker) void {
        self.ready.deinit(a);
        self.open.deinit(a);
        self.acked.deinit(a);
    }

    fn client(self: *LoopBroker, vtable: *Client.VTable) Client {
        var sink = std.Io.Writer.failing;
        var logging = Client.Logging.init(std.testing.io, &sink);
        vtable.* = logging.client().vtable.*;
        vtable.connect = connect;
        vtable.disconnect = disconnect;
        vtable.connection = connection;
        vtable.bind = bind;
        vtable.consume = consume;
        vtable.ack = ack;
        vtable.reset = reset;
        return .{ .ptr = self, .vtable = vtable };
    }

    fn of(ptr: *anyopaque) *LoopBroker {
        return @ptrCast(@alignCast(ptr));
    }

    fn lock(self: *LoopBroker) void {
        self.mutex.lockUncancelable(std.testing.io);
    }

    fn unlock(self: *LoopBroker) void {
        self.mutex.unlock(std.testing.io);
    }

    /// The connection goes away; its open deliveries are ready again.
    fn drop(self: *LoopBroker) void {
        self.connected = null;
        self.bound = false;
        for (self.open.items) |v| if (v) |value| self.ready.append(a, value) catch @panic("OOM");
        self.open.clearRetainingCapacity();
    }

    fn connect(ptr: *anyopaque) anyerror!void {
        const self = of(ptr);
        self.lock();
        defer self.unlock();
        self.last += 1;
        self.connected = self.last;
    }

    fn disconnect(ptr: *anyopaque) anyerror!void {
        const self = of(ptr);
        self.lock();
        defer self.unlock();
        self.drop();
    }

    fn connection(ptr: *anyopaque) ?u64 {
        const self = of(ptr);
        self.lock();
        defer self.unlock();
        return self.connected;
    }

    fn bind(ptr: *anyopaque, queue: ?[]const u8, _: []const u8, _: []const u8, opts: Client.BindOpts) anyerror![]const u8 {
        const self = of(ptr);
        if (connection(ptr) == null) try connect(ptr);
        self.lock();
        defer self.unlock();
        self.bound = true;
        self.binds += 1;
        self.queue = queue;
        return opts.consumer_tag.?;
    }

    fn consume(ptr: *anyopaque, timeout: i64) anyerror!?Client.Response {
        const self = of(ptr);
        // As the real one: a lost connection comes back without a word.
        if (connection(ptr) == null) try connect(ptr);
        self.lock();
        defer self.unlock();
        if (!self.bound or self.ready.items.len == 0) {
            self.unlock();
            defer self.lock();
            try std.testing.io.sleep(.fromNanoseconds(@min(timeout, 5 * std.time.ns_per_ms)), .awake);
            return null;
        }
        const value = self.ready.orderedRemove(0);
        try self.open.append(a, value);
        return .{ .incoming = .{
            .allocator = a,
            .consumer_tag = try a.dupe(u8, "job"),
            .delivery_tag = self.open.items.len,
            .connection = self.connected.?,
            .redelivered = false,
            .routing_key = try a.dupe(u8, "job"),
            .exchange = try a.dupe(u8, "amq.direct"),
            .message = .{
                .basic_properties = .{},
                .body = try a.print("{{\"schema_name\":\"job\",\"schema_version\":1,\"value\":{d}}}", .{value}),
            },
        } };
    }

    fn ack(ptr: *anyopaque, tag: u64, opts: Client.ChannelOpts) anyerror!void {
        const self = of(ptr);
        self.lock();
        defer self.unlock();
        if (self.connected != opts.connection) return;
        const from: usize = if (opts.multiple) 0 else @intCast(tag - 1);
        for (self.open.items[from..@intCast(tag)]) |*v| if (v.*) |value| {
            try self.acked.append(a, value);
            v.* = null;
        };
    }

    fn reset(_: *anyopaque) void {}

    fn ackedCount(self: *LoopBroker) usize {
        self.lock();
        defer self.unlock();
        return self.acked.items.len;
    }
};

const job_fixture = struct {
    const Job = schema.Schema(1, "job", struct { value: i64 });
    const Routes = struct {
        pub fn @"consume:job amq.direct/job/work"(_: Job) void {}
    };
    const Drv = Driver.new(.amqp).config("amqp").listen(true).jobs(1).routes(From(Routes, struct {})).build();
    const ds = core.driver.Drivers.new().client(.{ .name = "test" }).registerHandler(Drv);
    const ET = ds.EventList();
    const EV = ds.EventValues();
    const E = Event(ET, EV);
    const H = ds.Handlers(ET, EV)[1];
    const Queue = MPMCQueue(E);
};

test "a consumer acks after its handler, binds again after a lost connection, and settles before it stops" {
    const F = job_fixture;
    const io = std.testing.io;
    const a = std.testing.allocator;
    var broker: LoopBroker = .{};
    defer broker.deinit();
    var vtable: Client.VTable = undefined;
    const client = broker.client(&vtable);

    var persistent = PersistentAllocator.init(io, a);
    defer persistent.deinit();
    const allocator = try persistent.suballocator("test:di");
    const config: struct {} = .{};
    var common = struct { client: Client, persistent: *PersistentAllocator }{ .client = client, .persistent = &persistent };
    var hub = dep.DependencyContainer(@TypeOf(config)).new(io, F.ds, allocator)
        .static(.all, &common);
    defer hub.deinit(allocator);

    var buf: [8]F.E = undefined;
    var occ: [8]F.Queue.Occupancy = undefined;
    var queue = F.Queue.init(&buf, &occ);
    var h = F.H.init(io);
    h.bind(&queue);
    try broker.ready.appendSlice(a, &.{ 1, 2, 3 });

    const Loop = struct {
        fn run(hd: *F.H, d: @TypeOf(&hub), t: mem.TaggedAllocator) void {
            hd.watch_inner(d, t, &hd.settlements[0]);
        }
    };
    var loop = try io.concurrent(Loop.run, .{ &h, &hub, allocator });
    var running = true;
    defer if (running) {
        h.stop();
        loop.await(io);
    };

    // Three are taken, none is acked while its handler runs.
    var events: [3]F.E = undefined;
    for (&events) |*e| e.* = queue.tryPop(io, 5 * std.time.ns_per_s) orelse return error.NothingDelivered;
    try io.sleep(.fromMilliseconds(50), .awake);
    try std.testing.expectEqual(0, broker.ackedCount());
    try std.testing.expectEqualStrings("work", broker.queue.?);

    // The first two finish; then the connection drops under the third,
    // whose late report must not touch the new connection's tags.
    for (events[0..2]) |e| {
        e.event_data.amqp.recv.settle(.ack);
        e.event_data.amqp.recv.release();
    }
    for (0..5000) |_| {
        if (broker.ackedCount() == 2) break;
        try io.sleep(.fromMilliseconds(1), .awake);
    } else return error.NotAcked;
    {
        broker.lock();
        defer broker.unlock();
        broker.drop();
        try broker.ready.append(a, 4);
    }
    var again: [2]F.E = undefined;
    for (&again) |*e| e.* = queue.tryPop(io, 5 * std.time.ns_per_s) orelse return error.NotBoundAgain;
    try std.testing.expectEqual(2, broker.binds);
    events[2].event_data.amqp.recv.settle(.ack);
    events[2].event_data.amqp.recv.release();
    try io.sleep(.fromMilliseconds(50), .awake);
    try std.testing.expectEqual(2, broker.ackedCount());

    // Stopping waits for the two that are still in their handlers.
    h.stop();
    running = false;
    try io.sleep(.fromMilliseconds(50), .awake);
    for (again) |e| {
        e.event_data.amqp.recv.settle(.ack);
        e.event_data.amqp.recv.release();
    }
    loop.await(io);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, broker.acked.items);
    try std.testing.expectEqual(null, broker.connected);
    try std.testing.expectEqual(0, broker.ready.items.len);
}

const rejected_fixture = struct {
    const Beat = schema.Schema(1, "beat", struct { value: i64 });
    const Routes = struct {
        pub fn @"publish:beat amq.direct/client.beat"(_: struct { i64 }) Beat {
            return .{ .value = 1 };
        }
        pub fn @"unrouted:beat"(_: Beat) void {}
        pub fn @"consume:job amq.direct/job"(_: Beat) void {}
        pub fn @"rejected:beat"(beat: Beat) !void {
            if (beat.value == 7) return error.BeatCameBack;
        }
    };
    const Rts = From(Routes, struct {});
    const Drv = Driver.new(.amqp).config("amqp").listen(true).jobs(2).routes(Rts).build();
    const ds = core.driver.Drivers.new().client(.{ .name = "test" }).registerHandler(Drv);
    const ET = ds.EventList();
    const EV = ds.EventValues();
    const E = Event(ET, EV);
    const H = ds.Handlers(ET, EV)[1];
    const Queue = MPMCQueue(E);

    /// A client that only remembers what was bound.
    const Binds = struct {
        const Bind = struct { tag: []const u8, queue: ?[]const u8, route: []const u8, exchange: []const u8, own: bool };

        mutex: std.Io.Mutex = .init,
        seen: [8]Bind = undefined,
        len: usize = 0,
        polled: bool = false,

        fn client(self: *Binds, vtable: *Client.VTable) Client {
            var sink = std.Io.Writer.failing;
            var logging = Client.Logging.init(std.testing.io, &sink);
            vtable.* = logging.client().vtable.*;
            vtable.disconnect = disconnect;
            vtable.bind = bind;
            vtable.consume = consume;
            return .{ .ptr = self, .vtable = vtable };
        }

        fn disconnect(_: *anyopaque) anyerror!void {}

        fn bind(ptr: *anyopaque, queue: ?[]const u8, route: []const u8, exchange: []const u8, opts: Client.BindOpts) anyerror![]const u8 {
            const self: *Binds = @ptrCast(@alignCast(ptr));
            self.mutex.lockUncancelable(std.testing.io);
            defer self.mutex.unlock(std.testing.io);
            self.seen[self.len] = .{ .tag = opts.consumer_tag.?, .queue = queue, .route = route, .exchange = exchange, .own = opts.own };
            self.len += 1;
            return opts.consumer_tag.?;
        }

        fn consume(ptr: *anyopaque, _: i64) anyerror!?Client.Response {
            const self: *Binds = @ptrCast(@alignCast(ptr));
            @atomicStore(bool, &self.polled, true, .release);
            try std.testing.io.sleep(.fromMilliseconds(1), .awake);
            return null;
        }
    };
};

test "a rejected route has an id of its own, next to the publish and unrouted routes it shares its event with" {
    const F = rejected_fixture;
    const R = F.Rts[3];
    try std.testing.expectEqual(.rejected, R.method);
    try std.testing.expectEqualStrings("beat.rejected", R.id);
    try std.testing.expectEqualStrings("beat", R.meta.event);
    try std.testing.expectEqualStrings("kw.grave", R.meta.exchange);
    try std.testing.expectEqualStrings("", R.meta.routing_key);
    try std.testing.expectEqual(F.Beat, R.meta.PayloadIn.?);
    _ = @field(F.Drv(100).RouteKeys, "beat");
    _ = @field(F.Drv(100).RouteKeys, "beat.rejected");
}

test "one consumer of a mount binds its rejected routes, to its own dead letters" {
    const F = rejected_fixture;
    const io = std.testing.io;
    const a = std.testing.allocator;
    var persistent = PersistentAllocator.init(io, a);
    defer persistent.deinit();
    const allocator = try persistent.suballocator("test:di");
    var h = F.H.init(io);

    for (0..2) |job| {
        var binds: F.Binds = .{};
        var vtable: Client.VTable = undefined;
        const config: struct {} = .{};
        var common = struct { client: Client, persistent: *PersistentAllocator }{ .client = binds.client(&vtable), .persistent = &persistent };
        var hub = dep.DependencyContainer(@TypeOf(config)).new(io, F.ds, allocator)
            .static(.all, &common);
        defer hub.deinit(allocator);
        const Loop = struct {
            fn run(hd: *F.H, d: @TypeOf(&hub), t: mem.TaggedAllocator, j: usize) void {
                hd.watch_inner(d, t, &hd.settlements[j]);
            }
        };
        @atomicStore(bool, &h.should_run, true, .release);
        var loop = try io.concurrent(Loop.run, .{ &h, &hub, allocator, job });
        for (0..5000) |_| {
            if (@atomicLoad(bool, &binds.polled, .acquire)) break;
            try io.sleep(.fromMilliseconds(1), .awake);
        }
        h.stop();
        loop.await(io);

        const expected = [_]F.Binds.Bind{
            .{ .tag = "job", .queue = null, .route = "job", .exchange = "amq.direct", .own = false },
            .{ .tag = "beat.rejected", .queue = null, .route = "beat", .exchange = "kw.grave", .own = true },
        };
        try std.testing.expectEqualDeep(@as([]const F.Binds.Bind, expected[0 .. 2 - job]), binds.seen[0..binds.len]);
    }
}

test "a dead letter reaches the rejected route of the publish it was, and is settled by how that goes" {
    const F = rejected_fixture;
    const io = std.testing.io;
    const a = std.testing.allocator;
    var inj: owned_fixture.Injector = .{};
    try inj.init();
    defer inj.deinit();
    var buf: [1]F.E = undefined;
    var occ: [1]F.Queue.Occupancy = undefined;
    var queue = F.Queue.init(&buf, &occ);
    var h = F.H.init(io);
    h.bind(&queue);
    var log_writer = std.Io.Writer.failing;
    var logging = Client.Logging.init(io, &log_writer);
    const client = logging.client();
    const settlements = &h.settlements[0];
    defer settlements.deinit(io, a);
    const ep: EventPropertiesEx = .{ .type = "amqp_recv", .driver = "amqp" };

    for ([_]u8{ 7, 8 }, 1..) |value, tag| {
        const body = try a.print("{{\"schema_name\":\"beat\",\"schema_version\":1,\"value\":{d}}}", .{value});
        try h.acceptDelivery(a, client, settlements, .{
            .allocator = a,
            .consumer_tag = try a.dupe(u8, "beat.rejected"),
            .delivery_tag = tag,
            .redelivered = false,
            .routing_key = try a.dupe(u8, "client.beat"),
            .exchange = try a.dupe(u8, "kw.grave"),
            .connection = 1,
            .message = .{ .basic_properties = .{}, .body = body },
        });
        const event = try queue.pop(io);
        defer event.event_data.amqp.recv.release();
        const result = h.consume(event.event_data.amqp.recv, ep, &inj.ctx, client);
        if (value == 7) {
            try std.testing.expectError(error.BeatCameBack, result);
            // Its queue has no dead-letter exchange: this drops it.
            try std.testing.expectEqualDeep(@as(?@import("settlement.zig").Action, .{ .reject = .{ .tag = 1, .requeue = false } }), settlements.next(io));
        } else {
            try result;
            try std.testing.expect(settlements.next(io).? == .ack);
        }
    }
}

test "the default pool's clients have the application's origin, if it has one" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    const Config = struct { left: conftype };
    const L = comptime Driver.new(.left).config("left").listen(false).jobs(0).build();
    const ds = comptime core.driver.Drivers.new().client(.{ .name = "test" }).registerHandler(L);
    var persistent = PersistentAllocator.init(io, a);
    defer persistent.deinit();
    const allocator = try persistent.suballocator("test:di");
    var config: Config = .{ .left = .{ .credentials = .{ .username = "", .password = "" }, .config = .{} } };
    var common = struct { config: *Config, persistent: *PersistentAllocator, origin: core.Origin }{
        .config = &config,
        .persistent = &persistent,
        .origin = .{ .id = "anon_app_1" },
    };
    var io_ctx: core.IoCtx = .{ .io = io };
    var environ: std.process.Environ.Map = .init(a);
    defer environ.deinit();
    var env_ctx: core.EnvCtx = .{ .environ = &environ };
    var hub = dep.DependencyContainer(Config).new(io, ds, allocator)
        .static(.all, &common)
        .static(.all, &io_ctx)
        .static(.all, &env_ctx)
        .with(.left, defaultFor(ds, struct {}), allocator);
    defer hub.deinit(allocator);
    var left = try hub.compile(.left, .static, a);
    defer left.cache.deinit(a);
    const pool = left.require(*Pool) catch |e| {
        // A test-client build's pool needs the harness's fds.
        return std.testing.expectEqual(error.TestClientFdsMissing, e);
    };
    for (pool.members) |m| {
        const made: *Client.Amqp = @ptrCast(@alignCast(m.client.ptr));
        try std.testing.expectEqualStrings("anon_app_1", made.origin);
    }
}

test "default metrics factory binds independent states for named mounts" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    const Config = struct { left: conftype, right: conftype };
    const L = comptime Driver.new(.left).config("left").listen(false).jobs(0).build();
    const R = comptime Driver.new(.right).config("right").listen(false).jobs(0).build();
    const ds = comptime core.driver.Drivers.new().client(.{ .name = "test" }).registerHandler(L).registerHandler(R);
    const hs = ds.Handlers(ds.EventList(), ds.EventValues());
    const LH = hs[1];
    const RH = hs[2];
    var persistent = PersistentAllocator.init(io, a);
    defer persistent.deinit();
    const allocator = try persistent.suballocator("test:di");
    const conf: conftype = .{ .credentials = .{ .username = "", .password = "" }, .config = .{} };
    var config: Config = .{ .left = conf, .right = conf };
    var common = struct { config: *Config, persistent: *PersistentAllocator }{ .config = &config, .persistent = &persistent };
    var io_ctx: core.IoCtx = .{ .io = io };
    // No harness fds: only a production build can make the pools.
    var environ: std.process.Environ.Map = .init(a);
    defer environ.deinit();
    var env_ctx: core.EnvCtx = .{ .environ = &environ };
    var hub = dep.DependencyContainer(Config).new(io, ds, allocator)
        .static(.all, &common)
        .static(.all, &io_ctx)
        .static(.all, &env_ctx)
        .with(.left, defaultFor(ds, struct {}), allocator)
        .with(.right, defaultFor(ds, struct {}), allocator);
    defer hub.deinit(allocator);
    var left = try hub.compile(.left, .static, a);
    defer left.cache.deinit(a);
    var right = try hub.compile(.right, .static, a);
    defer right.cache.deinit(a);
    var lh = LH.init(io);
    var rh = RH.init(io);
    try lh.bindDriverMetrics(&left);
    try rh.bindDriverMetrics(&right);
    if (driver_metrics.enabled) {
        const ls = try left.require(*driver_metrics.State);
        const rs = try right.require(*driver_metrics.State);
        try std.testing.expect(ls != rs);
        // The pool resolves through DI (its factory gets the mount's
        // metrics; the real factory's test checks that its clients count
        // into them). A test-client build's pool needs the harness's fds.
        if (left.require(*Pool)) |pool| {
            try std.testing.expectEqual(4, pool.members.len);
        } else |e| try std.testing.expectEqual(error.TestClientFdsMissing, e);
        const registry = try right.require(*Client.DurableCache.Registry);
        const fallback = try registry.get("test-lease", conf);
        const storage: *Client.DurableCache = @ptrCast(@alignCast(fallback.ptr));
        try std.testing.expect(storage.metrics.? == rs);
        ls.increment(.recordings_created);
        try std.testing.expectEqual(1, lh.snapshotDriverMetrics().?.get(.recordings_created));
        try std.testing.expectEqual(0, rh.snapshotDriverMetrics().?.get(.recordings_created));
    } else {
        try std.testing.expect(!left.contains(*driver_metrics.State));
        try std.testing.expectEqual(null, lh.snapshotDriverMetrics());
        try std.testing.expectEqual(null, rh.snapshotDriverMetrics());
    }
}

comptime {
    metac.refAllDeclsRecursive(@This());
}
