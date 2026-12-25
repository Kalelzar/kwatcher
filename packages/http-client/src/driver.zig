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

//! kw-http-client — egress HTTP driver.
//!
//! One driver instance talks to exactly one origin (`Config.base_uri`); talking
//! to three services means registering three drivers, each with its own key and
//! config section. Routes are `pub const` declarations parsed by
//! `From(Container, Context)`. See `HTTP_CLIENT.org` for the surface design.
//!
//! Concurrency model: a dedicated request pool. The shared event workers only
//! stamp the correlation id and push the dispatch onto a driver-owned queue;
//! `.jobs(n)` dedicated threads pop and perform the blocking HTTP exchanges,
//! so a slow upstream never eats global event throughput. Sync
//! `Scheduler.invoke` runs on the caller's thread instead.
//!
//! The contract every driver must satisfy is enforced at comptime by
//! `packages/core/src/driver.zig` → `AssertDriver` (and checked in the
//! `comptime` block at the bottom of this file).

const std = @import("std");
const metac = @import("kw-core").meta;
const PersistentAllocator = @import("kw-core").mem.PersistentAllocator;
const TaggedAllocator = @import("kw-core").mem.TaggedAllocator;
const klib = @import("klib");

const log = std.log.scoped(.http_client);

const dep = @import("kw-core").deps;
const server = @import("kw-core");
const Event = @import("kw-core").event.Event;
const EventProperties = @import("kw-core").event.Properties;
const ObservedTransport = @import("observed_transport.zig").ObservedTransport;
const CorrelationID = @import("kw-core").correlation.CorrelationID;

const meta = @import("kw-core").meta;
const shared = @import("kw-core").shared;
const MPMCQueue = @import("kw-core").queue.StaticStrict;

pub const kind = .http_client;
const Root = @This();

/// Can `std.zon.stringify` handle a value of this type? Used by the kwev
/// payload `write` override to decide, per ctx field, between serializing
/// the value and emitting an `.unserializable` marker (readers, writers,
/// pointer-bearing user payloads).
fn zonSerializable(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .int, .comptime_int, .float, .comptime_float, .bool, .void, .null, .@"enum", .enum_literal => true,
        .optional => |o| zonSerializable(o.child),
        .array => |a| zonSerializable(a.child),
        .pointer => |p| p.size == .slice and zonSerializable(p.child),
        .@"struct" => |s| blk: {
            for (metac.fieldsOf(s)) |f| {
                if (!zonSerializable(f.type)) break :blk false;
            }
            break :blk true;
        },
        .@"union" => |u| blk: {
            if (u.tag_type == null) break :blk false;
            for (metac.fieldsOf(u)) |f| {
                if (!zonSerializable(f.type)) break :blk false;
            }
            break :blk true;
        },
        else => false,
    };
}

/// The egress route-string grammar (comptime parser).
pub const Route = @import("Route.zig");
/// Bodies, codecs, and streaming (Json/Raw/OneOf, Accept derivation).
pub const codec = @import("codec.zig");
/// The comptime route model (route forms, validation, RouteBase).
pub const routes = @import("routes.zig");
/// The transport vtable (swap the wire out in tests/recordings).
pub const transport = @import("transport.zig");
/// The real transport: one shared std.http.Client per driver.
pub const StdTransport = @import("std_transport.zig").StdTransport;
/// KWRC v4 ops of outbound calls (`request`, `response`, `error`).
pub const recording = @import("recording.zig");
/// A transport recording each call it passes on (`Config.recording_dir`).
pub const RecordingTransport = @import("recording_transport.zig").RecordingTransport;
/// The KWSPEC test client: every call goes to a test harness as KWRC v4
/// records (`-Dtest-client`; the fd convention is in its file).
pub const test_transport = @import("test_transport.zig");
pub const TestTransport = @import("test_transport.zig").TestTransport;
/// URL + query assembly ([param] via the core Resolver).
pub const url = @import("url.zig");
/// The one shared request engine (async dispatch + sync invoke).
pub const engine = @import("engine.zig");
/// The async-path error surface.
pub const error_handler = @import("error_handler.zig");
/// PROVIDE caching (Provided(T), cache containers, injection facade).
pub const provide = @import("provide.zig");
/// Default DI wiring (config + transport + route context per driver).
pub const default = @import("default.zig");

pub const Provided = provide.Provided;
pub const defaultFor = default.defaultFor;

pub const Config = @import("config.zig").Config;
pub const Header = @import("request.zig").Header;
pub const StreamBody = @import("request.zig").StreamBody;
pub const Request = @import("request.zig").Request;
pub const Override = @import("request.zig").Override;
pub const Json = codec.Json;
pub const Raw = codec.Raw;
pub const OneOf = codec.OneOf;
pub const HeaderView = codec.HeaderView;
pub const Transport = transport.Transport;
pub const ErrorPhase = error_handler.Phase;
pub const DefaultErrorHandler = error_handler.DefaultErrorHandler;

pub const CapabilityType = routes.CapabilityType;
pub const Capability = routes.Capability;
pub const RouteBase = routes.RouteBase;
pub const Meta = routes.Meta;

/// Parse a container's `pub const` declarations into egress routes.
///
/// - A declaration whose value is a *struct type* is an operation route.
/// - A declaration whose type is anything else (value `undefined`) is a
///   simple route: the declared type IS the expected 2xx response schema.
/// - Declarations that don't look like route strings (helper types, shared
///   schemas) are skipped.
/// - `pub fn` route declarations are a compile error: egress routes are
///   const declarations, not handlers.
pub fn From(comptime Container: type, comptime Context: type) []const type {
    comptime {
        @setEvalBranchQuota(std.meta.declarations(Container).len * 400 + 4000);
        var rts: []const type = &.{};
        for (std.meta.declarations(Container)) |d| {
            if (!Route.looksLikeRoute(d)) continue;
            const parsed = Route.parse(d);
            const decl = @field(Container, d);
            const T = @TypeOf(decl);
            if (T == type) {
                rts = rts ++ .{routes.OperationRoute(parsed, decl, Context)};
            } else if (@typeInfo(T) == .@"fn") {
                @compileError("egress route '" ++ d ++
                    "' must be a const declaration (simple form: `pub const \"...\": Schema = undefined;`, " ++
                    "operation form: `pub const \"...\" = struct { ... };`), not a fn");
            } else {
                rts = rts ++ .{routes.SimpleRoute(parsed, T, Context)};
            }
        }
        return rts;
    }
}

pub const Driver = shared.DriverBuilder(DriverBuilder, true);

