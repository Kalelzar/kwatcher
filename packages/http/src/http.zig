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
pub const route_metrics = @import("route_metrics.zig");
const metrics_enabled = core.route_metrics.enabled;
const metac = @import("kw-core").meta;
const PersistentAllocator = @import("kw-core").mem.PersistentAllocator;
const TaggedAllocator = @import("kw-core").mem.TaggedAllocator;
const klib = @import("klib");
const httpz = @import("httpz");

const core = @import("kw-core");

const schema = core.schema;
const cache = @import("kw-cache");
const mem = core.mem;
const InternFmtCache = core.InternFmtCache;
const HttpTemplate = @import("template.zig");
pub const RequestBlocks = @import("http/request_blocks.zig").RequestBlocks;

const meta = core.meta;
const dep = core.deps;
const shared = core.shared;
const server = core;
const EventProperties = core.event.Properties;
const EventPropertiesEx = core.event.ExtendedProperties;
const Event = core.event.Event;
const MPMCQueue = core.queue.StaticStrict;
const Resolver = core.resolver.Resolver;
const Router = @import("http/router.zig");

const Root = @This();

pub const kind = .http;
pub const data = @import("http/response.zig");
pub const Response = httpz.Response;
pub const Request = httpz.Request;
pub const DefaultErrorHandler = @import("http/default_error_handler.zig").DefaultErrorHandler;
const request_record = @import("http/request_record.zig");
pub const security = @import("security.zig");

// TODO: pub const default = @import("amqp/default.zig").default;
// TODO: pub const defaultFor = @import("amqp/default.zig").defaultFor;

pub const middleware = struct {
    pub const cors = @import("middleware/cors.zig").WithCors;
    pub const Cors = @import("middleware/cors.zig");
};

pub const Driver = shared.DriverBuilder(DriverBuilder, true);

pub const HttpMessage = *anyopaque;
/// Whether requests are parked (`httpz.Response.park`) and finished by the
/// consumer, or block an httpz pool thread until the consumer is done. Parking
/// needs httpz's nonblocking worker, i.e. not Windows.
pub const parks_requests = !httpz.blockingMode();

/// Upper bound on the requests httpz hands `handleBatch` at once.
const httpz_max_pipeline = httpz.MAX_PIPELINE;

/// Handoff state between the httpz thread waiting on a request and the
/// consumer handling it. u32-backed so the waiter can futex-wait on it.
/// Only used when `parks_requests` is false.
pub const State = enum(u32) {
    waiting,
    accepted,
    done,
};

pub const Config = struct {
    /// Bind address, IPv4 or IPv6 literal (e.g. "0.0.0.0" to listen on all
    /// interfaces). Ignored when `unix_path` is set.
    host: []const u8 = "127.0.0.1",
    port: u16 = 2000,
    /// When set, bind a Unix-domain stream socket at this absolute path
    /// instead of host:port. A stale socket file is unlinked first.
    /// POSIX targets only (and Windows >= 10 1803 per std.Io.net.has_unix_sockets).
    unix_path: ?[]const u8 = null,
    /// httpz pool threads that route and enqueue requests. Null (or 0) routes
    /// and enqueues directly on the I/O threads, which is the cheapest option
    /// because requests are parked and finished by the consumers. Without
    /// parking (Windows) the pool threads wait for the consumer instead, so
    /// null means 8 there and 0 is raised to 1.
    workers: ?u16 = null,
    /// Most pipelined requests (complete requests arriving in one read)
    /// routed and enqueued together. Null keeps httpz's default (16); capped
    /// at `httpz.MAX_PIPELINE`.
    max_pipeline: ?u16 = null,
    /// How long the router waits for queue space before answering 503.
    /// Waiting on an I/O thread stops it reading its connections, which is
    /// the backpressure that keeps a full queue from turning into 503s; 0
    /// rejects as soon as the queue is full.
    enqueue_timeout_ms: u32 = 5000,
    /// httpz I/O (event loop) threads that accept, read and write
    /// connections. Null keeps httpz's default (1).
    io_workers: ?u16 = null,
    /// httpz pooled buffers for request bodies larger than the static
    /// per-connection buffer (and for every chunked body). When the pool is
    /// empty, httpz falls back to allocating one of this size from the
    /// connection arena. Null keeps httpz's defaults (16 x 64KiB per worker).
    large_buffer_count: ?u16 = null,
    large_buffer_size: ?u32 = null,
    /// Bytes for the request line and all headers of one request, and for its
    /// body if that still fits; one buffer of this size per open connection. A
    /// longer head is answered with 431. httpz's own default is 4 KiB, which a
    /// bearer token and a browser's usual headers nearly fill; this is what
    /// nginx lets through as `large_client_header_buffers 4 16k`.
    request_buffer_size: usize = 16 * 1024,
    /// Bodies with a `Content-Length` of at least this many bytes are not
    /// collected before the request is routed: the route reads them from the
    /// connection with `request.reader(timeout_ms)`, whose `read` gives 0 at
    /// the end of the body, or before it when the sender is gone
    /// (`request.unread_body` is then not 0). The consumer is busy until the
    /// route returns, so run more consumers than uploads the app admits.
    ///
    /// httpz's limit on the body size (1 MiB) does not apply once this is
    /// set: a streaming route checks the length itself, and a route with a
    /// `body` answers 413 to a body that wasn't collected. Null collects
    /// every body, as do chunked bodies always.
    lazy_read_size: ?usize = null,
    /// Longest body that is collected before the request is routed; a longer
    /// one is answered with 413. Each is held in memory until the response is
    /// out. Null keeps httpz's default (1 MiB).
    max_body_size: ?usize = null,
    /// Spin iterations an httpz thread polls for its request to finish
    /// before sleeping on a futex. 0 sleeps straight away. Only used when
    /// requests can't be parked (Windows).
    handoff_spin: u32 = 0,
    /// Address space reserved for parked requests' memory, which is then
    /// served as `request_block_size` blocks: pages are committed on first use
    /// and reused, never unmapped. Running out is backpressure, like a full
    /// queue. Null keeps httpz's per-connection arenas. Only used when
    /// requests are parked (not Windows).
    request_memory: ?usize = 256 * 1024 * 1024,
    /// Size of each request-memory block. A request chains more blocks as it
    /// grows; allocations bigger than a block go to the general allocator.
    request_block_size: u32 = 8 * 1024,

    pub fn poolThreads(self: Config) u16 {
        if (comptime parks_requests) return self.workers orelse 0;
        return @max(self.workers orelse 8, 1);
    }

    pub fn enqueueTimeoutNs(self: Config) u64 {
        return @as(u64, self.enqueue_timeout_ms) * std.time.ns_per_ms;
    }
};

pub fn DriverBuilder(
    comptime driver_key: @EnumLiteral(),
    comptime config: []const u8,
    comptime listen: bool,
    comptime _jobs: comptime_int,
    comptime _Routes: []const type,
    comptime ErrorHandler: type,
) *const fn (comptime u12) type {
    const H = struct {
        pub fn HttpHandler(comptime block_start: u12) type {
            return struct {
                pub const ConfigType = Config;
                pub const config_path = config;
                pub const kind = Root.kind;
                pub const jobs = _jobs;
                pub const key = driver_key;
                pub const Routes = _Routes;
                pub const RouteKeys = shared.EnumerateRoutes(Routes);
                const RouteMetrics = core.route_metrics.Bindings(Routes, @tagName(key), &.{route_metrics.Responses});
                pub const metrics_catalog = RouteMetrics.catalog;
                pub const CallContext = shared.UniteCallContext(Routes);
                pub const Dependencies = shared.MergeDeps(
                    Routes,
                    &.{ *PersistentAllocator, *ConfigType },
                );

                //pub const Provides = ConstructProviders(ProviderRoutes);
                //pub const DependencyContext = ProvideAll(Provides);

                pub const map = shared.RouteMap(Routes);

                pub const EventType = enum(u12) {
                    recv = block_start,
                };

                pub const RequestData = struct {
                    id: RouteKeys,
                    req: *httpz.Request,
                    res: *httpz.Response,
                    captures: []const []const u8,
                    /// Null when the response is parked: the consumer finishes
                    /// it with `res.finish()`. Otherwise an httpz thread waits on it.
                    ready: ?*State,
                    /// What the record says about the request. A copy: `req`
                    /// is gone once the response is out, before the event is
                    /// recorded. Null when there was no memory for it.
                    described: ?request_record.Described = null,

                    pub fn write(self: RequestData, w: *std.Io.Writer) !void {
                        try w.writeAll(if (self.described) |d| d.text else ".{.type=.HTTP}");
                    }

                    /// Called by the runtime after the event has been recorded.
                    pub fn release(self: RequestData) void {
                        if (self.described) |d| d.deinit();
                    }
                };

                pub const EventValues = union(EventType) {
                    recv: RequestData,
                };

                pub inline fn __block_end() u12 {
                    comptime {
                        return block_start + meta.count(EventType);
                    }
                }

                pub fn Yield(comptime ET: type, comptime EV: type, comptime client_name: []const u8) type {
                    const E = Event(ET, EV);
                    return struct {
                        queue: ?*MPMCQueue(E) = null,
                        io: std.Io,
                        //TODO: This should be replaced with a custom event loop as httpz does not support
                        // our use case very well and requires some ugly cludges.
                        server: ?*httpz.Server(*Handler) = null,
                        server_allocator: ?std.mem.Allocator = null,
                        /// `Config.handoff_spin`, copied in when the server starts.
                        handoff_spin: u32 = 0,
                        /// `Config.enqueueTimeoutNs()`, copied in when the server starts.
                        enqueue_timeout_ns: u64 = 0,
                        /// Parked requests not yet finished. The server is only
                        /// stopped once this reaches zero, since stopping frees
                        /// the connections those requests still point at.
                        in_flight: std.atomic.Value(u32) = .init(0),
                        /// Set by `stop()`: new requests are refused, and a
                        /// listener not yet up never starts.
                        stopping: std.atomic.Value(bool) = .init(false),
                        /// Held by the listener while it starts, and by
                        /// `stop()`, which therefore runs before or after.
                        listener_mutex: std.Io.Mutex = .init,
                        /// Guards `server.stop()` so it runs exactly once.
                        server_stopped: std.atomic.Value(bool) = .init(false),
                        /// Request memory when `Config.request_memory` is set. Outlives
                        /// the server, whose connections hand their blocks back on deinit.
                        request_blocks: ?*RequestBlocks = null,
                        route_metric_state: RouteMetrics = .{},

                        /// Collect cumulative values for the same catalog used by introspection.
                        /// Individual counters are atomic; this isn't a global point-in-time cut.
                        pub fn snapshotRouteMetrics(self: *const Self) ?RouteMetrics.Snapshot {
                            return self.route_metric_state.snapshot();
                        }

                        const Handler = struct {
                            self: *Self,
                            /// Requests that can't be parked (Windows).
                            pub fn handle(this: *Handler, req: *httpz.Request, res: *httpz.Response) void {
                                this.self.handleRequest(req, res) catch |e| {
                                    ErrorHandler.preQueue(this.self.io, e, req, res);
                                };
                            }
                            /// Everything else: the requests found in one read
                            /// (pipelined requests), enqueued together.
                            pub fn handleBatch(this: *Handler, reqs: []*httpz.Request, ress: []*httpz.Response) void {
                                this.self.handleBatch(reqs, ress);
                            }
                        };

                        const Self = @This();
                        pub const accepts = server.genAccepts(ET, EventType);

                        pub const Scheduler = struct {
                            parent: *Self,
                        };

                        pub fn init(io: std.Io) @This() {
                            return .{ .io = io };
                        }

                        pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
                            _ = allocator;
                            if (self.server) |s| {
                                s.deinit();
                                self.server_allocator.?.destroy(s);
                            }
                            if (self.request_blocks) |rb| {
                                rb.deinit();
                                self.server_allocator.?.destroy(rb);
                            }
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
                            if (!listen or jobs == 0) return;

                            const HandlerSelf = @This();
                            // `Io.Group.concurrent` needs a non-generic function
                            // (it builds an ArgsTuple), so bind the deps type here.
                            const Runner = struct {
                                fn run(s: *HandlerSelf, d: @TypeOf(deps), a: @TypeOf(allocator)) void {
                                    s.watch_inner(d, a);
                                }
                            };
                            try group.concurrent(io, Runner.run, .{ self, deps, allocator });
                        }

                        pub fn watch_inner(self: *@This(), deps: anytype, allocator: TaggedAllocator) void {
                            var sc = dep.scope(deps, key, allocator.allocator()) catch |e| {
                                std.log.err(
                                    "[{s}] Failed to build dependency scope: {t}; http driver not started.",
                                    .{ @tagName(key), e },
                                );
                                return;
                            };
                            defer sc.deinit();
                            const inj: *dep.DepCtx = &sc.ctx;
                            const alloc = allocator.allocatorFor("httpz") catch |e| {
                                std.log.err("[{s}] Failed to acquire the server allocator: {t}; http driver not started.", .{ @tagName(key), e });
                                return;
                            };
                            const conf = inj.require(*Config) catch unreachable;

                            const address: httpz.Config.Address = if (conf.unix_path) |p| blk: {
                                if (comptime !std.Io.net.has_unix_sockets) {
                                    std.log.err(
                                        "[{s}] unix_path set but the target has no unix sockets; http driver not started.",
                                        .{@tagName(key)},
                                    );
                                    return;
                                }
                                if (!std.fs.path.isAbsolute(p)) {
                                    std.log.err(
                                        "[{s}] unix_path must be absolute: '{s}'; http driver not started.",
                                        .{ @tagName(key), p },
                                    );
                                    return;
                                }
                                break :blk .{ .unix = p };
                            } else blk: {
                                const addr = std.Io.net.IpAddress.parse(conf.host, conf.port) catch {
                                    std.log.err(
                                        "[{s}] Invalid http bind address '{s}'; http driver not started.",
                                        .{ @tagName(key), conf.host },
                                    );
                                    return;
                                };
                                break :blk .{ .ip = addr };
                            };

                            self.handoff_spin = conf.handoff_spin;
                            self.enqueue_timeout_ns = conf.enqueueTimeoutNs();
                            if (comptime parks_requests) {
                                if (conf.request_memory) |bytes| {
                                    const rb = alloc.create(RequestBlocks) catch |e| {
                                        std.log.err("[{s}] Could not allocate request memory: {t}; http driver not started.", .{ @tagName(key), e });
                                        return;
                                    };
                                    // Waiting for a block is the same backpressure as waiting for queue space.
                                    rb.init(self.io, bytes, conf.request_block_size, .{ .nanoseconds = self.enqueue_timeout_ns }) catch |e| {
                                        alloc.destroy(rb);
                                        std.log.err("[{s}] Could not reserve {d} bytes of request memory: {t}; http driver not started.", .{ @tagName(key), bytes, e });
                                        return;
                                    };
                                    self.request_blocks = rb;
                                    self.server_allocator = alloc;
                                }
                            }
                            var handler = Handler{ .self = self };
                            const listener = listening: {
                                self.listener_mutex.lockUncancelable(self.io);
                                defer self.listener_mutex.unlock(self.io);
                                // `stop` came first, with no listener to stop.
                                if (self.stopping.load(.seq_cst)) return;

                                const _server = httpz.Server(*Handler).init(
                                    self.io,
                                    alloc,
                                    .{
                                        .address = address,
                                        .request = .{
                                            .max_pipeline = conf.max_pipeline,
                                            .lazy_read_size = conf.lazy_read_size,
                                            .max_body_size = conf.max_body_size,
                                            .buffer_size = conf.request_buffer_size,
                                            .block_source = if (self.request_blocks) |rb| rb.source() else null,
                                        },
                                        .thread_pool = .{
                                            .count = conf.poolThreads(),
                                            // No per-thread buffer: Request/Response
                                            // then live in the connection arena,
                                            // which is what lets them be parked.
                                            .buffer_size = if (parks_requests) 0 else null,
                                        },
                                        .workers = .{
                                            .count = conf.io_workers,
                                            .large_buffer_count = conf.large_buffer_count,
                                            .large_buffer_size = conf.large_buffer_size,
                                        },
                                    },
                                    &handler,
                                ) catch |e| {
                                    std.log.err("[{s}] Could not create the http server: {t}; http driver not started.", .{ @tagName(key), e });
                                    return;
                                };
                                self.server = alloc.create(httpz.Server(*Handler)) catch @panic("panic");
                                self.server_allocator = alloc;
                                self.server.?.* = _server;

                                break :listening startListener(self.server.?) catch |e| {
                                    std.log.err("[{s}] Could not start the listener thread: {t}; http driver not started.", .{ @tagName(key), e });
                                    return;
                                };
                            };
                            listener.join();
                        }

                        /// `httpz.Server.listenInNewThread`, with a listen
                        /// failure logged: returns once `srv` is up or its
                        /// `listen` has failed.
                        fn startListener(srv: *httpz.Server(*Handler)) !std.Thread {
                            const Listener = struct {
                                fn run(s: *httpz.Server(*Handler)) void {
                                    // Bind/listen failures (port in use, bad
                                    // socket dir) are not worth the process.
                                    s.listen() catch |e| {
                                        std.log.err("[{s}] Could not listen: {t}; http driver not started.", .{ @tagName(key), e });
                                    };
                                }
                            };
                            // `listen` locks `_mut` first and signals `_cond`
                            // once it is up, or on its way out.
                            srv._mut.lockUncancelable(srv.io);
                            defer srv._mut.unlock(srv.io);
                            const thread = try std.Thread.spawn(.{}, Listener.run, .{srv});
                            srv._cond.waitUncancelable(srv.io, &srv._mut);
                            return thread;
                        }

                        pub fn stop(self: *@This()) void {
                            self.listener_mutex.lockUncancelable(self.io);
                            defer self.listener_mutex.unlock(self.io);
                            self.stopping.store(true, .seq_cst);
                            if (comptime !parks_requests) {
                                // FIXME: This invalidates in-flight requests an causes segfaults during drainage if we still had http events queued.
                                if (self.server) |s| s.stop();
                                return;
                            }
                            // Queued requests still own their connections; the
                            // last one to finish stops the server.
                            if (self.in_flight.load(.seq_cst) == 0) self.stopServer();
                        }

                        fn stopServer(self: *@This()) void {
                            if (self.server_stopped.swap(true, .acq_rel)) return;
                            if (self.server) |s| s.stop();
                        }

                        /// Finish a parked response and release its in-flight slot.
                        fn finishParked(self: *@This(), res: *httpz.Response) void {
                            res.finish();
                            self.releaseInFlight();
                        }

                        fn releaseInFlight(self: *@This()) void {
                            if (self.in_flight.fetchSub(1, .seq_cst) == 1 and self.stopping.load(.seq_cst)) {
                                self.stopServer();
                            }
                        }

                        /// Route a request and build its event. `ready` is null for
                        /// a parked response, else what the waiting thread waits on.
                        /// The event owns its `described`: whoever doesn't get it
                        /// onto the queue calls `release`.
                        fn routeEvent(self: *@This(), req: *httpz.Request, res: *httpz.Response, ready: ?*State) !E {
                            const method: HttpTemplate.Parser.HttpVerb = switch (req.method) {
                                .CONNECT => .connect,
                                .DELETE => .delete,
                                .GET => .get,
                                .HEAD => .head,
                                .OPTIONS => .options,
                                .OTHER => {
                                    //FIXME: TRACE
                                    return error.MethodNotAllowed;
                                },
                                .PATCH => .patch,
                                .POST => .post,
                                .PUT => .put,
                            };

                            const match: struct { key: []const u8, captures: []const []const u8 } = out: switch (method) {
                                inline else => |m| {
                                    const f = comptime FilterRoutes(Routes, m);
                                    const depth = comptime blk: {
                                        var max: u64 = 0;
                                        for (f) |route| {
                                            max = @max(max, route.inner.path.len); // Over-allocating but reduces backwards branches. FIXME: This can be improved by shrink-fitting
                                        }
                                        break :blk max;
                                    };
                                    var buf: [depth][]const u8 = undefined;
                                    const match = Router.route(
                                        f,
                                        0,
                                        &buf,
                                        0,
                                        req.url.path[1..],
                                        0,
                                    ) orelse return error.NotFound;

                                    // The captures point into `buf`, which ends with this block.
                                    break :out .{
                                        .key = match.key,
                                        .captures = try res.arena.dupe([]const u8, match.captures),
                                    };
                                },
                            };

                            // FIXME: This will be returned as an enum directly after the rest of the refactor
                            const id = std.meta.stringToEnum(RouteKeys, match.key).?;

                            // Not the path of a route that keeps it out of the record.
                            const pattern: ?[]const u8 = inline for (Routes) |R| {
                                const p = comptime request_record.patternOf(R.inner.modifiers.norecord, R.inner.raw);
                                if (p != null and std.mem.eql(u8, R.inner.identifier, match.key)) break p;
                            } else null;

                            const correlation = req.header("x-correlation-id");
                            return .{
                                .event_type = @field(ET, @tagName(key) ++ "_recv"),
                                .event_data = @unionInit(EV, @tagName(key), .{ .recv = .{
                                    .req = req,
                                    .res = res,
                                    .id = id,
                                    .captures = match.captures,
                                    .ready = ready,
                                    .described = if (self.server_allocator) |a| request_record.describe(a, req, pattern) catch null else null,
                                } }),
                                .properties = .{
                                    .correlation_id = if (correlation) |c| core.event.CorrelationID.parse(c) orelse .unset else .unset,
                                },
                            };
                        }

                        /// Parked path: route every request in the batch, park the
                        /// routed ones and enqueue them with a single push. Requests
                        /// that fail routing are answered directly; httpz still
                        /// writes all responses in request order.
                        pub fn handleBatch(self: *@This(), reqs: []*httpz.Request, ress: []*httpz.Response) void {
                            if (comptime !parks_requests) unreachable;

                            // Count before checking `stopping`: pairs with stop()
                            // setting it before reading the count.
                            _ = self.in_flight.fetchAdd(@intCast(reqs.len), .seq_cst);
                            if (self.stopping.load(.seq_cst)) {
                                for (reqs, ress) |req, res| {
                                    res.conn.handover = .close;
                                    ErrorHandler.preQueue(self.io, error.QueueFull, req, res);
                                    self.releaseInFlight();
                                }
                                return;
                            }

                            var events: [httpz_max_pipeline]E = undefined;
                            var parked: [httpz_max_pipeline]*httpz.Response = undefined;
                            var n: usize = 0;
                            for (reqs, ress) |req, res| {
                                const ev = self.routeEvent(req, res, null) catch |e| {
                                    ErrorHandler.preQueue(self.io, e, req, res);
                                    self.releaseInFlight();
                                    continue;
                                };
                                // Park first: a consumer may pick the event up and
                                // finish the response before the push returns.
                                res.park() catch |e| {
                                    @field(ev.event_data, @tagName(key)).recv.release();
                                    ErrorHandler.preQueue(self.io, e, req, res);
                                    self.releaseInFlight();
                                    continue;
                                };
                                events[n] = ev;
                                parked[n] = res;
                                n += 1;
                            }
                            if (n == 0) return;

                            self.queue.?.tryPushMany(self.io, events[0..n], self.enqueue_timeout_ns) catch {
                                for (events[0..n], parked[0..n]) |ev, res| {
                                    const recv = @field(ev.event_data, @tagName(key)).recv;
                                    recv.release();
                                    ErrorHandler.preQueue(self.io, error.QueueFull, recv.req, res);
                                    self.finishParked(res);
                                }
                            };
                        }

                        /// Requests that can't be parked (Windows): enqueue, then
                        /// block this httpz thread until a consumer is done.
                        pub fn handleRequest(self: *@This(), req: *httpz.Request, res: *httpz.Response) !void {
                            if (comptime parks_requests) {
                                var reqs = [1]*httpz.Request{req};
                                var ress = [1]*httpz.Response{res};
                                return self.handleBatch(&reqs, &ress);
                            }

                            // The waiter is an httpz worker thread (not one of the Io's
                            // own), which `Io.Threaded` supports: the wait blocks the
                            // thread, it just cannot be canceled.
                            var ready: State = .waiting;

                            const ev = try self.routeEvent(req, res, &ready);
                            const slot = self.queue.?.tryPush(
                                self.io,
                                ev,
                                self.enqueue_timeout_ns,
                            ) catch {
                                @field(ev.event_data, @tagName(key)).recv.release();
                                return error.QueueFull;
                            };

                            // Spin briefly first: most requests finish in a few
                            // microseconds, well under the cost of a futex sleep and wake.
                            var spins: u32 = 0;
                            while (spins < self.handoff_spin) : (spins += 1) {
                                if (@atomicLoad(State, &ready, .acquire) == .done) return;
                                std.atomic.spinLoopHint();
                            }

                            // FIXME: This should be able to time out. As is, a request
                            // that never finishes permanently ties up this httpz thread,
                            // which can be abused for thread exhaustion. Once it can time
                            // out, a request still `.waiting` should be dropped from the
                            // queue (`slot.event_type = .noop`).
                            _ = slot;
                            while (true) {
                                const state = @atomicLoad(State, &ready, .acquire);
                                if (state == .done) break;
                                self.io.futexWaitUncancelable(State, &ready, state);
                            }
                        }

                        pub fn handle(self: *@This(), comptime ehint: ET, event: E, inj: *dep.DepCtx) anyerror!void {
                            const et: EventType = comptime @fromBackingInt(@intCast(@backingInt(ehint)));
                            const ev: EventValues = @field(event.event_data, @tagName(key));

                            const ep = EventPropertiesEx{
                                .attempts = event.properties.attempts,
                                .correlation_id = event.properties.correlation_id,
                                .type = comptime @tagName(ehint),
                                .driver = comptime @tagName(key),
                            };

                            try switch (et) {
                                inline .recv => inj.call_first(receive, .{
                                    self,
                                    ev.recv,
                                    ep,
                                }),
                            };
                        }

                        fn receive(
                            self: *@This(),
                            event: RequestData,
                            evprop: EventPropertiesEx,
                            injector: *dep.DepCtx,
                        ) anyerror!void {
                            if (event.ready) |ready| @atomicStore(State, ready, .accepted, .release);
                            const route = event.id;
                            // FIXME: We should only signal on the last attempt
                            defer if (event.ready) |ready| {
                                // The waiter may return as soon as it sees `.done`, so
                                // `event.ready` must not be read after this store. The wake
                                // only passes the address to the kernel; a stale wake is at
                                // worst a spurious wakeup, which the waiter's loop absorbs.
                                @atomicStore(State, ready, .done, .release);
                                self.io.futexWake(State, ready, 1);
                            } else {
                                // Parked: writes the response and hands the
                                // connection back to httpz. `event.req`/`res`
                                // are invalid afterwards.
                                self.finishParked(event.res);
                            };

                            // How it went, for the record. Runs like the metrics
                            // below, while the response can still be read.
                            var failure: ?anyerror = null;
                            defer if (injector.require(*core.event.Properties)) |props| {
                                props.http_status = event.res.status;
                                props.finish(self.io, failure);
                            } else |_| {};

                            var evp = evprop;
                            if (comptime Routes.len != 0) {
                                switch (route) {
                                    inline else => |e| {
                                        const R = comptime Routes[@backingInt(e)];
                                        evp.correlation_id = (try core.event.stampRoute(injector, client_name, @tagName(Root.kind), @tagName(key), R.id)).correlation_id;
                                    },
                                }
                            }

                            event.res.header("x-correlation-id", try event.res.arena.print("{f}", .{evp.correlation_id}));
                            // Run after postQueue maps handler errors, but before the
                            // earlier defer wakes the waiter or releases the response.
                            defer if (metrics_enabled and Routes.len != 0) {
                                switch (route) {
                                    inline else => |tag| self.route_metric_state.slot(@backingInt(tag), route_metrics.Responses)
                                        .record(route_metrics.StatusClass.fromStatus(event.res.status)),
                                }
                            };

                            self.dispatchRequest(
                                route,
                                injector,
                                evp,
                                @constCast(&event),
                            ) catch |e| {
                                // The error handler may well answer it and be done.
                                failure = e;
                                const final = ErrorHandler.postQueue(self.io, e, event.req, event.res);
                                if (final) |f| return f;
                            };
                        }

                        fn dispatchRequest(
                            self: *Self,
                            k: RouteKeys,
                            inj: *dep.DepCtx,
                            evprop: EventPropertiesEx,
                            event: *RequestData,
                        ) anyerror!void {
                            if (comptime Routes.len == 0) return error.NoRoutes;
                            switch (k) {
                                inline else => |e| {
                                    const idx = comptime @backingInt(e);
                                    const R = comptime Routes[idx];
                                    const RCtx = comptime @FieldType(CallContext, @tagName(e));
                                    var rctx: RCtx = undefined;

                                    const allocator: std.mem.Allocator = event.res.arena;

                                    rctx.request = event.req;
                                    rctx.response = event.res;

                                    if (comptime @hasField(RCtx, "body")) {
                                        const Body = @FieldType(RCtx, "body");
                                        // Left on the connection (`Config.lazy_read_size`):
                                        // what is in memory is only its beginning.
                                        if (event.req.unread_body > 0) {
                                            // Or finishing the request would read the rest.
                                            event.res.keepalive = false;
                                            return error.BodyTooBig;
                                        }
                                        if (comptime @hasDecl(Body, "read")) {
                                            rctx.body = try Body.read(allocator, event.req.reader(5000));
                                        } else {
                                            const parsed: anyerror!?Body = if (comptime core.codec.zpackDecodable(Body)) blk: {
                                                // A schema, which says how it comes.
                                                const bytes = event.req.body() orelse break :blk null;
                                                const decoded = core.codec.decodePayload(Body, allocator, bytes, event.req.header("content-type")) catch |err| break :blk err;
                                                break :blk decoded.value;
                                            } else event.req.json(Body);
                                            rctx.body = parsed catch |err| {
                                                std.log.warn(
                                                    "Failed to parse body: {t}",
                                                    .{err},
                                                );
                                                return error.InvalidBody;
                                            } orelse return error.NoBody;
                                        }
                                    }
                                    if (comptime @hasField(RCtx, "query")) {
                                        const Query = @FieldType(RCtx, "query");
                                        rctx.query = std.mem.zeroInit(Query, .{});
                                        const required_params = comptime blk: {
                                            var i = 0;
                                            for (metac.fields(Query)) |field| {
                                                const is_required = field.defaultValue() == null;
                                                i += if (is_required) 1 else 0;
                                            }
                                            break :blk i;
                                        };
                                        var set_params: usize = 0;
                                        var q = try event.req.query();
                                        if (q.len < required_params) {
                                            // TODO: Better error messaging.
                                            return error.BadQuery;
                                        }
                                        var it = q.iterator();
                                        outer: while (it.next()) |kv| {
                                            inline for (metac.fields(Query)) |field| {
                                                if (std.mem.eql(u8, field.name, kv.key)) {
                                                    switch (field.type) {
                                                        []const u8, []u8 => {
                                                            @field(rctx.query, field.name) = kv.value;
                                                            set_params += 1;
                                                            continue :outer;
                                                        },
                                                        else => |t| {
                                                            if (comptime @hasDecl(t, "deserialize")) {
                                                                @field(rctx.query, field.name) = t.deserialize(kv.value);
                                                                set_params += 1;
                                                                continue :outer;
                                                            } else {
                                                                @compileError("(TODO better error): Invalid query type. Not serializable.");
                                                            }
                                                        },
                                                    }
                                                }
                                            }
                                            // TODO: better error
                                            return error.InvalidQueryParameter;
                                        }
                                        if (set_params < required_params) {
                                            // TODO: better error
                                            return error.BadQuery;
                                        }
                                    }
                                    if (comptime @hasField(RCtx, "captures")) {
                                        const Captures = @FieldType(RCtx, "captures");
                                        rctx.captures = std.mem.zeroInit(Captures, .{});
                                        const inner = R.inner;
                                        comptime var set_captures: usize = 0;
                                        outer: inline for (inner.path) |segment| {
                                            switch (segment) {
                                                .capture => |c| {
                                                    const CType = @FieldType(Captures, c.name);
                                                    switch (CType) {
                                                        []const u8, []u8 => {
                                                            @field(rctx.captures, c.name) = event.captures[set_captures];
                                                            set_captures += 1;
                                                            continue :outer;
                                                        },
                                                        u64,
                                                        u32,
                                                        u16,
                                                        u8,
                                                        i64,
                                                        i32,
                                                        i16,
                                                        i8,
                                                        usize,
                                                        isize,
                                                        => |t| {
                                                            @field(rctx.captures, c.name) = std.fmt.parseInt(t, event.captures[set_captures], 10) catch return error.NotFound;
                                                            set_captures += 1;
                                                            continue :outer;
                                                        },
                                                        else => |t| {
                                                            if (comptime @hasDecl(t, "deserialize")) {
                                                                @field(rctx.captures, c.name) = t.deserialize(event.captures[set_captures]) catch return error.NotFound;
                                                                set_captures += 1;
                                                                continue :outer;
                                                            } else {
                                                                @compileError("(TODO better error): Invalid capture type. Not serializable.");
                                                            }
                                                        },
                                                    }
                                                },
                                                else => {},
                                            }
                                        }
                                    }

                                    const result = try self.route_metric_state.call(idx, self.io, R.call, .{ inj, rctx, evprop });

                                    const typed: *R.Return = @ptrCast(@alignCast(result));
                                    if (comptime @typeInfo(R.Return) == .@"struct" and
                                        @hasDecl(R.Return, "writeAs"))
                                    {
                                        event.res.header("Vary", "Accept");
                                        try typed.writeAs(core.codec.negotiate(event.req.header("accept"), .zpack), event.res);
                                    } else if (comptime @typeInfo(R.Return) == .@"struct" and
                                        @hasDecl(R.Return, "write"))
                                    {
                                        try typed.write(try inj.require(std.Io), event.res.writer(), event.res);
                                    } else {
                                        try event.res.json(typed, .{});
                                    }
                                },
                            }
                        }
                    };
                }
            };
        }
    };

    return H.HttpHandler;
}