pub fn DriverBuilder(
    comptime driver_key: @EnumLiteral(),
    comptime config: []const u8,
    comptime listen: bool,
    comptime _jobs: comptime_int,
    comptime _Routes: []const type,
    comptime ErrorHandler: type,
) *const fn (comptime u12) type {
    if (!listen) {
        @compileError("the egress HTTP driver runs a dedicated request pool: declare .listen(true) and .jobs(n >= 1)");
    }
    const EH = if (@typeInfo(ErrorHandler) == .@"struct" and @hasDecl(ErrorHandler, "onError"))
        ErrorHandler
    else
        error_handler.DefaultErrorHandler;
    const H = struct {
        pub fn HttpClientHandler(comptime block_start: u12) type {
            return struct {
                pub const ConfigType = Root.Config;
                pub const config_path = config;
                pub const jobs = _jobs;
                pub const key = driver_key;
                pub const kind = Root.kind;
                pub const Routes = _Routes;
                pub const RouteKeys = shared.EnumerateRoutes(Routes);
                pub const CallContext = shared.UniteCallContext(Routes);
                pub const Dependencies = shared.MergeDeps(Routes, &.{ *PersistentAllocator, *ConfigType });
                pub const map = shared.RouteMap(Routes);

                const ProvideSchemas: []const type = blk: {
                    var s: []const type = &.{};
                    for (Routes) |R| {
                        if (R.meta.provide) {
                            const Schema = R.Handler.model.ResponseSchema;
                            for (s) |seen| {
                                if (seen == Schema)
                                    @compileError("two PROVIDE routes in driver '" ++ @tagName(driver_key) ++
                                        "' share the schema type '" ++ @typeName(Schema) ++
                                        "'; Provided(T) injection would be ambiguous");
                            }
                            s = s ++ .{Schema};
                        }
                    }
                    break :blk s;
                };

                /// One cache container + `Provided(T)` injection facade per
                /// PROVIDE route; auto-applied at `.all` by the DepHub.
                pub const DependencyContext = provide.ProvideAll(driver_key, ProvideSchemas);

                pub const EventType = enum(u12) {
                    call = block_start,
                };

                /// The `.call` payload, wrapped so kwev's recorder gets a
                /// `write` override (the house pattern — see http's
                /// RequestData, amqp's ConsumeData): `CallContext` is a
                /// @Type-generated union that cannot carry decls, and route
                /// contexts may hold things ZON cannot serialize (readers,
                /// writers, pointer-bearing user payloads). The override is
                /// field-granular: serializable ctx fields land in the
                /// record verbatim, the rest become `.unserializable`
                /// markers — never an opaque stub for the whole payload.
                pub const CallPayload = struct {
                    data: CallContext,
                    /// Set on records relayed by a sync `invoke` for its wire
                    /// hop: the args live in the caller's (often request-
                    /// scoped) memory and are gone by the time the record is
                    /// written asynchronously, so `write` emits only the
                    /// comptime-static route id for them.
                    invoked: bool = false,
                    /// The whole record of a call that was made, written while
                    /// its arguments were still there. Owned by the record.
                    text: ?[]const u8 = null,

                    pub fn write(self: CallPayload, w: *std.Io.Writer) !void {
                        if (self.text) |t| return w.writeAll(t);
                        try self.writeRoute(w);
                        try w.writeAll(" }");
                    }

                    /// `write` up to the closing brace.
                    fn writeRoute(self: CallPayload, w: *std.Io.Writer) !void {
                        if (comptime Routes.len == 0) {
                            try w.writeAll(".{ .type = .HttpClientCall");
                            return;
                        }
                        switch (self.data) {
                            inline else => |rctx, tag| {
                                const R = comptime Routes[@backingInt(tag)];
                                try w.writeAll(".{ .route = \"");
                                try w.writeAll(R.id);
                                try w.writeAll("\"");
                                if (self.invoked) {
                                    try w.writeAll(", .invoked = true");
                                    return;
                                }
                                inline for (metac.fields(@TypeOf(rctx))) |f| {
                                    try w.writeAll(", ." ++ f.name ++ " = ");
                                    if (comptime zonSerializable(f.type)) {
                                        try std.zon.stringify.serializeArbitraryDepth(
                                            @field(rctx, f.name),
                                            .{ .whitespace = false, .emit_default_optional_fields = false },
                                            w,
                                        );
                                    } else {
                                        try w.writeAll(".unserializable");
                                    }
                                }
                            },
                        }
                    }
                };

                pub const EventValues = union(EventType) {
                    call: CallPayload,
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

                        /// One queued async dispatch: the schedulable payload
                        /// plus the (already stamped) event properties, so
                        /// the pool worker can put the correlation id on the
                        /// wire without needing the event scope.
                        pub const Pending = struct {
                            data: CallContext,
                            properties: EventProperties,
                        };

                        queue: ?*MPMCQueue(E) = null,
                        io: std.Io,
                        conf: *ConfigType,
                        transport: Transport,
                        req_buf: []Pending,
                        req_occ: []MPMCQueue(Pending).Occupancy,
                        req_queue: MPMCQueue(Pending),
                        alloc: std.mem.Allocator,
                        should_run: bool = true,

                        pub const accepts = server.genAccepts(ET, EventType);

                        pub const Scheduler = struct {
                            parent: *Self,

                            pub fn request(self: @This(), data: CallContext, extra: struct { inj: ?*dep.DepCtx = null }) !void {
                                const value = @unionInit(
                                    EV,
                                    @tagName(key),
                                    .{
                                        .call = .{ .data = data },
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
                                        std.log.err("scheduling a request from a handler without a correlation id (bug)", .{});
                                    }
                                    ev.properties.correlation_id = p.correlation_id;
                                }

                                _ = self.parent.queue.?.tryPush(
                                    self.parent.io,
                                    ev,
                                    std.time.ns_per_ms * 1,
                                ) catch |e| switch (e) {
                                    error.WouldBlock => {
                                        // Egress requests are droppable; a
                                        // full event queue must not take the
                                        // caller down with it.
                                        log.err("event queue full; dropping egress request '{t}'", .{data});
                                        return error.WouldBlock;
                                    },
                                    else => return e,
                                };
                            }

                            pub fn requestLater(self: @This(), data: CallContext, extra: struct { inj: ?*dep.DepCtx = null }) !E {
                                _ = self;
                                const value = @unionInit(
                                    EV,
                                    @tagName(key),
                                    .{
                                        .call = .{ .data = data },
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
                                        std.log.err("scheduling a request from a handler without a correlation id (bug)", .{});
                                    }
                                    // Copy, not hop: the hop happens at dispatch.
                                    ev.properties.correlation_id = p.correlation_id;
                                }

                                return ev;
                            }

                            /// Synchronous call on the current thread: sends,
                            /// waits, runs the matched response handler inline,
                            /// returns its result — typed via the comptime
                            /// route key.
                            ///
                            /// Runs inside the CURRENT event's scope: no
                            /// stamp — mutating the shared properties here
                            /// would orphan anything the outer route already
                            /// scheduled. The outgoing x-correlation-id header
                            /// carries a locally hopped copy instead, and that
                            /// hop is relayed to the recorder as its own
                            /// record (through the internal driver, like
                            /// sqlite's callImmediate) so downstream services'
                            /// traces have a recorded parent span instead of a
                            /// hole.
                            pub fn invoke(
                                self: @This(),
                                comptime tag: std.meta.Tag(CallContext),
                                // @FieldType, not std.meta.TagPayload: the
                                // latter's comptime field scan re-runs per
                                // instantiation and blows the eval-branch
                                // quota once this expands for every route of
                                // a large driver.
                                args: @FieldType(CallContext, @tagName(tag)),
                                extra: struct { inj: *dep.DepCtx },
                            ) anyerror!Routes[@backingInt(tag)].Result {
                                const R = Routes[@backingInt(tag)];
                                const previous_operation = extra.inj.operation;
                                defer extra.inj.operation = previous_operation;
                                server.event.attributeOperation(extra.inj, comptime server.mem.PoolAllocator.Operation.route(client_name, @tagName(Root.kind), @tagName(key), R.id));
                                const props = extra.inj.require(EventProperties) catch EventProperties{};
                                const hopped = if (props.correlation_id.isUnset())
                                    CorrelationID.unset
                                else
                                    props.correlation_id.hop(try extra.inj.require(std.Io), comptime CorrelationID.opHash(client_name, @tagName(key), R.id));
                                // Through R.call, like the async path: any
                                // middleware wrapped around the route
                                // intercepts sync invokes too.
                                var observed = ObservedTransport{ .inner = self.parent.transport };
                                var timed = EventProperties{ .correlation_id = hopped };
                                timed.beginDirect(self.parent.io);
                                const result = R.call(extra.inj, .{
                                    .transport = observed.transport(),
                                    .conf = self.parent.conf,
                                    .ctx = args,
                                    .correlation = hopped,
                                    .mode = .invoke,
                                });
                                // After the call, like sqlite: a failed
                                // exchange still put the hop on the wire, so
                                // it still gets its record. Best-effort — the
                                // caller's result never fails over the relay.
                                if (!hopped.isUnset()) {
                                    timed.finish(self.parent.io, if (result) |_| null else |e| e);
                                    relayRecord(.{
                                        .data = @unionInit(CallContext, @tagName(tag), args),
                                        .invoked = true,
                                    }, timed, &observed, extra.inj);
                                }
                                return result;
                            }
                        };

                        /// Relay the record of a call that was made. Best
                        /// effort: without memory or a relay it is dropped.
                        fn relayRecord(payload: CallPayload, props: EventProperties, observed: *const ObservedTransport, inj: *dep.DepCtx) void {
                            tryRelayRecord(payload, props, observed, inj) catch |e|
                                log.warn("could not relay the record of a call; dropped: {t}", .{e});
                        }

                        fn tryRelayRecord(payload: CallPayload, props: EventProperties, observed: *const ObservedTransport, inj: *dep.DepCtx) !void {
                            const shim = try inj.require(server.scheduler.InternalSchedulerShim);
                            const tagged = try inj.require(TaggedAllocator);
                            const owner = try server.owned.Record.create(try tagged.allocatorFor("record"));
                            errdefer owner.deinit();
                            const arena = owner.arena.allocator();
                            const ev = try arena.create(E);
                            var called = payload;
                            called.text = try describeCall(arena, payload, observed);
                            ev.* = .{
                                .event_data = @unionInit(EV, @tagName(key), .{ .call = called }),
                                .event_type = @field(ET, @tagName(key) ++ "_call"),
                                .properties = props,
                            };
                            if (observed.status) |status| ev.properties.http_status = @backingInt(status);
                            shim.recordIndirect(@ptrCast(ev), .{ .allocator = owner.allocator() });
                        }

                        /// The payload's record, with where the call went.
                        /// `text` already has the route and arguments when the
                        /// call may have outlived them.
                        fn describeCall(arena: std.mem.Allocator, payload: CallPayload, observed: *const ObservedTransport) ![]const u8 {
                            var out = std.Io.Writer.Allocating.init(arena);
                            if (payload.text) |t| try out.writer.writeAll(t) else try payload.writeRoute(&out.writer);
                            if (observed.method) |method| try out.writer.print(", .sent = .{{ .method = .{t}, .url = \"{f}\" }}", .{
                                method, std.zig.fmtString(observed.url()),
                            });
                            try out.writer.writeAll(" }");
                            return out.toOwnedSlice();
                        }

                        pub fn init(io: std.Io, conf: *ConfigType, tagged: TaggedAllocator, tp: Transport) !@This() {
                            const allocator = tagged.allocator();
                            const n = conf.queue_size;
                            const buf = try allocator.alloc(Pending, n);
                            errdefer allocator.free(buf);
                            const occ = try allocator.alloc(MPMCQueue(Pending).Occupancy, n);
                            errdefer allocator.free(occ);
                            return .{
                                .io = io,
                                .conf = conf,
                                .transport = tp,
                                .req_buf = buf,
                                .req_occ = occ,
                                .req_queue = MPMCQueue(Pending).init(buf, occ),
                                .alloc = allocator,
                            };
                        }

                        pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
                            _ = allocator;
                            self.alloc.free(self.req_buf);
                            self.alloc.free(self.req_occ);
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
                            const HandlerSelf = @This();
                            // `Io.Group.concurrent` needs a non-generic function
                            // (it builds an ArgsTuple), so bind the deps type here.
                            const Runner = struct {
                                fn run(s: *HandlerSelf, d: @TypeOf(deps), a: std.mem.Allocator) void {
                                    s.watchInner(d, a);
                                }
                            };
                            // Long-lived worker loops: always `concurrent`, never `async`.
                            for (0..jobs) |_| {
                                try group.concurrent(io, Runner.run, .{ self, deps, allocator.allocator() });
                            }
                        }

                        fn watchInner(self: *@This(), deps: anytype, allocator: std.mem.Allocator) void {
                            while (@atomicLoad(bool, &self.should_run, .acquire)) {
                                const pending = self.req_queue.tryPop(self.io, 250 * std.time.ns_per_ms) orelse continue;
                                var sc = dep.scope(deps, key, allocator) catch |e| {
                                    log.err(
                                        "[{s},{d}] failed to actualize scoped context: {t}; egress request dropped",
                                        .{ @tagName(key), std.Thread.getCurrentId(), e },
                                    );
                                    // A canceled sleep means the server is tearing down: leave the loop.
                                    self.io.sleep(.fromMilliseconds(500), .awake) catch return;
                                    continue;
                                };
                                defer sc.deinit();
                                const inj: *dep.DepCtx = &sc.ctx;
                                self.dispatchPooled(pending, inj);
                            }
                        }

                        const RouteText = struct { text: []const u8, owner: std.mem.Allocator };

                        fn describeRoute(inj: *dep.DepCtx, payload: CallPayload) !RouteText {
                            const owner = try (try inj.require(TaggedAllocator)).allocatorFor("record");
                            var out = std.Io.Writer.Allocating.init(owner);
                            errdefer out.deinit();
                            try payload.writeRoute(&out.writer);
                            return .{ .text = try out.toOwnedSlice(), .owner = owner };
                        }

                        /// One pool iteration's dispatch. Public for tests
                        /// (they drive the pool by hand instead of spawning
                        /// threads).
                        pub fn dispatchPooled(self: *@This(), pending: Pending, inj: *dep.DepCtx) void {
                            if (comptime Routes.len == 0) return;
                            // The pool scope has no event of its own; carry
                            // the originating event's stamped properties so
                            // follow-up work continues the trace.
                            inj.clearOperation();
                            const props = inj.require(*server.event.Properties) catch |e| {
                                log.err("[{s}] pool scope lacks event properties: {t}; egress response dropped", .{ @tagName(key), e });
                                return;
                            };
                            props.* = pending.properties;
                            // The call starts here. It has waited since it
                            // was first queued, for a consumer and the pool.
                            props.begin(self.io);
                            var observed = ObservedTransport{ .inner = self.transport };
                            switch (pending.data) {
                                inline else => |rctx, tag| {
                                    const R = comptime Routes[@backingInt(tag)];
                                    server.event.attributeOperation(inj, comptime server.mem.PoolAllocator.Operation.route(client_name, @tagName(Root.kind), @tagName(key), R.id));
                                    // Before the call: its handlers may free
                                    // what the arguments point at.
                                    const text = describeRoute(inj, .{ .data = pending.data }) catch |e| none: {
                                        log.warn("{s}: no memory for the arguments in the call's record: {t}", .{ R.id, e });
                                        break :none null;
                                    };
                                    defer if (text) |t| t.owner.free(t.text);
                                    var failure: ?anyerror = null;
                                    // `props` belongs to the scope, which the
                                    // route may have changed.
                                    var timed = props.*;
                                    defer {
                                        timed.finish(self.io, failure);
                                        relayRecord(.{
                                            .data = pending.data,
                                            .invoked = text == null,
                                            .text = if (text) |t| t.text else null,
                                        }, timed, &observed, inj);
                                    }
                                    _ = R.call(inj, .{
                                        .transport = observed.transport(),
                                        .conf = self.conf,
                                        .ctx = rctx,
                                        .correlation = pending.properties.correlation_id,
                                    }) catch |e| {
                                        failure = switch (e) {
                                            // The route's `failed` consumed it.
                                            error.HandledTransportFailure => observed.err orelse e,
                                            error.RequestCancelled => error.Canceled,
                                            // A success nobody was interested in.
                                            error.UnroutedSuccess => null,
                                            else => e,
                                        };
                                        if (error_handler.phaseOf(e)) |phase| {
                                            EH.onError(R.id, phase, e, inj);
                                        } else {
                                            log.debug("{s}: {t} (signalling, dropped)", .{ R.id, e });
                                        }
                                    };
                                },
                            }
                        }

                        pub fn stop(self: *@This()) void {
                            @atomicStore(bool, &self.should_run, false, .release);
                        }

                        pub fn handle(self: *@This(), comptime ehint: ET, event: E, inj: *dep.DepCtx) anyerror!void {
                            const et: EventType = comptime @fromBackingInt(@intCast(@backingInt(ehint)));
                            const ev: EventValues = @field(event.event_data, @tagName(key));

                            switch (et) {
                                inline .call => {
                                    if (comptime Routes.len == 0) return;
                                    switch (ev.call.data) {
                                        inline else => |_, tag| {
                                            const R = comptime Routes[@backingInt(tag)];
                                            // Stamp here, in the event's own
                                            // scope, so the kwev record
                                            // carries the route hop; the pool
                                            // worker gets a copy.
                                            var props = try server.event.stampRoute(inj, client_name, @tagName(Root.kind), @tagName(key), R.id);
                                            // Its queueing counts from the event's.
                                            props.timing.enqueued = props.timing.enqueued orelse props.timing.picked_up;
                                            const scoped = try inj.require(*EventProperties);
                                            _ = self.req_queue.tryPush(self.io, .{
                                                .data = ev.call.data,
                                                .properties = props,
                                            }, std.time.ns_per_ms) catch |e| switch (e) {
                                                error.WouldBlock => {
                                                    scoped.err = @errorName(error.QueueFull);
                                                    EH.onError(R.id, .queue_full, e, inj);
                                                    return;
                                                },
                                                else => return e,
                                            };
                                            // Nothing has been sent yet: the pool
                                            // relays the record once it has.
                                            scoped.recorded_by_driver = true;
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

    return H.HttpClientHandler;
}

/// A shim for the egress scheduler over a specific set of routes.
/// Can be used by libraries to access the scheduler since the final type
/// is not known until the end-user's application is constructed (the driver
/// key — and thus `Scheduler(.key)` — is app-chosen).
/// FIXME: This does not belong here (same as the amqp trio).
pub fn ClientSchedulerShim(comptime Routes: []const type) type {
    const ShimCC = shared.UniteCallContext(Routes);

    return struct {
        pub const CallContext = ShimCC;
        pub const RequestExtra = struct { inj: ?*dep.DepCtx = null };

        _requestFn: *const fn (*anyopaque, ShimCC, RequestExtra) anyerror!void,
        _ctx: *anyopaque,

        pub fn request(self: @This(), data: ShimCC, extra: RequestExtra) !void {
            return self._requestFn(self._ctx, data, extra);
        }
    };
}

/// Bind a real scheduler to a shim.
/// FIXME: This does not belong here.
pub fn SchedulerBridge(comptime Shim: type, comptime RealScheduler: type) type {
    // Extract the real CallContext type from the Scheduler's request method signature.
    const RealCallContext = metac.params(@TypeOf(RealScheduler.request))[1].type.?;

    return struct {
        real: RealScheduler,

        fn requestImpl(ctx: *anyopaque, data: Shim.CallContext, extra: Shim.RequestExtra) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (data) {
                inline else => |val, tag| {
                    try self.real.request(
                        @unionInit(RealCallContext, @tagName(tag), val),
                        .{ .inj = extra.inj },
                    );
                },
            }
        }

        pub fn toShim(self: *@This()) Shim {
            return .{ ._requestFn = &requestImpl, ._ctx = @ptrCast(self) };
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
        .new(.http_client)
        .config("driver.http_client")
        .listen(true)
        .jobs(1)
        .routes(&.{})
        .build();

    @import("kw-core").driver.AssertDriver(Drv, .http_client);
}

// ---------------------------------------------------------------------------
// Comptime self-checks and test fixtures
// ---------------------------------------------------------------------------

const TestSchema = struct { ok: bool };

const TestContext = struct {
    client: struct {
        id: []const u8,
        /// Spread-parameter fixture: a runtime-configured path shape.
        prefix: []const u8 = "realms/x/.well-known/config",
    },
};

var observed_ok: ?bool = null;
var observed_status: ?std.http.Status = null;
var observed_failed: ?anyerror = null;
/// `upload`'s `ok`: it streams the body into the first `stream_room` bytes.
var observed_stream: [64]u8 = undefined;
var stream_room: usize = observed_stream.len;
var observed_stream_len: usize = 0;
var observed_stream_result: ?(std.Io.Reader.StreamRemainingError!usize) = null;

const TestRoutes = struct {
    // Helper declarations must be skipped by From.
    pub const Helper = struct { irrelevant: u8 };
    pub const NotARoute: u32 = 7;

    pub const @"GET /api/index @index": TestSchema = undefined;
    pub const @"PROVIDE GET /api/users @users": TestSchema = undefined;
    pub const @"GET /api/clients/[client.id]/profile @profile": TestSchema = undefined;

    pub const @"GET /repos/{owner}/{id} @getThing" = struct {
        pub const Ctx = struct {
            captures: struct { owner: []const u8, id: u64 },
            query: struct { verbose: bool = false } = .{},
        };

        pub fn request(ctx: Ctx) void {
            _ = ctx;
        }

        pub fn ok(ctx: struct { body: TestSchema, captures: struct { owner: []const u8, id: u64 } }) u64 {
            observed_ok = ctx.body.ok;
            return ctx.captures.id;
        }

        pub fn not_found(ctx: struct { status: std.http.Status }) void {
            observed_status = ctx.status;
        }

        pub fn client_error(ctx: struct { status: std.http.Status }) void {
            observed_status = ctx.status;
        }

        pub fn failed(ctx: struct { err: anyerror, attempts: u32 }) void {
            _ = ctx.attempts;
            observed_failed = ctx.err;
        }
    };

    pub const @"POST! /api/audit @audit" = struct {
        pub const Ctx = struct { body: TestSchema };

        pub fn request(ctx: Ctx) TestSchema {
            return ctx.body;
        }

        pub fn success(ctx: struct {}) void {
            _ = ctx;
        }
    };

    /// Spread segment: the path shape lives in the route context.
    pub const @"GET /[...client.prefix] @discovery": TestSchema = undefined;

    /// A ctx carrying something ZON cannot serialize (kwev write fixture).
    /// Its `ok` streams the raw response body (recording fixture).
    pub const @"POST /upload @upload" = struct {
        pub const Ctx = struct { body: *std.Io.Reader };

        pub fn request(ctx: Ctx) *std.Io.Reader {
            return ctx.body;
        }

        pub fn ok(ctx: struct { body: *std.Io.Reader }) void {
            var sink = std.Io.Writer.fixed(observed_stream[0..stream_room]);
            observed_stream_result = ctx.body.streamRemaining(&sink);
            observed_stream_len = sink.end;
        }
    };

    /// Sends a credential, marked secret (recording-redaction fixture).
    pub const @"GET /api/me @me" = struct {
        pub const Ctx = struct {};

        pub fn request(ctx: Ctx) Request(Ctx, void) {
            _ = ctx;
            return .{ .headers = &.{
                .{ .name = "Authorization", .value = "Bearer " ++ test_secret_token, .secret = true },
                .{ .name = "x-trace", .value = "visible" },
            } };
        }

        // `success`, not `ok`: a status-named handler costs `From` more
        // comptime branches than this fixture container's quota leaves.
        pub fn success(ctx: struct { body: TestSchema }) bool {
            return ctx.body.ok;
        }
    };
};

const test_secret_token = "MARKER-SECRET-TOKEN-7f3a";

comptime {
    const core = @import("kw-core");

    const Rts = From(TestRoutes, TestContext);
    if (Rts.len != 8) @compileError("BUG: expected 8 parsed routes (helpers must be skipped)");

    const R1 = Rts[0];
    R1.requires(.name);
    R1.requires(.method);
    R1.requires(.path);
    if (R1.satisfies(.nothing)) @compileError("BUG: Incorrect constraint return");
    const R2 = R1.mod(.{ .name = "new" });
    if (!std.mem.eql(u8, R2.query(.name), "new")) @compileError("BUG: Wrong name - " ++ R2.query(.name));
    if (R2.query(.method) != .GET) @compileError("BUG: Wrong method");

    // Metadata invariants: swap/wrap/mod thread md; withMeta replaces.
    const Md = R1.withMeta(.{@as(u32, 7)});
    if (Md.getMeta(u32) == null) @compileError("BUG: withMeta lost the entry");
    if (Md.mod(.{ .name = "x" }).getMeta(u32) == null) @compileError("BUG: mod dropped metadata");

    // Simple routes: Result is the schema; empty CallContext.
    if (R1.Result != TestSchema) @compileError("BUG: simple route Result must be the declared schema");
    if (metac.fields(R1.CallContext).len != 0) @compileError("BUG: simple route CallContext must be empty");
    if (!R1.meta.provide and Rts[1].meta.provide) {} else @compileError("BUG: provide flags wrong");

    // Operation route: ResultOf union over response handlers (failed excluded).
    const Op = Rts[3];
    if (!std.mem.eql(u8, Op.id, "getThing")) @compileError("BUG: wrong operation id: " ++ Op.id);
    const ResultTags = metac.fields(std.meta.Tag(Op.Result));
    if (ResultTags.len != 3) @compileError("BUG: expected 3 ResultOf members (failed excluded)");
    if (@FieldType(Op.Result, "ok") != u64) @compileError("BUG: ok payload must be u64");
    if (@FieldType(Op.Result, "not_found") != void) @compileError("BUG: not_found payload must be void");

    // norecord flag reaches meta (it keeps the route out of KWRC
    // recordings; kwev is never skippable).
    if (!Rts[4].meta.norecord) @compileError("BUG: norecord flag lost");
    if (Rts[4].meta.PayloadOut != TestSchema) @compileError("BUG: PayloadOut must be the request body type");

    const Drv = Driver
        .new(.http_client)
        .config("driver.http_client")
        .listen(true)
        .jobs(1)
        .routes(Rts)
        .build();

    const Ds = core.driver.Drivers.new().client(.{ .name = "test" }).registerHandler(Drv);

    const ET = Ds.EventList();
    const EV = Ds.EventValues();
    const E = Event(ET, EV);

    _ = Ds.Handlers(ET, EV)[0];
    const Sch = Ds.SchedulerMap();
    const RealSched = Sch(.http_client);

    // Scheduler shim/bridge.
    const Shim = ClientSchedulerShim(Rts);
    _ = &Shim.request;
    const Bridge = SchedulerBridge(Shim, RealSched);
    _ = &Bridge.requestImpl;
    _ = &Bridge.toShim;
    const BSC = BridgeShimCtx(Shim, RealSched);
    _ = &BSC.shimSchedulerFac;

    _ = E;
}

test "routing table precedence: direct -> class -> err -> any" {
    const Rts = comptime From(TestRoutes, TestContext);
    const Op = Rts[3];
    const table = Op.Handler.model.table;

    // shapes order: ok, not_found, client_error, failed (declaration order).
    try std.testing.expectEqual(@as(?usize, 0), table.route(.ok));
    try std.testing.expectEqual(@as(?usize, 1), table.route(.not_found));
    // Unlisted 4xx falls to the class handler.
    try std.testing.expectEqual(@as(?usize, 2), table.route(.bad_request));
    // 5xx has no class/err/any handler here.
    try std.testing.expectEqual(@as(?usize, null), table.route(.internal_server_error));
    // Unlisted 2xx: no success handler on this route.
    try std.testing.expectEqual(@as(?usize, null), table.route(.created));
}

test "accept derivation from declared handler bodies" {
    const Rts = comptime From(TestRoutes, TestContext);
    try std.testing.expectEqualStrings("application/json", Rts[3].Handler.model.accept);
    try std.testing.expectEqualStrings("application/json", Rts[0].Handler.model.accept);
}

test "meta surfaces the path template" {
    const Rts = comptime From(TestRoutes, TestContext);
    try std.testing.expectEqualStrings("/repos/{owner}/{id}", Rts[3].meta.path);
    try std.testing.expectEqualStrings("/api/clients/[client.id]/profile", Rts[2].meta.path);
    try std.testing.expectEqual(std.http.Method.POST, Rts[4].meta.method);
}

// ---------------------------------------------------------------------------
// Driver pipeline tests: canned transport, hand-driven pool.
// ---------------------------------------------------------------------------

const CannedTransport = struct {
    status: std.http.Status = .ok,
    body: []const u8 = "",
    content_type: []const u8 = "application/json",
    /// When set, open() fails with this error (transport-failure paths).
    fail_with: ?anyerror = null,
    /// When set, reading the response body fails.
    fail_body: bool = false,
    /// Observability for assertions.
    last_url: [256]u8 = undefined,
    last_url_len: usize = 0,
    last_body: ?std.meta.Tag(transport.BodyPlan) = null,
    /// A streamed body, read whole on open as StdTransport sends one.
    streamed: [64]u8 = undefined,
    streamed_len: usize = 0,
    /// Exchanges released so far.
    released: usize = 0,

    fn countRelease(ctx: *anyopaque) void {
        const self: *CannedTransport = @ptrCast(@alignCast(ctx));
        self.released += 1;
    }

    fn open(ptr: *anyopaque, wire: transport.Wire, allocator: std.mem.Allocator) anyerror!transport.Exchange {
        const self: *CannedTransport = @ptrCast(@alignCast(ptr));
        if (self.fail_with) |e| return e;
        const n = @min(wire.url.len, self.last_url.len);
        @memcpy(self.last_url[0..n], wire.url[0..n]);
        self.last_url_len = n;
        self.last_body = std.meta.activeTag(wire.body);
        if (wire.body == .stream) {
            var sink = std.Io.Writer.fixed(&self.streamed);
            self.streamed_len = wire.body.stream.reader.streamRemaining(&sink) catch return error.StreamBodyFailed;
        }

        const reader = try allocator.create(std.Io.Reader);
        reader.* = if (self.fail_body) std.Io.Reader.failing else std.Io.Reader.fixed(self.body);
        const headers = try allocator.alloc(Header, 1);
        headers[0] = .{ .name = "content-type", .value = self.content_type };
        return .{
            .status = self.status,
            .headers = headers,
            .reader = reader,
            .ctx = ptr,
            .release_fn = countRelease,
        };
    }

    fn asTransport(self: *CannedTransport) Transport {
        return .{ .ptr = self, .vtable = &.{ .open = open } };
    }
};

var test_eh_hits: usize = 0;
var test_eh_phase: ?ErrorPhase = null;
var test_eh_err: ?anyerror = null;

const TestEH = struct {
    pub fn onError(route_id: []const u8, phase: ErrorPhase, err: anyerror, inj: *dep.DepCtx) void {
        _ = route_id;
        _ = inj;
        test_eh_hits += 1;
        test_eh_phase = phase;
        test_eh_err = err;
    }
};

var test_wrap_hits: usize = 0;

/// A minimal egress middleware: counts every call and passes through. The
/// wrap contract is the handful of decls RouteBase names — CallContext,
/// Dependencies, Result, form, meta, model, name, call — never the engine
/// internals (those ride the innermost factory's closure).
fn CountingWrap(comptime InnerFac: anytype) type {
    return struct {
        pub fn make(comptime Base: type) type {
            const Inner = InnerFac(Base);
            return struct {
                pub const CallContext = Inner.CallContext;
                pub const Dependencies = Inner.Dependencies;
                pub const Result = Inner.Result;
                pub const form = Inner.form;
                pub const meta = Inner.meta;
                pub const model = Inner.model;
                pub const name = Inner.name;

                pub fn call(inj: *dep.DepCtx, bound: routes.Bound(CallContext)) anyerror!Result {
                    test_wrap_hits += 1;
                    return Inner.call(inj, bound);
                }
            };
        }
    };
}

/// The test route list, with the getThing operation route wrapped — every
/// path through it (async dispatch AND sync invoke) must cross the wrap.
const TestRts: []const type = blk: {
    const base = From(TestRoutes, TestContext);
    var rts: [base.len]type = undefined;
    for (base, 0..) |R, i| rts[i] = R;
    rts[3] = base[3].wrap(CountingWrap);
    const frozen = rts;
    break :blk &frozen;
};

// The queued-path scheduler bodies are only compiled when instantiated; these
// tests also pin the `event_type` lookup against the GLOBAL event enum (the
// `<key>_call` prefixed form) so it can never silently rot again.
const TestDriver = Driver
    .new(.http_client)
    .config("driver.http_client")
    .listen(true)
    .jobs(1)
    .routes(TestRts)
    .error_handler(TestEH)
    .build();

const TestRegistry = @import("kw-core").driver.Drivers.new().client(.{ .name = "test" }).registerHandler(TestDriver);
const TestET = TestRegistry.EventList();
const TestEV = TestRegistry.EventValues();
const TestHandler = TestRegistry.Handlers(TestET, TestEV)[1];
const TestEvent = Event(TestET, TestEV);

var test_conf = Config{ .base_uri = "http://upstream.test", .queue_size = 4 };
var test_persistent = server.mem.PersistentAllocator.init(std.testing.io, std.heap.page_allocator);
fn testTagged() TaggedAllocator {
    return test_persistent.suballocator("test") catch unreachable;
}

/// Minimal injector fixture: a blank hub over the test registry with one
/// static context providing the scope arena, an allocator, the route
/// context, and mutable event Properties (for stampRoute).
const TestInjector = struct {
    const HubConfig = struct {};

    const Ctx = struct {
        scoped: server.mem.ScopedAllocator,
        persistent: server.mem.PersistentAllocator,
        props: EventProperties = .{},
        io: std.Io = std.testing.io,
        route_ctx: TestContext = .{ .client = .{ .id = "client-1" } },
        user: server.schema.UserInfo,
        pool: server.mem.PoolAllocator,
        // Body arena (normally scoped via defaultFor; static here — the
        // fixture's backing arena reclaims it wholesale).
        req_arena: engine.RequestArena = .{},
        // The internal driver's record relay, faked so invoke's hop-record
        // relay lands somewhere observable (test_relayed).
        internal_shim: server.scheduler.InternalSchedulerShim = undefined,

        pub fn routeAllocator(self: *Ctx) !TaggedAllocator {
            return self.persistent.suballocator("test:route");
        }
    };

    const Builder = TestRegistry.drivers[1];

    const Hub = @TypeOf(dep.DependencyContainer(HubConfig)
        .newBlank(std.testing.io, TestRegistry, @as(TaggedAllocator, undefined))
        .static(.all, @as(*Ctx, undefined))
        .with(.all, Builder.DependencyContext, @as(TaggedAllocator, undefined)));

    ctx: Ctx,
    hub: Hub,
    cm: dep.DepCtx = undefined,

    fn init(self: *TestInjector, arena: std.mem.Allocator) !void {
        self.ctx = .{
            .scoped = .{ .value = arena },
            .persistent = .init(std.testing.io, arena),
            .user = .{ .hostname = "test", .username = "test", .id = "test", .allocator = arena },
            .pool = server.mem.PoolAllocator.init(std.testing.io, arena),
            .internal_shim = FakeInternalShim.shim(),
        };
        self.hub = dep.DependencyContainer(HubConfig)
            .newBlank(std.testing.io, TestRegistry, try self.ctx.persistent.suballocator("test"))
            .static(.all, &self.ctx)
            .with(.all, Builder.DependencyContext, try self.ctx.persistent.suballocator("test"));
        self.cm = try self.hub.compile(.http_client, .scoped, arena);
        try self.hub.prepare(&self.cm, .http_client, .scoped, arena);
        try self.hub.actualize(.http_client, .scoped, &self.cm);
    }
};

/// The event most recently relayed through the fake internal shim's
/// record path (invoke hop records land here).
var test_relayed: ?TestEvent = null;
var test_relayed_buf: [1024]u8 = undefined;
var test_relayed_text: []const u8 = "";

const FakeInternalShim = struct {
    var token: u8 = 0;

    fn shutdownImpl(_: *anyopaque, _: server.scheduler.InternalSchedulerShim.ShutdownExtra) anyerror!void {}

    fn enqueueIndirectImpl(_: *anyopaque, ptr: *anyopaque, extra: server.scheduler.InternalSchedulerShim.EnqueueExtra) void {
        const ev: *TestEvent = @ptrCast(@alignCast(ptr));
        extra.allocator.destroy(ev);
    }

    fn recordIndirectImpl(_: *anyopaque, ptr: *anyopaque, extra: server.scheduler.InternalSchedulerShim.EnqueueExtra) void {
        const ev: *TestEvent = @ptrCast(@alignCast(ptr));
        test_relayed = ev.*;
        // Its record, while the event's memory is there.
        var w = std.Io.Writer.fixed(&test_relayed_buf);
        @field(ev.event_data, "http_client").call.write(&w) catch unreachable;
        test_relayed_text = w.buffered();
        extra.allocator.destroy(ev);
    }

    fn shim() server.scheduler.InternalSchedulerShim {
        return .{
            ._shutdownFn = &shutdownImpl,
            ._enqueueIndirectFn = &enqueueIndirectImpl,
            ._recordIndirectFn = &recordIndirectImpl,
            ._ctx = @ptrCast(&token),
        };
    }
};

fn resetObservations() void {
    observed_ok = null;
    observed_status = null;
    observed_failed = null;
    test_eh_hits = 0;
    test_eh_phase = null;
    test_relayed = null;
    stream_room = observed_stream.len;
    observed_stream_len = 0;
    observed_stream_result = null;
}

test "request pushes onto the bound queue with the driver-prefixed event type" {
    var canned = CannedTransport{};
    var h = try TestHandler.init(std.testing.io, &test_conf, testTagged(), canned.asTransport());
    defer h.deinit(std.testing.allocator);

    var buf: [4]TestEvent = undefined;
    var occ: [4]MPMCQueue(TestEvent).Occupancy = undefined;
    var q = MPMCQueue(TestEvent).init(&buf, &occ);
    h.bind(&q);

    try h.scheduler().request(.{ .index = .{} }, .{});
    const popped = q.tryPop(std.testing.io, std.time.ns_per_ms).?;
    try std.testing.expectEqual(@field(TestET, "http_client_call"), popped.event_type);
    const data = @field(popped.event_data, "http_client");
    try std.testing.expect(data.call.data == .index);
}

test "requestLater builds the event without queueing" {
    var canned = CannedTransport{};
    var h = try TestHandler.init(std.testing.io, &test_conf, testTagged(), canned.asTransport());
    defer h.deinit(std.testing.allocator);

    const ev = try h.scheduler().requestLater(.{ .getThing = .{
        .captures = .{ .owner = "kalelzar", .id = 42 },
    } }, .{});
    try std.testing.expectEqual(@field(TestET, "http_client_call"), ev.event_type);
    const data = @field(ev.event_data, "http_client");
    try std.testing.expect(data.call.data == .getThing);
    try std.testing.expectEqual(@as(u64, 42), data.call.data.getThing.captures.id);
}

test "handle stamps and queues; dispatchPooled runs the matched handler" {
    resetObservations();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ti: TestInjector = undefined;
    try ti.init(arena.allocator());
    defer ti.ctx.persistent.deinit();

    var canned = CannedTransport{ .status = .ok, .body = "{\"ok\":true}" };
    var h = try TestHandler.init(std.testing.io, &test_conf, testTagged(), canned.asTransport());
    defer h.deinit(std.testing.allocator);

    var buf: [4]TestEvent = undefined;
    var occ: [4]MPMCQueue(TestEvent).Occupancy = undefined;
    var q = MPMCQueue(TestEvent).init(&buf, &occ);
    h.bind(&q);

    try h.scheduler().request(.{ .getThing = .{
        .captures = .{ .owner = "kalelzar", .id = 7 },
    } }, .{});
    const ev = q.tryPop(std.testing.io, std.time.ns_per_ms).?;
    try h.handle(@field(TestET, "http_client_call"), ev, &ti.cm);

    const pending = h.req_queue.tryPop(std.testing.io, std.time.ns_per_ms).?;
    // handle() stamped a fresh root (props were unset).
    try std.testing.expect(!pending.properties.correlation_id.isUnset());

    // The response worker has its own newly leased scoped block.
    ti.ctx.scoped.value = try ti.ctx.pool.suballocator();
    h.dispatchPooled(pending, &ti.cm);
    try ti.ctx.pool.reset(ti.ctx.scoped.value);
    if (@import("build_config").enable_metrics) {
        const operation = comptime server.mem.PoolAllocator.Operation.route("test", "http_client", "http_client", "getThing");
        const usage = ti.ctx.pool.metrics.routes.get(operation.tag).?;
        try std.testing.expectEqualStrings(operation.name, usage.name);
        try std.testing.expectEqual(1, usage.count);
        try std.testing.expect(usage.total_bytes > 0);
    }
    try std.testing.expectEqual(@as(?bool, true), observed_ok);
    try std.testing.expectEqual(@as(usize, 0), test_eh_hits);
    // URL was built from base_uri + captures + the query defaults (only
    // `?T = null` fields are omitted; defaulted non-optionals serialize).
    try std.testing.expectEqualStrings(
        "http://upstream.test/repos/kalelzar/7?verbose=false",
        canned.last_url[0..canned.last_url_len],
    );
}

test "runtime routing: unlisted 4xx falls to the class handler" {
    resetObservations();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ti: TestInjector = undefined;
    try ti.init(arena.allocator());
    defer ti.ctx.persistent.deinit();

    var canned = CannedTransport{ .status = .teapot, .body = "{}" };
    var h = try TestHandler.init(std.testing.io, &test_conf, testTagged(), canned.asTransport());
    defer h.deinit(std.testing.allocator);

    h.dispatchPooled(.{ .data = .{ .getThing = .{
        .captures = .{ .owner = "x", .id = 1 },
    } }, .properties = .{} }, &ti.cm);
    try std.testing.expectEqual(@as(?std.http.Status, .teapot), observed_status);
    try std.testing.expectEqual(@as(usize, 0), test_eh_hits);
}

test "transport failure runs the failed handler and stays silent" {
    resetObservations();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ti: TestInjector = undefined;
    try ti.init(arena.allocator());
    defer ti.ctx.persistent.deinit();

    var canned = CannedTransport{ .fail_with = error.ConnectionRefused };
    var h = try TestHandler.init(std.testing.io, &test_conf, testTagged(), canned.asTransport());
    defer h.deinit(std.testing.allocator);

    h.dispatchPooled(.{ .data = .{ .getThing = .{
        .captures = .{ .owner = "x", .id = 1 },
    } }, .properties = .{} }, &ti.cm);
    try std.testing.expectEqual(@as(?anyerror, error.ConnectionRefused), observed_failed);
    // The route's own failed handler consumed it: no ErrorHandler report.
    try std.testing.expectEqual(@as(usize, 0), test_eh_hits);
}

test "unrouted non-2xx goes to the ErrorHandler" {
    resetObservations();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ti: TestInjector = undefined;
    try ti.init(arena.allocator());
    defer ti.ctx.persistent.deinit();

    // 5xx: getThing declares no server_error/error/any handler.
    var canned = CannedTransport{ .status = .internal_server_error, .body = "{}" };
    var h = try TestHandler.init(std.testing.io, &test_conf, testTagged(), canned.asTransport());
    defer h.deinit(std.testing.allocator);

    h.dispatchPooled(.{ .data = .{ .getThing = .{
        .captures = .{ .owner = "x", .id = 1 },
    } }, .properties = .{} }, &ti.cm);
    try std.testing.expectEqual(@as(usize, 1), test_eh_hits);
    try std.testing.expectEqual(@as(?ErrorPhase, .unrouted), test_eh_phase);
}

test "full request queue reports queue_full and drops" {
    resetObservations();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ti: TestInjector = undefined;
    try ti.init(arena.allocator());
    defer ti.ctx.persistent.deinit();

    var tiny_conf = Config{ .base_uri = "http://upstream.test", .queue_size = 1 };
    var canned = CannedTransport{};
    var h = try TestHandler.init(std.testing.io, &tiny_conf, testTagged(), canned.asTransport());
    defer h.deinit(std.testing.allocator);

    const ev_data = TestEV{ .http_client = .{ .call = .{ .data = .{ .index = .{} } } } };
    const ev = TestEvent{ .event_data = ev_data, .event_type = @field(TestET, "http_client_call") };
    try h.handle(@field(TestET, "http_client_call"), ev, &ti.cm);
    try std.testing.expectEqual(@as(usize, 0), test_eh_hits);
    // Queue capacity 1: the second push must drop + report, not error.
    try h.handle(@field(TestET, "http_client_call"), ev, &ti.cm);
    try std.testing.expectEqual(@as(usize, 1), test_eh_hits);
    try std.testing.expectEqual(@as(?ErrorPhase, .queue_full), test_eh_phase);
}

test "invoke returns the typed result union per branch" {
    resetObservations();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ti: TestInjector = undefined;
    try ti.init(arena.allocator());
    defer ti.ctx.persistent.deinit();

    var canned = CannedTransport{ .status = .ok, .body = "{\"ok\":true}" };
    var h = try TestHandler.init(std.testing.io, &test_conf, testTagged(), canned.asTransport());
    defer h.deinit(std.testing.allocator);

    const res = try h.scheduler().invoke(.getThing, .{
        .captures = .{ .owner = "kalelzar", .id = 42 },
    }, .{ .inj = &ti.cm });
    try std.testing.expect(res == .ok);
    try std.testing.expectEqual(@as(u64, 42), res.ok);

    canned.status = .not_found;
    canned.body = "{}";
    const res2 = try h.scheduler().invoke(.getThing, .{
        .captures = .{ .owner = "kalelzar", .id = 42 },
    }, .{ .inj = &ti.cm });
    try std.testing.expect(res2 == .not_found);
}

test "invoke propagates transport failure after running failed" {
    resetObservations();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ti: TestInjector = undefined;
    try ti.init(arena.allocator());
    defer ti.ctx.persistent.deinit();

    var canned = CannedTransport{ .fail_with = error.ConnectionRefused };
    var h = try TestHandler.init(std.testing.io, &test_conf, testTagged(), canned.asTransport());
    defer h.deinit(std.testing.allocator);

    try std.testing.expectError(error.ConnectionRefused, h.scheduler().invoke(.getThing, .{
        .captures = .{ .owner = "x", .id = 1 },
    }, .{ .inj = &ti.cm }));
    try std.testing.expectEqual(@as(?anyerror, error.ConnectionRefused), observed_failed);
}

test "invoke on a simple route returns the decoded schema" {
    resetObservations();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ti: TestInjector = undefined;
    try ti.init(arena.allocator());
    defer ti.ctx.persistent.deinit();

    var canned = CannedTransport{ .status = .ok, .body = "{\"ok\":true}" };
    var h = try TestHandler.init(std.testing.io, &test_conf, testTagged(), canned.asTransport());
    defer h.deinit(std.testing.allocator);

    const index = try h.scheduler().invoke(.index, .{}, .{ .inj = &ti.cm });
    try std.testing.expect(index.ok);
}

test "PROVIDE stores the freshest value and Provided(T) injects it" {
    resetObservations();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ti: TestInjector = undefined;
    try ti.init(arena.allocator());
    defer ti.ctx.persistent.deinit();

    var canned = CannedTransport{ .status = .ok, .body = "{\"ok\":true}" };
    var h = try TestHandler.init(std.testing.io, &test_conf, testTagged(), canned.asTransport());
    defer h.deinit(std.testing.allocator);

    // Never-fetched: the dependency cannot be actualized.
    try std.testing.expectError(
        error.CacheMiss,
        ti.cm.require(provide.Provided(TestSchema)),
    );

    // Refresh via the PROVIDE route (sync path exercises the same store).
    const fetched = try h.scheduler().invoke(.users, .{}, .{ .inj = &ti.cm });
    try std.testing.expect(fetched.ok);

    const provided = try ti.cm.require(provide.Provided(TestSchema));
    try std.testing.expect(provided.value.ok);
    try std.testing.expect(provided.fetched_at > 0);

    // A second fetch replaces the cached value.
    canned.body = "{\"ok\":false}";
    _ = try h.scheduler().invoke(.users, .{}, .{ .inj = &ti.cm });
    const replaced = try ti.cm.require(provide.Provided(TestSchema));
    try std.testing.expect(!replaced.value.ok);
    if (@import("build_config").enable_metrics) {
        const operation = comptime server.mem.PoolAllocator.Operation.route("test", "http_client", "http_client", "users");
        const usage = ti.ctx.pool.metrics.routes.get(operation.tag).?;
        try std.testing.expectEqualStrings(operation.name, usage.name);
        try std.testing.expectEqual(1, usage.count); // First cached value ended at recycle.
        try std.testing.expect(usage.total_bytes > 0);
        // Synchronous dispatch restores the caller's current operation.
        try std.testing.expect(ti.cm.operation == null);
        try ti.ctx.pool.reset(replaced.allocator);
        try std.testing.expectEqual(2, ti.ctx.pool.metrics.routes.get(operation.tag).?.count);
    }
}

test "middleware wraps intercept BOTH async dispatch and sync invoke" {
    resetObservations();
    test_wrap_hits = 0;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ti: TestInjector = undefined;
    try ti.init(arena.allocator());
    defer ti.ctx.persistent.deinit();

    var canned = CannedTransport{ .status = .ok, .body = "{\"ok\":true}" };
    var h = try TestHandler.init(std.testing.io, &test_conf, testTagged(), canned.asTransport());
    defer h.deinit(std.testing.allocator);

    // Async path crosses the wrap.
    h.dispatchPooled(.{ .data = .{ .getThing = .{
        .captures = .{ .owner = "x", .id = 1 },
    } }, .properties = .{} }, &ti.cm);
    try std.testing.expectEqual(@as(usize, 1), test_wrap_hits);

    // Sync invoke crosses the SAME wrap — invoke goes through R.call with
    // mode riding the Bound fold, never around the middleware chain.
    const res = try h.scheduler().invoke(.getThing, .{
        .captures = .{ .owner = "x", .id = 2 },
    }, .{ .inj = &ti.cm });
    try std.testing.expect(res == .ok);
    try std.testing.expectEqual(@as(usize, 2), test_wrap_hits);

    // Unwrapped routes are untouched.
    _ = try h.scheduler().invoke(.index, .{}, .{ .inj = &ti.cm });
    try std.testing.expectEqual(@as(usize, 2), test_wrap_hits);
}

test "spread segments splice the resolved path literally" {
    resetObservations();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ti: TestInjector = undefined;
    try ti.init(arena.allocator());
    defer ti.ctx.persistent.deinit();

    var canned = CannedTransport{ .status = .ok, .body = "{\"ok\":true}" };
    var h = try TestHandler.init(std.testing.io, &test_conf, testTagged(), canned.asTransport());
    defer h.deinit(std.testing.allocator);

    _ = try h.scheduler().invoke(.discovery, .{}, .{ .inj = &ti.cm });
    // Slashes intact, nothing percent-encoded.
    try std.testing.expectEqualStrings(
        "http://upstream.test/realms/x/.well-known/config",
        canned.last_url[0..canned.last_url_len],
    );
}

test "CallPayload.write serializes zon-able ctx fields and marks the rest" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const CallPayload = TestRegistry.drivers[1].CallPayload;

    var w = std.Io.Writer.Allocating.init(arena.allocator());
    const rich = CallPayload{ .data = .{ .getThing = .{
        .captures = .{ .owner = "kalelzar", .id = 7 },
    } } };
    try rich.write(&w.writer);
    const out = w.written();
    try std.testing.expect(std.mem.find(u8, out, ".route = \"getThing\"") != null);
    try std.testing.expect(std.mem.find(u8, out, "kalelzar") != null);

    // A reader-bearing ctx records the route + a marker, never garbage.
    var w2 = std.Io.Writer.Allocating.init(arena.allocator());
    const opaque_payload = CallPayload{ .data = .{ .upload = .{ .body = undefined } } };
    try opaque_payload.write(&w2.writer);
    const out2 = w2.written();
    try std.testing.expect(std.mem.find(u8, out2, ".route = \"upload\"") != null);
    try std.testing.expect(std.mem.find(u8, out2, ".body = .unserializable") != null);
}

test "CallPayload.write on an invoked record emits only the route id" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const CallPayload = TestRegistry.drivers[1].CallPayload;

    var w = std.Io.Writer.Allocating.init(arena.allocator());
    const hop = CallPayload{ .data = .{ .getThing = .{
        .captures = .{ .owner = "kalelzar", .id = 7 },
    } }, .invoked = true };
    try hop.write(&w.writer);
    const out = w.written();
    try std.testing.expect(std.mem.find(u8, out, ".route = \"getThing\"") != null);
    try std.testing.expect(std.mem.find(u8, out, ".invoked = true") != null);
    // The args are never serialized — their lifetime ended with the caller.
    try std.testing.expect(std.mem.find(u8, out, "kalelzar") == null);
}

test "invoke relays a redacted record backing its wire hop" {
    resetObservations();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ti: TestInjector = undefined;
    try ti.init(arena.allocator());
    defer ti.ctx.persistent.deinit();
    ti.ctx.props.correlation_id = CorrelationID.newRoot(std.testing.io, 1, 0xcafe);

    var canned = CannedTransport{ .status = .ok, .body = "{\"ok\":true}" };
    var h = try TestHandler.init(std.testing.io, &test_conf, testTagged(), canned.asTransport());
    defer h.deinit(std.testing.allocator);

    const res = try h.scheduler().invoke(.getThing, .{
        .captures = .{ .owner = "kalelzar", .id = 42 },
    }, .{ .inj = &ti.cm });
    try std.testing.expect(res == .ok);

    const relayed = test_relayed orelse return error.NoRecordRelayed;
    try std.testing.expectEqual(@field(TestET, "http_client_call"), relayed.event_type);
    const data = @field(relayed.event_data, "http_client");
    try std.testing.expect(data.call.invoked);
    try std.testing.expect(data.call.data == .getThing);
    // The record backs the same span the wire header carried: a child of
    // the caller's span, within the caller's trace.
    const caller = ti.ctx.props.correlation_id;
    try std.testing.expect(relayed.properties.correlation_id.sameTrace(caller));
    try std.testing.expectEqual(caller.span_id, relayed.properties.correlation_id.parent_span_id);
    try std.testing.expectEqual(200, relayed.properties.http_status);
    try std.testing.expectEqual(null, relayed.properties.err);
    try std.testing.expect(relayed.properties.timing.durationUs() != null);
    try std.testing.expectEqual(null, relayed.properties.timing.waitUs());
    // Where it went, without the query.
    try std.testing.expectEqualStrings(
        ".{ .route = \"getThing\", .invoked = true, .sent = .{ .method = .GET, .url = \"http://upstream.test/repos/kalelzar/42\" } }",
        test_relayed_text,
    );
    // The caller's shared properties were never mutated.
    try std.testing.expectEqual(@as(u24, 0), caller.parent_span_id);

    // A transport failure still leaves its record — the hop was made.
    resetObservations();
    canned.fail_with = error.ConnectionRefused;
    try std.testing.expectError(error.ConnectionRefused, h.scheduler().invoke(.getThing, .{
        .captures = .{ .owner = "kalelzar", .id = 42 },
    }, .{ .inj = &ti.cm }));
    try std.testing.expectEqualStrings("ConnectionRefused", test_relayed.?.properties.err.?);
    try std.testing.expectEqual(null, test_relayed.?.properties.http_status);
}

test "a queued call is recorded once, by the pool, with how it went" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ti: TestInjector = undefined;
    try ti.init(arena.allocator());
    defer ti.ctx.persistent.deinit();

    const Case = struct { status: std.http.Status = .ok, fail_with: ?anyerror = null, err: ?[]const u8 };
    for ([_]Case{
        .{ .err = null },
        .{ .status = .not_found, .err = null },
        .{ .status = .internal_server_error, .err = "UnexpectedStatus" },
        // The route's `failed` handler consumes it; the record still says so.
        .{ .fail_with = error.ConnectionRefused, .err = "ConnectionRefused" },
        // A success the route has no handler for is none the less one.
        .{ .status = .created, .err = null },
    }) |case| {
        resetObservations();
        var canned = CannedTransport{ .status = case.status, .body = "{\"ok\":true}", .fail_with = case.fail_with };
        var h = try TestHandler.init(std.testing.io, &test_conf, testTagged(), canned.asTransport());
        defer h.deinit(std.testing.allocator);
        var buf: [4]TestEvent = undefined;
        var occ: [4]MPMCQueue(TestEvent).Occupancy = undefined;
        var q = MPMCQueue(TestEvent).init(&buf, &occ);
        h.bind(&q);

        try h.scheduler().request(.{ .getThing = .{ .captures = .{ .owner = "kalelzar", .id = 7 } } }, .{});
        var ev = q.tryPop(std.testing.io, std.time.ns_per_ms).?;
        // As the server does.
        ev.properties.begin(std.testing.io);
        ti.ctx.props = ev.properties;
        try h.handle(@field(TestET, "http_client_call"), ev, &ti.cm);
        // Nothing has been sent, so the server is told not to record it.
        try std.testing.expect(ti.ctx.props.recorded_by_driver);
        try std.testing.expectEqual(null, test_relayed);
        const stamped = ti.ctx.props.correlation_id;

        try std.testing.io.sleep(.fromMilliseconds(20), .awake);
        h.dispatchPooled(h.req_queue.tryPop(std.testing.io, std.time.ns_per_ms).?, &ti.cm);
        const p = test_relayed.?.properties;
        try std.testing.expectEqual(stamped, p.correlation_id);
        try std.testing.expectEqual(@as(?u16, if (case.fail_with == null) @backingInt(case.status) else null), p.http_status);
        if (case.err) |name| try std.testing.expectEqualStrings(name, p.err.?) else try std.testing.expectEqual(null, p.err);
        // From the first queue to the pool.
        try std.testing.expect(p.timing.waitUs().? >= 10 * std.time.us_per_ms);
        try std.testing.expect(p.timing.durationUs() != null);
        try std.testing.expectEqualStrings(
            ".{ .route = \"getThing\", .captures = .{.owner=\"kalelzar\",.id=7}, .query = .{}, .sent = .{ .method = .GET, .url = \"http://upstream.test/repos/kalelzar/7\" } }",
            test_relayed_text,
        );
    }
}

test "invoke without a correlation id relays no record" {
    resetObservations();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ti: TestInjector = undefined;
    try ti.init(arena.allocator());
    defer ti.ctx.persistent.deinit();

    var canned = CannedTransport{ .status = .ok, .body = "{\"ok\":true}" };
    var h = try TestHandler.init(std.testing.io, &test_conf, testTagged(), canned.asTransport());
    defer h.deinit(std.testing.allocator);

    _ = try h.scheduler().invoke(.getThing, .{
        .captures = .{ .owner = "kalelzar", .id = 42 },
    }, .{ .inj = &ti.cm });
    try std.testing.expect(test_relayed == null);
}

test "[param] segments resolve from the injected route context" {
    resetObservations();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ti: TestInjector = undefined;
    try ti.init(arena.allocator());
    defer ti.ctx.persistent.deinit();

    var canned = CannedTransport{ .status = .ok, .body = "{\"ok\":true}" };
    var h = try TestHandler.init(std.testing.io, &test_conf, testTagged(), canned.asTransport());
    defer h.deinit(std.testing.allocator);

    _ = try h.scheduler().invoke(.profile, .{}, .{ .inj = &ti.cm });
    try std.testing.expectEqualStrings(
        "http://upstream.test/api/clients/client-1/profile",
        canned.last_url[0..canned.last_url_len],
    );
}

// ---------------------------------------------------------------------------
// KWRC recording: Config.recording_dir / RecordingTransport.
// ---------------------------------------------------------------------------

const RecordingRead = struct {
    bytes: []const u8,
    entries: []const recording.Entry,
};

/// Reads back the one `.kwrc` recording in `dir`, all of it.
fn readRecording(dir: std.Io.Dir, path: []const u8, arena: std.mem.Allocator) !RecordingRead {
    const io = std.testing.io;
    var it = dir.iterate();
    var found: ?[]const u8 = null;
    while (try it.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".kwrc")) continue;
        if (found != null) return error.MoreThanOneRecording;
        found = try std.fs.path.join(arena, &.{ path, entry.name });
    }
    var reader = try recording.Reader.init(io, arena, found orelse return error.NoRecording);
    _ = try recording.readHeader(&reader);
    var entries: std.ArrayList(recording.Entry) = .empty;
    while (try recording.next(&reader, arena)) |e| try entries.append(arena, e);
    return .{ .bytes = reader.buffer, .entries = entries.items };
}

fn findHeader(headers: []const recording.Header, name: []const u8) ?recording.Header {
    for (headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h;
    return null;
}

const CorrelationBytes = @typeInfo(@TypeOf(CorrelationID.toBytes)).@"fn".return_type.?;

fn recordedId(entry: recording.Entry) !CorrelationID {
    if (entry.correlation.len != @sizeOf(CorrelationBytes)) return error.UnexpectedCorrelationWidth;
    return CorrelationID.fromBytes(entry.correlation[0..@sizeOf(CorrelationBytes)].*);
}

test "a recording mount writes its calls as KWRC v4, redacts secret headers and leaves norecord routes out" {
    resetObservations();
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ti: TestInjector = undefined;
    try ti.init(arena.allocator());
    defer ti.ctx.persistent.deinit();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", arena.allocator());

    var canned = CannedTransport{ .status = .ok, .body = "{\"ok\":true}" };
    const rec = try RecordingTransport.create(io, std.testing.allocator, canned.asTransport(), path, "http_client");
    var open = true;
    defer if (open) rec.destroy();
    var h = try TestHandler.init(io, &test_conf, testTagged(), rec.transport());
    defer h.deinit(std.testing.allocator);

    // An async dispatch under a stamped id: `request`, then `response`.
    const cause = CorrelationID.newRoot(io, 1, 0xcafe);
    h.dispatchPooled(.{ .data = .{ .getThing = .{
        .captures = .{ .owner = "kalelzar", .id = 7 },
    } }, .properties = .{ .correlation_id = cause } }, &ti.cm);
    // The handler still decoded the body, read through the recording.
    try std.testing.expectEqual(@as(?bool, true), observed_ok);

    // A norecord route (`POST!`) goes on the wire unrecorded.
    const audit = try h.scheduler().invoke(.audit, .{ .body = .{ .ok = true } }, .{ .inj = &ti.cm });
    try std.testing.expect(audit == .success);
    try std.testing.expectEqual(@as(?std.meta.Tag(transport.BodyPlan), .buffered), canned.last_body);

    // A secret header, sent outside any event: a new root id.
    ti.ctx.props = .{};
    const me = try h.scheduler().invoke(.me, .{}, .{ .inj = &ti.cm });
    try std.testing.expect(me == .success and me.success);

    // A streamed body still goes to the transport as a stream; the
    // recording holds what the transport read from it.
    var stream = std.Io.Reader.fixed("streamed bytes");
    _ = try h.scheduler().invoke(.upload, .{ .body = &stream }, .{ .inj = &ti.cm });
    try std.testing.expectEqual(@as(?std.meta.Tag(transport.BodyPlan), .stream), canned.last_body);
    try std.testing.expectEqualStrings("streamed bytes", canned.streamed[0..canned.streamed_len]);

    // A transport failure: an `error` record answers the request.
    canned.fail_with = error.ConnectionRefused;
    const failing = CorrelationID.newRoot(io, 1, 0xbeef);
    h.dispatchPooled(.{ .data = .{ .getThing = .{
        .captures = .{ .owner = "x", .id = 1 },
    } }, .properties = .{ .correlation_id = failing } }, &ti.cm);
    try std.testing.expectEqual(@as(?anyerror, error.ConnectionRefused), observed_failed);

    // An `ok` body that can't be read: the handler's decode fails as it
    // would unrecorded (the ErrorHandler gets it); the recording answers
    // `error`.
    canned.fail_with = null;
    canned.fail_body = true;
    observed_failed = null;
    test_eh_err = null;
    const torn = CorrelationID.newRoot(io, 1, 0xf00d);
    h.dispatchPooled(.{ .data = .{ .getThing = .{
        .captures = .{ .owner = "x", .id = 2 },
    } }, .properties = .{ .correlation_id = torn } }, &ti.cm);
    try std.testing.expectEqual(@as(?anyerror, null), observed_failed);
    try std.testing.expectEqual(@as(?anyerror, error.ReadFailed), test_eh_err);
    // Every exchange the transport opened was released, once.
    try std.testing.expectEqual(@as(usize, 5), canned.released);

    rec.destroy();
    open = false;

    const read = try readRecording(tmp.dir, path, arena.allocator());
    const e = read.entries;
    try std.testing.expectEqual(@as(usize, 10), e.len);
    const cause_bytes = cause.toBytes();

    // getThing: request + response under the event's id.
    try std.testing.expectEqualSlices(u8, &cause_bytes, e[0].correlation);
    const req = e[0].record.request;
    try std.testing.expectEqualStrings("getThing", req.route);
    try std.testing.expectEqual(std.http.Method.GET, req.method);
    try std.testing.expectEqualStrings("http://upstream.test/repos/kalelzar/7?verbose=false", req.url);
    try std.testing.expectEqual(@as(?[]const u8, null), req.body);
    var id_text: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        try std.fmt.bufPrint(&id_text, "{f}", .{cause}),
        (findHeader(req.headers, "x-correlation-id") orelse return error.HeaderMissing).value,
    );
    try std.testing.expectEqualSlices(u8, &cause_bytes, e[1].correlation);
    const resp = e[1].record.response;
    try std.testing.expectEqual(@as(u64, cause.span_id), resp.span);
    try std.testing.expectEqual(std.http.Status.ok, resp.status);
    try std.testing.expectEqualStrings("{\"ok\":true}", resp.body);
    try std.testing.expectEqualStrings("application/json", (findHeader(resp.headers, "content-type") orelse return error.HeaderMissing).value);

    // me: the Authorization value is KWEV's fingerprint, never the token.
    const me_req = e[2].record.request;
    try std.testing.expectEqualStrings("me", me_req.route);
    const auth = findHeader(me_req.headers, "authorization") orelse return error.HeaderMissing;
    try std.testing.expect(auth.redacted);
    var fp: [256]u8 = undefined;
    var fpw = std.Io.Writer.fixed(&fp);
    try server.redact.serialize(server.redact.Redacted([]const u8).init("Bearer " ++ test_secret_token), .{ .whitespace = false }, &fpw);
    try std.testing.expectEqualStrings(fpw.buffered(), auth.value);
    const trace = findHeader(me_req.headers, "x-trace") orelse return error.HeaderMissing;
    try std.testing.expect(!trace.redacted);
    try std.testing.expectEqualStrings("visible", trace.value);
    try std.testing.expect(std.mem.find(u8, read.bytes, test_secret_token) == null);
    // A new trace root, which the response answers.
    const me_id = try recordedId(e[2]);
    try std.testing.expect(!me_id.isUnset());
    try std.testing.expectEqual(@as(u24, 0), me_id.parent_span_id);
    try std.testing.expectEqualSlices(u8, e[2].correlation, e[3].correlation);
    try std.testing.expectEqual(@as(u64, me_id.span_id), e[3].record.response.span);

    // upload: the streamed body, with its content type.
    const up = e[4].record.request;
    try std.testing.expectEqualStrings("upload", up.route);
    try std.testing.expectEqualStrings("streamed bytes", up.body orelse return error.BodyMissing);
    try std.testing.expectEqualStrings("application/octet-stream", (findHeader(up.headers, "content-type") orelse return error.HeaderMissing).value);
    try std.testing.expect(e[5].record == .response);

    // The refused call: request, then the error answering its span.
    const failing_bytes = failing.toBytes();
    try std.testing.expectEqualSlices(u8, &failing_bytes, e[6].correlation);
    try std.testing.expectEqualStrings("getThing", e[6].record.request.route);
    try std.testing.expectEqualSlices(u8, &failing_bytes, e[7].correlation);
    try std.testing.expectEqualDeep(recording.Record{ .@"error" = .{ .span = failing.span_id, .kind = .refused } }, e[7].record);

    // The unreadable body: request, then an `error` of kind other.
    const torn_bytes = torn.toBytes();
    try std.testing.expectEqualSlices(u8, &torn_bytes, e[8].correlation);
    try std.testing.expect(e[8].record == .request);
    try std.testing.expectEqualDeep(recording.Record{ .@"error" = .{ .span = torn.span_id, .kind = .other } }, e[9].record);

    // No record is the audit route's.
    for (e) |entry| switch (entry.record) {
        .request => |r| try std.testing.expect(!std.mem.eql(u8, r.route, "audit")),
        else => {},
    };
}

test "recording leaves the route's outcome alone: a status-only handler never needs the body" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ti: TestInjector = undefined;
    try ti.init(arena.allocator());
    defer ti.ctx.persistent.deinit();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", arena.allocator());

    // A 404 whose body can't be read: `not_found` takes only the status.
    var canned = CannedTransport{ .status = .not_found, .fail_body = true };
    const rec = try RecordingTransport.create(io, std.testing.allocator, canned.asTransport(), path, "http_client");
    var open = true;
    defer if (open) rec.destroy();

    // The same calls unrecorded, then recorded: the same handler runs.
    for ([_]Transport{ canned.asTransport(), rec.transport() }) |tp| {
        var h = try TestHandler.init(io, &test_conf, testTagged(), tp);
        defer h.deinit(std.testing.allocator);
        resetObservations();
        h.dispatchPooled(.{ .data = .{ .getThing = .{
            .captures = .{ .owner = "x", .id = 3 },
        } }, .properties = .{} }, &ti.cm);
        try std.testing.expectEqual(@as(?std.http.Status, .not_found), observed_status);
        try std.testing.expectEqual(@as(?anyerror, null), observed_failed);
        const res = try h.scheduler().invoke(.getThing, .{
            .captures = .{ .owner = "x", .id = 3 },
        }, .{ .inj = &ti.cm });
        try std.testing.expect(res == .not_found);

        // An `ok` whose body can't be read: the decode fails the same way.
        canned.status = .ok;
        defer canned.status = .not_found;
        resetObservations();
        test_eh_err = null;
        h.dispatchPooled(.{ .data = .{ .getThing = .{
            .captures = .{ .owner = "x", .id = 5 },
        } }, .properties = .{} }, &ti.cm);
        try std.testing.expectEqual(@as(?bool, null), observed_ok);
        try std.testing.expectEqual(@as(?anyerror, null), observed_failed);
        try std.testing.expectEqual(@as(?anyerror, error.ReadFailed), test_eh_err);
    }
    try std.testing.expectEqual(@as(usize, 6), canned.released);

    // A readable 404 body the handler never reads is recorded whole.
    canned.fail_body = false;
    canned.body = "{\"missing\":true}";
    {
        var h = try TestHandler.init(io, &test_conf, testTagged(), rec.transport());
        defer h.deinit(std.testing.allocator);
        const res = try h.scheduler().invoke(.getThing, .{
            .captures = .{ .owner = "x", .id = 4 },
        }, .{ .inj = &ti.cm });
        try std.testing.expect(res == .not_found);
    }

    rec.destroy();
    open = false;
    const read = try readRecording(tmp.dir, path, arena.allocator());
    const e = read.entries;
    try std.testing.expectEqual(@as(usize, 8), e.len);
    // The unreadable bodies: each request answered by an `error` (other).
    for ([_]usize{ 0, 2, 4 }) |i| {
        try std.testing.expect(e[i].record == .request);
        try std.testing.expectEqualSlices(u8, e[i].correlation, e[i + 1].correlation);
        const id = try recordedId(e[i]);
        try std.testing.expectEqualDeep(recording.Record{ .@"error" = .{ .span = id.span_id, .kind = .other } }, e[i + 1].record);
    }
    try std.testing.expect(e[6].record == .request);
    const resp = e[7].record.response;
    try std.testing.expectEqual(std.http.Status.not_found, resp.status);
    try std.testing.expectEqualStrings("{\"missing\":true}", resp.body);
}

test "recording leaves a raw response stream alone: a writer with room for exactly the body still sees its end" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ti: TestInjector = undefined;
    try ti.init(arena.allocator());
    defer ti.ctx.persistent.deinit();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", arena.allocator());

    var canned = CannedTransport{ .status = .ok, .body = "hello", .content_type = "application/octet-stream" };
    const rec = try RecordingTransport.create(io, std.testing.allocator, canned.asTransport(), path, "http_client");
    var open = true;
    defer if (open) rec.destroy();

    // `upload`'s `ok` streams the body it is handed (the transport's reader,
    // or the recording's copy of it) into a fixed writer. Unrecorded, then
    // recorded: room for exactly the body reaches its end, and one byte
    // less is the writer's failure, both times.
    for ([_]Transport{ canned.asTransport(), rec.transport() }) |tp| {
        var h = try TestHandler.init(io, &test_conf, testTagged(), tp);
        defer h.deinit(std.testing.allocator);
        for ([_]usize{ 5, 4 }) |room| {
            resetObservations();
            stream_room = room;
            var upload = std.Io.Reader.fixed("up");
            const res = try h.scheduler().invoke(.upload, .{ .body = &upload }, .{ .inj = &ti.cm });
            try std.testing.expect(res == .ok);
            const result = observed_stream_result orelse return error.HandlerDidNotRun;
            if (room == 5) {
                try std.testing.expectEqual(@as(usize, 5), try result);
                try std.testing.expectEqualStrings("hello", observed_stream[0..observed_stream_len]);
            } else {
                try std.testing.expectError(error.WriteFailed, result);
                try std.testing.expectEqualStrings("hell", observed_stream[0..observed_stream_len]);
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 4), canned.released);

    // Each recorded call: its request, then the whole body (the rest read
    // at release when the handler stopped short).
    rec.destroy();
    open = false;
    const e = (try readRecording(tmp.dir, path, arena.allocator())).entries;
    try std.testing.expectEqual(@as(usize, 4), e.len);
    for ([_]usize{ 0, 2 }) |i| {
        try std.testing.expectEqualStrings("upload", e[i].record.request.route);
        try std.testing.expectEqualStrings("up", e[i].record.request.body orelse return error.BodyMissing);
        try std.testing.expectEqualStrings("hello", e[i + 1].record.response.body);
    }
}

test "recording is opt-in per mount: the default wiring records only with recording_dir" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const AppConfig = struct { driver: struct { http_client: Config } };
    // Over the real transport in either build: `default.zig` tests which one
    // each build constructs.
    const S = default.StaticOver(@import("std_transport.zig").forMount, struct {}, AppConfig, "driver.http_client", "http_client");
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();

    var plain_conf = Config{ .base_uri = "http://upstream.test" };
    var plain = S{};
    defer plain.deconstruct();
    const plain_tp = try plain.transportFac(io, &test_persistent, &plain_conf, &environ);
    try std.testing.expect(plain.recording == null);
    try std.testing.expectEqual(plain.base.?.transport.ptr, plain_tp.ptr);

    var recorded_conf = Config{ .base_uri = "http://upstream.test", .recording_dir = path };
    var recorded = S{};
    defer recorded.deconstruct();
    const tp = try recorded.transportFac(io, &test_persistent, &recorded_conf, &environ);
    const rec = recorded.recording orelse return error.NotRecording;
    try std.testing.expectEqual(@as(*anyopaque, rec), tp.ptr);
    // Every caller gets the same recording transport.
    try std.testing.expectEqual(tp.ptr, (try recorded.transportFac(io, &test_persistent, &recorded_conf, &environ)).ptr);

    // The mount's file is there, a recording of this driver with no records yet.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var it = tmp.dir.iterate();
    const entry = (try it.next(io)) orelse return error.NoRecording;
    try std.testing.expect(std.mem.startsWith(u8, entry.name, "http_client_"));
    const read = try readRecording(tmp.dir, path, arena.allocator());
    try std.testing.expectEqual(@as(usize, 0), read.entries.len);
}

// ---------------------------------------------------------------------------
// The KWSPEC test client (`TestTransport`) under a route: a harness on pipes.
// ---------------------------------------------------------------------------

test "the test client: the harness answers a route's call on a pipe pair, and the route's handler sees it" {
    const Script = struct {
        /// The harness's script for this test: answers the SUT's four
        /// calls of `getThing` with a response, a refusal, nothing, and a
        /// 404. On a mismatch it ends its stream, so the SUT's waiting call
        /// fails instead of hanging.
        fn play(h: *test_transport.TestHarness, cause: CorrelationID) anyerror!void {
            errdefer h.close();
            const a = std.testing.allocator;

            const first = try h.request();
            defer first.deinit(a);
            const call = first.entry.record.request;
            try std.testing.expectEqualStrings("getThing", call.route);
            try std.testing.expectEqual(std.http.Method.GET, call.method);
            try std.testing.expectEqualStrings("http://upstream.test/repos/kalelzar/7?verbose=false", call.url);
            const cause_bytes = cause.toBytes();
            try std.testing.expectEqualSlices(u8, &cause_bytes, first.entry.correlation);
            try h.answer(first, .{ .response = .{
                .span = try test_transport.TestHarness.spanOf(first),
                .status = .ok,
                .headers = &.{.{ .name = "content-type", .value = "application/json" }},
                .body = "{\"ok\":true}",
            } });

            const refused = try h.request();
            defer refused.deinit(a);
            try h.answer(refused, .{ .@"error" = .{ .span = try test_transport.TestHarness.spanOf(refused), .kind = .refused } });

            // Unanswered: the SUT's own timeout fires.
            const ignored = try h.request();
            defer ignored.deinit(a);

            const missing = try h.request();
            defer missing.deinit(a);
            try h.answer(missing, .{ .response = .{
                .span = try test_transport.TestHarness.spanOf(missing),
                .status = .not_found,
                .headers = &.{},
                .body = "",
            } });
        }
    };

    resetObservations();
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ti: TestInjector = undefined;
    try ti.init(arena.allocator());
    defer ti.ctx.persistent.deinit();

    var h: test_transport.TestHarness = undefined;
    try h.init(io, std.testing.allocator);
    defer h.deinit();
    var tt = try h.transport();
    defer tt.deinit();
    // Every call has a deadline, so none can hang the test.
    var conf = Config{ .base_uri = "http://upstream.test", .timeout_ms = 500 };
    var handler = try TestHandler.init(io, &conf, testTagged(), tt.transport());
    defer handler.deinit(std.testing.allocator);

    const cause = CorrelationID.newRoot(io, 1, 0xcafe);
    var harness = try io.concurrent(Script.play, .{ &h, cause });
    defer _ = harness.cancel(io) catch {};

    // The harness's response reaches the route's `ok` handler.
    handler.dispatchPooled(.{ .data = .{ .getThing = .{
        .captures = .{ .owner = "kalelzar", .id = 7 },
    } }, .properties = .{ .correlation_id = cause } }, &ti.cm);
    try std.testing.expectEqual(@as(?bool, true), observed_ok);
    try std.testing.expectEqual(@as(usize, 0), test_eh_hits);

    // A refusal reaches its `failed` handler, as a real one would.
    handler.dispatchPooled(.{ .data = .{ .getThing = .{
        .captures = .{ .owner = "x", .id = 1 },
    } }, .properties = .{} }, &ti.cm);
    try std.testing.expectEqual(@as(?anyerror, error.ConnectionRefused), observed_failed);

    // No answer: the call's own deadline.
    observed_failed = null;
    handler.dispatchPooled(.{ .data = .{ .getThing = .{
        .captures = .{ .owner = "x", .id = 2 },
    } }, .properties = .{} }, &ti.cm);
    try std.testing.expectEqual(@as(?anyerror, error.Timeout), observed_failed);

    // A sync invoke: the 404 is the route's `not_found` result.
    const res = try handler.scheduler().invoke(.getThing, .{
        .captures = .{ .owner = "x", .id = 3 },
    }, .{ .inj = &ti.cm });
    try std.testing.expect(res == .not_found);

    try harness.await(io);
}

test {
    _ = Route;
    _ = codec;
    _ = routes;
    _ = transport;
    _ = StdTransport;
    _ = url;
    _ = recording;
    _ = @import("recording_transport.zig");
    _ = test_transport;
    _ = default;
}