pub fn FilterRoutes(comptime Rs: []const type, comptime method: HttpTemplate.Parser.HttpVerb) []const type {
    const count = comptime blk: {
        @setEvalBranchQuota(Rs.len * 100 + 1000);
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

pub const CapabilityType = enum {
    method,
    route,
    response,
    // TODO: query, captures, parameters?
};

pub const Capability = union(CapabilityType) {
    method: HttpTemplate.Parser.HttpVerb,
    route: HttpTemplate.RouteGen.Route,
    response: type,
};

pub fn RouteBase(
    comptime m: HttpTemplate.Parser.HttpVerb,
    comptime route: HttpTemplate.RouteGen.Route,
    comptime HandlerFac: anytype,
    comptime ReturnType: type,
    comptime ev_id: @EnumLiteral(),
    comptime md: anytype,
) type {
    return struct {
        pub const Handler = HandlerFac(@This());
        pub const event_id = ev_id;
        pub const method = m;
        pub const inner = route;
        pub const id = route.identifier;
        pub const metadata = md;
        pub const supports_route_metrics = true;

        pub const CallContext = Handler.CallContext;
        pub const Dependencies = Handler.Dependencies;
        pub const Return = ReturnType;
        pub const call = Handler.call;
        pub const name = Handler.name;

        /// First metadata entry of type `T`, or null. Middleware attaches
        /// typed entries via `wrapWith`; consumers (docgen, provenance)
        /// match on the entry's type.
        pub fn getMeta(comptime T: type) ?T {
            inline for (md) |entry| {
                if (@TypeOf(entry) == T) return entry;
            }
            return null;
        }

        pub fn swap(comptime NextHandler: anytype) type {
            return RouteBase(
                m,
                route,
                NextHandler,
                Return,
                event_id,
                md,
            );
        }

        pub fn wrap(comptime NextHandlerFac: anytype) type {
            return RouteBase(
                m,
                route,
                NextHandlerFac(HandlerFac).make, // FIXME: This is very gross.
                Return,
                event_id,
                md,
            );
        }

        /// `wrap`, but the middleware also records a typed metadata entry on
        /// the route, so wrapping and declaring (for docs/introspection) are
        /// a single act.
        pub fn wrapWith(comptime NextHandlerFac: anytype, comptime meta_entry: anytype) type {
            return RouteBase(
                m,
                route,
                NextHandlerFac(HandlerFac).make,
                Return,
                event_id,
                md ++ .{meta_entry},
            );
        }

        /// Copy of this route with the metadata tuple replaced. Synthetic
        /// routes derived via `swap` (e.g. CORS preflight) use this to shed
        /// metadata that only applies to the original route.
        pub fn withMeta(comptime new_md: anytype) type {
            return RouteBase(
                m,
                route,
                HandlerFac,
                Return,
                event_id,
                new_md,
            );
        }

        pub fn requires(comptime ct: anytype) void {
            if (comptime !meta.hasKey(CapabilityType, ct)) {
                @compileError(
                    "Required capability '" ++ @tagName(ct) ++ "' is not supported by HTTP routes.",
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
                inline .method => |mt| RouteBase(
                    mt,
                    route,
                    HandlerFac,
                    Return,
                    ev_id,
                    md,
                ),
                inline .route => |rt| RouteBase(
                    m,
                    rt,
                    HandlerFac,
                    Return,
                    ev_id,
                    md,
                ),
                inline .response => |Resp| RouteBase(
                    m,
                    route,
                    HandlerFac,
                    Resp,
                    ev_id,
                    md,
                ),
            };
        }

        pub fn query(comptime ct: anytype) @FieldType(
            Capability,
            @tagName(ct),
        ) {
            requires(ct);
            return switch (ct) {
                .method => m,
                .route => route,
                .response => Return,
                else => unreachable,
            };
        }
    };
}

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

fn hasRouteParameters(comptime path: []const HttpTemplate.RouteGen.Segment) bool {
    for (path) |segment| {
        switch (segment) {
            .parameter => return true,
            .compound => |inner| if (hasRouteParameters(inner)) return true,
            else => {},
        }
    }
    return false;
}

pub fn RouteParser(comptime Context: type) type {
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

        fn http(
            comptime self: @This(),
            comptime route: HttpTemplate.RouteGen.Route,
            comptime f: anytype,
        ) @This() {
            const fargs = metac.params(@TypeOf(f));

            const __CallContext = fargs[0].type orelse
                @compileError("HTTP routes NEED to pass a context parameter.");

            if (comptime !@hasField(__CallContext, "request")) {
                @compileError("HTTP routes NEED to accept a `request: " ++ @typeName(Request) ++ "`\n\tRoute: " ++ route.identifier);
            }

            if (comptime @FieldType(__CallContext, "request") != *Request) {
                @compileError("HTTP routes expect their `request` context parameter to be of type `" ++ @typeName(Request) ++ "`\n\tRoute: " ++ route.identifier);
            }

            if (comptime !@hasField(__CallContext, "response")) {
                @compileError("HTTP routes NEED to accept a `response: " ++ @typeName(Response) ++ "`\n\tRoute: " ++ route.identifier);
            }

            if (comptime @FieldType(__CallContext, "response") != *Response) {
                @compileError("HTTP routes expect their `response` context parameter to be of type `" ++ @typeName(Response) ++ "`\n\tRoute: " ++ route.identifier);
            }

            const __Dependencies = comptime blk: {
                var deps: [fargs.len - 1]type = undefined;
                for (fargs[1..fargs.len], 0..) |a, i| {
                    deps[i] = a.type.?; // TODO: check when this could ever be null. How even?
                }
                break :blk deps;
            };

            const H = struct {
                pub fn make(comptime Base: type) type {
                    return struct {
                        pub const CallContext = __CallContext;

                        pub const Dependencies = __Dependencies ++ .{
                            core.mem.ScopedAllocator,
                            TaggedAllocator,
                        } ++ if (hasRouteParameters(route.path)) .{
                            //FIXME: This should not be a pointer
                            *Context,
                        } else .{};

                        pub fn name(inj: *dep.DepCtx) ![]const u8 {
                            const allocator = (try inj.require(TaggedAllocator)).allocator();
                            return allocator.print(
                                "http: {t} {s}",
                                .{
                                    Base.method,
                                    Base.id,
                                },
                            );
                        }

                        pub fn call(
                            inj: *dep.DepCtx,
                            context: CallContext,
                            evprop: EventPropertiesEx,
                        ) anyerror!HttpMessage {
                            // TODO: If any of the requested types for injection are
                            // EventProperties we should inject this instead of pushing it to the
                            // injector.
                            _ = evprop;
                            var args: std.meta.ArgsTuple(@TypeOf(f)) = undefined;
                            const ReturnType = klib.meta.Result(f);
                            if (comptime metac.fields(@TypeOf(args)).len == 0) {
                                @compileError("HTTP routes need at least one parameter for the request context");
                            }

                            args[0] = context;

                            inline for (1..args.len) |i| {
                                args[i] = try inj.require(@TypeOf(args[i]));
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
                            return handlePublish(
                                ReturnType,
                                result,
                                alloc,
                            );
                        }
                    };
                }
            };

            const ReturnType = klib.meta.Result(f);
            const ActualResultType =
                switch (comptime @typeInfo(ReturnType)) {
                    .optional => |o| o.child,
                    else => ReturnType,
                };

            const RB = RouteBase(
                route.method,
                route,
                H.make,
                ActualResultType,
                .recv,
                .{},
            );

            return self.extend(RB);
        }

        fn handlePublish(
            comptime ResultType: type,
            result: anytype,
            alloc: std.mem.Allocator,
        ) !HttpMessage {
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

            const ptr = try alloc.create(ActualResultType);
            ptr.* = actual_result;

            return @ptrCast(@alignCast(ptr));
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
                @setEvalBranchQuota(20000);
                if (@typeInfo(@TypeOf(f)) != .@"fn") {
                    @compileError("parseAs expects a function handler for route '" ++ template ++ "'");
                }
                const tmpl = HttpTemplate.RouteGen.genFor(Context, @TypeOf(f), template);

                switch (tmpl.method) {
                    else => {
                        return self.http(tmpl, f);
                    },
                }
            }
        }
    };
}

comptime {
    const Drv = Driver
        .new(.http)
        .config("null")
        .error_handler(DefaultErrorHandler)
        .jobs(1)
        .listen(true)
        .routes(&.{})
        .build();

    core.driver.AssertDriver(Drv, .http);
}

// Ref all decls — non-recursive at the root: http re-exports httpz's Request/Response,
// and recursing those would crawl the whole httpz dependency. Our own sub-files
// (response.zig, default_error_handler.zig, ...) recurse themselves, and the
// generics below are instantiated explicitly.
comptime {
    std.testing.refAllDecls(@This());

    const Context = struct { request_id: u64 = 0 };

    const Rs = struct {
        pub fn @"GET /ref @refGet"(ctx: struct {
            request: *Request,
            response: *Response,
        }) []const u8 {
            _ = ctx;
            return "";
        }
        pub fn @"POST /ref/{id} @refPost"(ctx: struct {
            request: *Request,
            response: *Response,
            captures: struct { id: u64 },
        }, dependency: i64) []const u8 {
            _ = ctx;
            _ = dependency;
            return "";
        }
        // The declarative capture context must go through the same
        // capture-filling path as a hand-written one.
        pub fn @"PUT /ref/{id} @refPut"(ctx: data.Captured(struct { name: []const u8 }, struct { id: []const u8 })) []const u8 {
            return ctx.captures.id;
        }
    };

    const Rts = From(Rs, Context);

    // Routes without `[parameter]` segments must not require the context...
    for (Rts) |R| {
        for (R.Dependencies) |D| {
            if (D == *Context) @compileError("BUG: Context required without route parameters");
        }
    }

    // ...while routes with them must.
    const Prs = From(struct {
        pub fn @"GET /par/[request_id] @refPar"(ctx: struct {
            request: *Request,
            response: *Response,
        }) []const u8 {
            _ = ctx;
            return "";
        }
    }, Context);
    const requires_context = blk: {
        for (Prs[0].Dependencies) |D| {
            if (D == *Context) break :blk true;
        }
        break :blk false;
    };
    if (!requires_context) @compileError("BUG: Route with parameters must require the context");

    const R1 = Rts[0];
    R1.requires(.method);
    R1.requires(.route);
    R1.requires(.response);
    if (R1.satisfies(.nothing)) @compileError("BUG: Incorrect constraint return");

    const R2 = R1.mod(.{ .method = .post });
    if (R2.query(.method) != .post) @compileError("BUG: Wrong method");

    const rt = R1.query(.route);
    const R3 = R1.mod(.{ .route = rt });
    _ = R3.query(.route);

    const R4 = R1.mod(.{ .response = u8 });
    if (R4.query(.response) != u8) @compileError("BUG: Wrong response type");

    // Metadata channel: empty by default, attached via wrapWith, threaded
    // through swap/wrap/mod, replaced by withMeta, matched by type in getMeta.
    if (R1.metadata.len != 0) @compileError("BUG: Fresh route has metadata");
    if (R1.getMeta(security.SecurityRequirement) != null) @compileError("BUG: getMeta on empty metadata");

    const Identity = struct {
        pub fn create(comptime HandlerFac: anytype) type {
            return struct {
                pub fn make(comptime Base: type) type {
                    return HandlerFac(Base);
                }
            };
        }
    };

    const R5 = R1.wrapWith(Identity.create, security.SecurityRequirement{ .scheme = "bearer" });
    const req = R5.getMeta(security.SecurityRequirement) orelse @compileError("BUG: wrapWith dropped metadata");
    if (!std.mem.eql(u8, req.scheme, "bearer")) @compileError("BUG: Wrong metadata entry");
    if (R5.wrap(Identity.create).getMeta(security.SecurityRequirement) == null) @compileError("BUG: wrap dropped metadata");
    if (R5.mod(.{ .method = .post }).getMeta(security.SecurityRequirement) == null) @compileError("BUG: mod dropped metadata");
    const DummyFac = struct {
        pub fn make(comptime Base: type) type {
            _ = Base;
            return struct {};
        }
    };
    if (R5.swap(DummyFac.make).getMeta(security.SecurityRequirement) == null) @compileError("BUG: swap dropped metadata");
    if (R5.withMeta(.{}).getMeta(security.SecurityRequirement) != null) @compileError("BUG: withMeta kept metadata");

    _ = FilterRoutes(Rts, .get);

    // Exercise the cors middleware and force analysis of the wrapped/preflight
    // route call bodies (only their types are built by `cors` itself).
    const cors_routes = middleware.cors(Rts);
    for (cors_routes) |CR| {
        _ = &CR.call;
    }

    // Exercise the router (only ever called from the un-analysed handleRequest body).
    var capture_buf: [8][]const u8 = undefined;
    _ = Router.route(Rts, 0, &capture_buf, 0, "ref", 0);

    const Drv = Driver
        .new(.http)
        .config("null")
        .error_handler(DefaultErrorHandler)
        .jobs(1)
        .listen(true)
        .routes(Rts)
        .build();

    const Ds = core.driver.Drivers.new().client(.{ .name = "test" }).registerHandler(Drv);

    const ET = Ds.EventList();
    const EV = Ds.EventValues();
    const E = Event(ET, EV);

    _ = Ds.Handlers(ET, EV)[0];
    const Sch = Ds.SchedulerMap();
    _ = Sch(.http);

    _ = E;
}

test "parseAs builds routes from comptimePrint-computed templates" {
    const Context = struct { request_id: u64 = 0 };

    const Kind = struct {
        pub const name = "file";
    };

    const H = struct {
        fn get(ctx: struct {
            request: *Request,
            response: *Response,
        }) []const u8 {
            _ = ctx;
            return "";
        }
        fn post(ctx: struct {
            request: *Request,
            response: *Response,
            captures: struct { id: u64 },
        }, dependency: i64) []const u8 {
            _ = ctx;
            _ = dependency;
            return "";
        }
        fn par(ctx: struct {
            request: *Request,
            response: *Response,
        }) []const u8 {
            _ = ctx;
            return "";
        }
    };

    const get_tmpl = comptime std.fmt.comptimePrint("GET /media/{s} @{s}List", .{ Kind.name, Kind.name });
    const post_tmpl = comptime std.fmt.comptimePrint("POST /media/{s}/{{id}} @{s}Update", .{ Kind.name, Kind.name });
    const par_tmpl = comptime std.fmt.comptimePrint("GET /media/{s}/[request_id]", .{Kind.name});

    const Rts = comptime blk: {
        var rp = RouteParser(Context){ .routes = &.{} };
        rp = rp.parseAs(get_tmpl, H.get);
        rp = rp.parseAs(post_tmpl, H.post);
        rp = rp.parseAs(par_tmpl, H.par);
        break :blk rp.routes;
    };

    try std.testing.expectEqual(3, Rts.len);

    const Get = Rts[0];
    const Post = Rts[1];
    const Par = Rts[2];

    try std.testing.expectEqual(.get, Get.method);
    try std.testing.expectEqualStrings("fileList", Get.id);
    try std.testing.expectEqualStrings("GET /media/file @fileList", Get.inner.raw);
    try std.testing.expectEqual(2, Get.inner.path.len);
    try std.testing.expectEqualStrings("media", Get.inner.path[0].static);
    try std.testing.expectEqualStrings("file", Get.inner.path[1].static);

    try std.testing.expectEqual(.post, Post.method);
    try std.testing.expectEqualStrings("fileUpdate", Post.id);
    try std.testing.expectEqualStrings("id", Post.inner.path[2].capture.name);
    try std.testing.expectEqual(u64, Post.inner.path[2].capture.type);

    try std.testing.expectEqualStrings("GET /media/file/[request_id]", Par.id);
    try std.testing.expectEqualStrings(Par.inner.raw, Par.id);
    try std.testing.expectEqual(u64, Par.inner.path[2].parameter.type);

    comptime {
        for (.{ Get, Post }) |R| {
            for (R.Dependencies) |D| {
                if (D == *Context) @compileError("BUG: Context required without route parameters");
            }
        }
    }
    const par_needs_context = comptime blk: {
        for (Par.Dependencies) |D| {
            if (D == *Context) break :blk true;
        }
        break :blk false;
    };
    try std.testing.expect(par_needs_context);

    const Decl = struct {
        pub fn @"GET /media/file @fileList"(ctx: struct {
            request: *Request,
            response: *Response,
        }) []const u8 {
            _ = ctx;
            return "";
        }
    };
    const FromRts = comptime From(Decl, Context);
    try std.testing.expectEqualStrings(FromRts[0].id, Get.id);
    try std.testing.expectEqualStrings(FromRts[0].inner.raw, Get.inner.raw);
    try std.testing.expectEqual(FromRts[0].inner.path.len, Get.inner.path.len);

    var capture_buf: [8][]const u8 = undefined;
    const hit = Router.route(Rts, 0, &capture_buf, 0, "media/file", 0);
    _ = hit;

    comptime {
        for (Rts) |R| {
            _ = &R.call;
        }
        const cors_routes = middleware.cors(&.{ Get, Post });
        for (cors_routes) |CR| {
            _ = &CR.call;
        }

        const Drv = Driver
            .new(.http)
            .config("null")
            .error_handler(DefaultErrorHandler)
            .jobs(1)
            .listen(true)
            .routes(Rts)
            .build();

        const Ds = core.driver.Drivers.new().client(.{ .name = "test" }).registerHandler(Drv);

        const ET = Ds.EventList();
        const EV = Ds.EventValues();
        _ = Event(ET, EV);
        _ = Ds.Handlers(ET, EV)[0];
        _ = Ds.SchedulerMap()(.http);
    }
}

test "a route with a body refuses one that was left on the connection" {
    const Routes = comptime From(struct {
        pub fn @"POST /typed @typed"(ctx: struct {
            request: *Request,
            response: *Response,
            body: struct { n: u32 },
        }) !u32 {
            return ctx.body.n;
        }
    }, void);
    const D = comptime core.DriverRegistry.new().client(.{ .name = "lazy-test" })
        .registerHandler(Driver.new(.http).config("http").error_handler(DefaultErrorHandler).routes(Routes).build());
    const ET = D.EventList();
    var handler = D.Handlers(ET, D.EventValues())[1].init(std.testing.io);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var props: core.event.Properties = .{ .correlation_id = .newRoot(std.testing.io, 0, 123) };
    var scoped: mem.ScopedAllocator = .{ .value = arena.allocator() };
    var io = std.testing.io;
    var binders = [_]dep.StaticBinder{
        .{ .ptr = &props, .tag = "all" },
        .{ .ptr = &scoped, .tag = "all" },
        .{ .ptr = &io, .tag = "all" },
    };
    var inj: dep.DepCtx = .{ .cache = .empty, .static = &binders, .value = &.{} };
    defer inj.cache.deinit(std.testing.allocator);
    try inj.cache.put(std.testing.allocator, klib.meta.typeId(*core.event.Properties), .{ .static_ctx = 0 });
    try inj.cache.put(std.testing.allocator, klib.meta.typeId(mem.ScopedAllocator), .{ .static_ctx = 1 });
    try inj.cache.put(std.testing.allocator, klib.meta.typeId(std.Io), .{ .static_ctx = 2 });

    for ([_]usize{ 0, 1 }) |unread| {
        var fixture = httpz.testing.init(.{});
        defer fixture.deinit();
        fixture.req.method = .POST;
        fixture.url("/typed");
        fixture.body("{\"n\": 7}");
        // The body in memory is complete either way, so only the count of
        // what is still on the connection tells the two apart.
        fixture.req.unread_body = unread;
        var ready: State = .waiting;
        const event = try handler.routeEvent(fixture.req, fixture.res, &ready);
        try handler.handle(.http_recv, event, &inj);
        try std.testing.expectEqual(@as(u16, if (unread == 0) 200 else 413), fixture.res.status);
        try std.testing.expectEqual(unread == 0, fixture.res.keepalive);
        // Not on a real connection: nothing is left to drain.
        fixture.req.unread_body = 0;
    }
}

test "Payload: zpack unless the client wants JSON, both ways" {
    const User = core.schema.User.V1;
    const Routes = comptime From(struct {
        pub fn @"POST /user @user"(ctx: struct {
            request: *Request,
            response: *Response,
            body: User,
        }) !data.Payload(User, &.{ 200, 404 }) {
            if (ctx.body.id.len == 0) return .{ .value = .{ .not_found = .{ .type = error.NoId, .title = "No id", .instance = "/user" } } };
            return .{ .value = .{ .ok = ctx.body } };
        }
    }, void);
    const D = comptime core.DriverRegistry.new().client(.{ .name = "payload-test" })
        .registerHandler(Driver.new(.http).config("http").error_handler(DefaultErrorHandler).routes(Routes).build());
    const ET = D.EventList();
    var handler = D.Handlers(ET, D.EventValues())[1].init(std.testing.io);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var props: core.event.Properties = .{ .correlation_id = .newRoot(std.testing.io, 0, 123) };
    var scoped: mem.ScopedAllocator = .{ .value = arena.allocator() };
    var io = std.testing.io;
    var binders = [_]dep.StaticBinder{
        .{ .ptr = &props, .tag = "all" },
        .{ .ptr = &scoped, .tag = "all" },
        .{ .ptr = &io, .tag = "all" },
    };
    var inj: dep.DepCtx = .{ .cache = .empty, .static = &binders, .value = &.{} };
    defer inj.cache.deinit(std.testing.allocator);
    try inj.cache.put(std.testing.allocator, klib.meta.typeId(*core.event.Properties), .{ .static_ctx = 0 });
    try inj.cache.put(std.testing.allocator, klib.meta.typeId(mem.ScopedAllocator), .{ .static_ctx = 1 });
    try inj.cache.put(std.testing.allocator, klib.meta.typeId(std.Io), .{ .static_ctx = 2 });

    const user: User = .{ .hostname = "h", .username = "u", .id = "7" };
    const packed_user = try core.codec.encodePayload(user, arena.allocator(), .zpack);
    const json_user = try core.codec.encodePayload(user, arena.allocator(), .json);
    const nobody = try core.codec.encodePayload(@as(User, .{ .hostname = "h", .username = "u", .id = "" }), arena.allocator(), .zpack);
    for ([_]struct { core.codec.EncodedPayload, ?[]const u8, u16, []const u8 }{
        .{ packed_user, null, 200, core.schema.content_type_zpack },
        .{ json_user, "*/*", 200, core.schema.content_type_zpack },
        .{ packed_user, "application/json", 200, core.schema.content_type_json },
        // Problem details are JSON (RFC 7807), whatever the client takes.
        .{ nobody, null, 404, core.schema.content_type_json },
        .{ .{ .body = "ZPCK, but not really", .content_type = core.schema.content_type_zpack }, null, 400, "" },
    }) |case| {
        var fixture = httpz.testing.init(.{});
        defer fixture.deinit();
        fixture.req.method = .POST;
        fixture.url("/user");
        fixture.header("content-type", case[0].content_type);
        if (case[1]) |accept| fixture.header("accept", accept);
        fixture.body(case[0].body);
        var ready: State = .waiting;
        const event = try handler.routeEvent(fixture.req, fixture.res, &ready);
        try handler.handle(.http_recv, event, &inj);
        try std.testing.expectEqual(case[2], fixture.res.status);
        if (case[2] == 400) continue;
        try std.testing.expectEqualStrings(case[3], fixture.res.headers.get("Content-Type").?);
        try std.testing.expectEqualStrings("Accept", fixture.res.headers.get("Vary").?);
        if (case[2] != 200) continue;
        const back = try core.codec.decodePayload(User, std.testing.allocator, fixture.res.buffer.writer.buffered(), case[3]);
        defer back.deinit();
        try std.testing.expectEqualStrings("7", back.value.id);
    }
}

test "wildcard routes reach their handler with the rest of the path" {
    const Routes = comptime From(struct {
        pub fn @"GET /files/{id}/{*rest} @files"(ctx: struct {
            request: *Request,
            response: *Response,
            captures: struct { id: u64, rest: []const u8 },
        }) ![]const u8 {
            try std.testing.expectEqual(@as(u64, 7), ctx.captures.id);
            return ctx.captures.rest;
        }
    }, void);
    const D = comptime core.DriverRegistry.new().client(.{ .name = "wildcard-test" })
        .registerHandler(Driver.new(.http).config("http").error_handler(DefaultErrorHandler).routes(Routes).build());
    const ET = D.EventList();
    var handler = D.Handlers(ET, D.EventValues())[1].init(std.testing.io);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var props: core.event.Properties = .{ .correlation_id = .newRoot(std.testing.io, 0, 123) };
    var scoped: mem.ScopedAllocator = .{ .value = arena.allocator() };
    var io = std.testing.io;
    var binders = [_]dep.StaticBinder{
        .{ .ptr = &props, .tag = "all" },
        .{ .ptr = &scoped, .tag = "all" },
        .{ .ptr = &io, .tag = "all" },
    };
    var inj: dep.DepCtx = .{ .cache = .empty, .static = &binders, .value = &.{} };
    defer inj.cache.deinit(std.testing.allocator);
    try inj.cache.put(std.testing.allocator, klib.meta.typeId(*core.event.Properties), .{ .static_ctx = 0 });
    try inj.cache.put(std.testing.allocator, klib.meta.typeId(mem.ScopedAllocator), .{ .static_ctx = 1 });
    try inj.cache.put(std.testing.allocator, klib.meta.typeId(std.Io), .{ .static_ctx = 2 });

    // The query string is not part of the path.
    inline for (.{
        .{ "/files/7/a/b.txt?q=c/d", "\"a/b.txt\"" },
        .{ "/files/7", "\"\"" },
    }) |case| {
        var fixture = httpz.testing.init(.{});
        defer fixture.deinit();
        fixture.url(case[0]);
        var ready: State = .waiting;
        const event = try handler.routeEvent(fixture.req, fixture.res, &ready);
        try handler.handle(.http_recv, event, &inj);
        try std.testing.expectEqual(@as(u16, 200), fixture.res.status);
        try fixture.expectBody(case[1]);
    }

    // CORS preflight routes are generated for wildcard paths too.
    const preflight = comptime FilterRoutes(middleware.cors(Routes), .options);
    var capture_buf: [3][]const u8 = undefined;
    const match = Router.route(preflight, 0, &capture_buf, 0, "files/7/a/b", 0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("[CORS] files", match.key);
}

test "cors: what a script of another origin gets to see" {
    const Routes = comptime middleware.cors(From(struct {
        pub fn @"POST /it @it"(ctx: struct { request: *Request, response: *Response }) ![]const u8 {
            if (ctx.request.header("authorization") == null) return error.Unauthorized;
            return "";
        }
    }, void));
    const D = comptime core.DriverRegistry.new().client(.{ .name = "cors-test" })
        .registerHandler(Driver.new(.http).config("http").error_handler(DefaultErrorHandler).routes(Routes).build());
    const ET = D.EventList();
    var handler = D.Handlers(ET, D.EventValues())[1].init(std.testing.io);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var props: core.event.Properties = .{ .correlation_id = .newRoot(std.testing.io, 0, 123) };
    var scoped: mem.ScopedAllocator = .{ .value = arena.allocator() };
    var io = std.testing.io;
    var conf: middleware.Cors.Config = .{ .allowed_origins = &.{"https://*.example.org"}, .exposed_headers = &.{ "X-One", "X-Two" } };
    var binders = [_]dep.StaticBinder{
        .{ .ptr = &props, .tag = "all" },
        .{ .ptr = &scoped, .tag = "all" },
        .{ .ptr = &io, .tag = "all" },
        .{ .ptr = &conf, .tag = "all" },
    };
    var inj: dep.DepCtx = .{ .cache = .empty, .static = &binders, .value = &.{} };
    defer inj.cache.deinit(std.testing.allocator);
    try inj.cache.put(std.testing.allocator, klib.meta.typeId(*core.event.Properties), .{ .static_ctx = 0 });
    try inj.cache.put(std.testing.allocator, klib.meta.typeId(mem.ScopedAllocator), .{ .static_ctx = 1 });
    try inj.cache.put(std.testing.allocator, klib.meta.typeId(std.Io), .{ .static_ctx = 2 });
    try inj.cache.put(std.testing.allocator, klib.meta.typeId(*middleware.Cors.Config), .{ .static_ctx = 3 });

    const Case = struct { method: httpz.Method, origin: []const u8, token: bool, status: u16, allow: ?[]const u8, headers: ?[]const u8, expose: ?[]const u8 };
    const ours = "https://a.example.org";
    for ([_]Case{
        .{ .method = .OPTIONS, .origin = ours, .token = false, .status = 204, .allow = ours, .headers = "*, Authorization", .expose = null },
        .{ .method = .OPTIONS, .origin = "https://evil.net", .token = false, .status = 204, .allow = null, .headers = null, .expose = null },
        .{ .method = .POST, .origin = ours, .token = true, .status = 200, .allow = ours, .headers = null, .expose = "X-One, X-Two" },
        // A script has to be able to tell a refusal from a broken connection.
        .{ .method = .POST, .origin = ours, .token = false, .status = 401, .allow = ours, .headers = null, .expose = "X-One, X-Two" },
        .{ .method = .POST, .origin = "https://evil.net", .token = true, .status = 200, .allow = null, .headers = null, .expose = null },
    }) |case| {
        var fixture = httpz.testing.init(.{});
        defer fixture.deinit();
        fixture.req.method = case.method;
        fixture.url("/it");
        fixture.header("origin", case.origin);
        if (case.token) fixture.header("authorization", "Bearer x");
        var ready: State = .waiting;
        const event = try handler.routeEvent(fixture.req, fixture.res, &ready);
        try handler.handle(.http_recv, event, &inj);
        try std.testing.expectEqual(case.status, fixture.res.status);
        for ([_]struct { []const u8, ?[]const u8 }{
            .{ "Access-Control-Allow-Origin", case.allow },
            .{ "Access-Control-Allow-Headers", case.headers },
            .{ "Access-Control-Expose-Headers", case.expose },
        }) |want| {
            const got = fixture.res.headers.get(want[0]);
            try std.testing.expectEqual(want[1] == null, got == null);
            if (want[1]) |w| try std.testing.expectEqualStrings(w, got.?);
        }
    }
}

/// Runs a mount's `watch_inner` with a `stop()` before it or, forced through
/// the allocator, while it starts the listener, and expects it to return.
fn expectStopEndsWatch(comptime when: enum { before, starting }) !void {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const D = comptime core.DriverRegistry.new().client(.{ .name = "stop-test" })
        .registerHandler(Driver.new(.http).config("http").error_handler(DefaultErrorHandler).jobs(1).listen(true).routes(&.{}).build());
    const H = D.Handlers(D.EventList(), D.EventValues())[1];

    // Calls `stop()` from another thread at the first allocation made while
    // the listener starts, and goes on once that call waits or is over.
    const Stopper = struct {
        handler: H,
        stopper: ?std.Thread = null,
        returned: std.atomic.Value(bool) = .init(false),

        fn stop(self: *@This()) void {
            self.handler.stop();
            self.returned.store(true, .release);
        }

        fn alloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            const mutex = &self.handler.listener_mutex.state;
            if (self.stopper == null and mutex.load(.acquire) != .unlocked) {
                self.stopper = std.Thread.spawn(.{}, stop, .{self}) catch return null;
                while (mutex.load(.acquire) != .contended and !self.returned.load(.acquire)) std.Thread.yield() catch {};
            }
            return a.rawAlloc(len, alignment, ra);
        }

        fn resize(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
            return a.rawResize(memory, alignment, new_len, ra);
        }

        fn remap(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
            return a.rawRemap(memory, alignment, new_len, ra);
        }

        fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
            a.rawFree(memory, alignment, ra);
        }

        const vtable: std.mem.Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };
    };
    var stopper: Stopper = .{ .handler = .init(io) };
    const handler = &stopper.handler;

    var persistent = mem.PersistentAllocator.init(io, if (when == .starting) .{ .ptr = &stopper, .vtable = &Stopper.vtable } else a);
    defer persistent.deinit();
    const root = try persistent.suballocator("test");
    const di = try root.suballocator("di");
    var statics: struct { config: Config } = .{ .config = .{ .port = 0 } };
    var deps = dep.DependencyContainer(struct {}).newBlank(io, D, di).static(.all, &statics);
    defer deps.deinit(di);
    // The handler's memory is of `persistent`, so it goes first.
    defer handler.deinit(a);

    const Watch = struct {
        fn run(h: *H, d: @TypeOf(&deps), alloc: TaggedAllocator, done: *std.atomic.Value(bool)) void {
            h.watch_inner(d, alloc);
            done.store(true, .release);
        }
    };
    var done: std.atomic.Value(bool) = .init(false);
    if (when == .before) handler.stop();
    var task = try io.concurrent(Watch.run, .{ handler, &deps, root, &done });
    const ended = for (0..500) |_| {
        if (done.load(.acquire)) break true;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else false;
    if (!ended) handler.server.?.stop();
    task.await(io);
    if (stopper.stopper) |t| t.join();
    if (!ended) return error.ListenerStarted;
    switch (when) {
        .before => try std.testing.expectEqual(null, handler.server),
        .starting => try std.testing.expect(stopper.stopper != null),
    }
}

test "a stop before the listener is up keeps it from starting" {
    try expectStopEndsWatch(.before);
}

test "a stop while the listener starts ends it" {
    try expectStopEndsWatch(.starting);
}

test "HTTP route metrics distinguish mounted drivers and observe failed handlers" {
    const Calls = struct {
        pub const definition: core.route_metrics.Definition = .{
            .name = "test_http_calls_total",
            .help = "Test HTTP calls.",
            .kind = .counter,
            .unit = "calls",
        };
        pub const State = core.route_metrics.Counter;

        pub fn invoke(state: *@This().State, _: std.Io, next: anytype, args: anytype) @TypeOf(next.call(args)) {
            defer state.add(1);
            return next.call(args);
        }
    };
    const Routes = comptime core.route_metrics.Attach(From(struct {
        pub fn @"GET /probe @probe"(ctx: struct { request: *Request, response: *Response }) ![]const u8 {
            if (ctx.request.header("x-miss") != null) return error.NotFound;
            return "ok";
        }
    }, void), Calls);
    const SecretRoutes = comptime From(struct {
        pub fn @"GET! /open/{ticket} @open"(ctx: struct { request: *Request, response: *Response, captures: struct { ticket: []const u8 } }) ![]const u8 {
            return ctx.captures.ticket;
        }
    }, void);
    // A custom route only needs to carry the metadata for metrics to bind.
    const CustomRoute = struct {
        const Base = Routes[0];
        pub const id = Base.id;
        pub const method = Base.method;
        pub const inner = Base.inner;
        pub const event_id = Base.event_id;
        pub const CallContext = Base.CallContext;
        pub const Dependencies = Base.Dependencies;
        pub const Return = Base.Return;
        pub const call = &Base.call;
        pub const metadata = Base.metadata;
    };
    const D = comptime core.DriverRegistry.new().client(.{ .name = "metrics-test" })
        .registerHandler(Driver.new(.public_http).config("public").error_handler(DefaultErrorHandler).routes(&.{CustomRoute}).build())
        .registerHandler(Driver.new(.private_http).config("private").error_handler(DefaultErrorHandler).routes(Routes ++ SecretRoutes).build());
    const ET = D.EventList();
    const EV = D.EventValues();
    const handlers = D.Handlers(ET, EV);
    var public = handlers[1].init(std.testing.io);
    var private = handlers[2].init(std.testing.io);

    const catalog = D.drivers[1].metrics_catalog;
    try std.testing.expectEqualStrings("public_http", catalog[0].driver_key);
    try std.testing.expectEqualStrings(Routes[0].id, catalog[0].route_id);
    try std.testing.expectEqualStrings("kwatcher_http_route_responses_total", catalog[0].metrics[0].name);
    try std.testing.expectEqualStrings(Calls.definition.name, catalog[0].metrics[1].name);
    try std.testing.expectEqualStrings("private_http", D.drivers[2].metrics_catalog[0].driver_key);
    if (metrics_enabled) {
        try std.testing.expectEqual(@as(u64, 0), public.snapshotRouteMetrics().?[0].get(route_metrics.Responses).get(.@"2xx"));
        try std.testing.expectEqual(@as(u64, 0), public.snapshotRouteMetrics().?[0].get(Calls));
    }

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var props: core.event.Properties = .{ .correlation_id = .newRoot(std.testing.io, 0, 123) };
    var scoped: mem.ScopedAllocator = .{ .value = arena.allocator() };
    var io = std.testing.io;
    var binders = [_]dep.StaticBinder{
        .{ .ptr = &props, .tag = "all" },
        .{ .ptr = &scoped, .tag = "all" },
        .{ .ptr = &io, .tag = "all" },
    };
    var inj: dep.DepCtx = .{ .cache = .empty, .static = &binders, .value = &.{} };
    defer inj.cache.deinit(std.testing.allocator);
    try inj.cache.put(std.testing.allocator, klib.meta.typeId(*core.event.Properties), .{ .static_ctx = 0 });
    try inj.cache.put(std.testing.allocator, klib.meta.typeId(mem.ScopedAllocator), .{ .static_ctx = 1 });
    try inj.cache.put(std.testing.allocator, klib.meta.typeId(std.Io), .{ .static_ctx = 2 });

    const Send = struct {
        fn request(handler: anytype, comptime tag: ET, ctx: *dep.DepCtx, missing: bool) !void {
            var fixture = httpz.testing.init(.{});
            defer fixture.deinit();
            fixture.url("/probe");
            if (missing) fixture.header("x-miss", "1");
            var ready: State = .waiting;
            handler.server_allocator = std.testing.allocator;
            defer handler.server_allocator = null;
            const event = try handler.routeEvent(fixture.req, fixture.res, &ready);
            const recv = @field(event.event_data, @tagName(tag)[0 .. @tagName(tag).len - "_recv".len]).recv;
            defer recv.release();
            const p = try ctx.require(*core.event.Properties);
            p.beginDirect(std.testing.io);
            try handler.handle(tag, event, ctx);
            try std.testing.expectEqual(@as(u16, if (missing) 404 else 200), fixture.res.status);

            // What the server records, although the error handler answered
            // the failure and the request's memory may be gone by then.
            try std.testing.expectEqual(fixture.res.status, p.http_status.?);
            try std.testing.expect(p.timing.durationUs() != null);
            if (missing)
                try std.testing.expectEqualStrings("NotFound", p.err.?)
            else
                try std.testing.expectEqual(null, p.err);
            fixture.url("/overwritten");
            var buf: [128]u8 = undefined;
            var w = std.Io.Writer.fixed(&buf);
            try recv.write(&w);
            try std.testing.expectEqualStrings(".{.type=.HTTP,.method=.GET,.path=\"/probe\"}", w.buffered());
            try std.testing.expectEqual(State.done, ready);
        }
    };
    try Send.request(&public, .public_http_recv, &inj, false);
    try Send.request(&public, .public_http_recv, &inj, true);
    try Send.request(&private, .private_http_recv, &inj, false);
    {
        // The route gets its ticket, the record doesn't.
        var fixture = httpz.testing.init(.{});
        defer fixture.deinit();
        fixture.url("/open/s3cret");
        var ready: State = .waiting;
        private.server_allocator = std.testing.allocator;
        defer private.server_allocator = null;
        const event = try private.routeEvent(fixture.req, fixture.res, &ready);
        const recv = event.event_data.private_http.recv;
        defer recv.release();
        try std.testing.expectEqualStrings("s3cret", recv.captures[0]);
        var buf: [128]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        try recv.write(&w);
        try std.testing.expectEqualStrings(".{.type=.HTTP,.method=.GET,.path=\"/open/{ticket}\"}", w.buffered());
    }
    if (!metrics_enabled) {
        try std.testing.expectEqual(null, public.snapshotRouteMetrics());
        try std.testing.expectEqual(@as(usize, 0), @sizeOf(@FieldType(handlers[1], "route_metric_state")));
        return;
    }

    const p = public.snapshotRouteMetrics().?[0];
    const q = private.snapshotRouteMetrics().?[0];
    const p_responses = p.get(route_metrics.Responses);
    const q_responses = q.get(route_metrics.Responses);
    try std.testing.expectEqual(@as(u64, 1), p_responses.get(.@"2xx"));
    try std.testing.expectEqual(@as(u64, 1), p_responses.get(.@"4xx"));
    try std.testing.expectEqual(@as(u64, 1), q_responses.get(.@"2xx"));
    try std.testing.expectEqual(@as(u64, 0), q_responses.get(.@"4xx"));
    try std.testing.expectEqual(@as(u64, 2), p.get(Calls));
    try std.testing.expectEqual(@as(u64, 1), q.get(Calls));
    try std.testing.expectEqual(p.values, public.snapshotRouteMetrics().?[0].values);
}
