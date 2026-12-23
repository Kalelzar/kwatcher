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

//! The fd stream driver: messages over a pair of file descriptors (stdin
//! and stdout unless the app gives others). Three layers, bottom up:
//!
//! - the **transport** (`transport.zig`) moves bytes over the fds: raw, or
//!   KWRC v4 records in the test-client build;
//! - the **framing** (`framing.zig`), chosen per mount, turns the bytes into
//!   messages (`Content-Length` headers, lines, raw chunks) and messages
//!   into bytes;
//! - the **routes**: inbound messages, the end of the input and framing
//!   faults are events dispatched to routes; outbound messages are events
//!   too, so every message in either direction is recorded in KWEV with
//!   its correlation id.
//!
//! See `README.md` for the route syntax and the wiring.

const std = @import("std");
const klib = @import("klib");
const core = @import("kw-core");
const meta = core.meta;
const shared = core.shared;
const dep = core.deps;
const mem = core.mem;
const Event = core.event.Event;
const EventProperties = core.event.Properties;
const MPMCQueue = core.queue.StaticStrict;
const CorrelationID = core.correlation.CorrelationID;

pub const framing = @import("framing.zig");
pub const transport = @import("transport.zig");
/// JSON-RPC 2.0 over messages (its own module, `kw-jsonrpc`): middleware for
/// a `recv` route, with `rpcSink` as its way out.
pub const jsonrpc = @import("kw-jsonrpc");
pub const Framing = framing.Framing;
pub const Fault = framing.Fault;
pub const FaultKind = framing.FaultKind;

const log = std.log.scoped(.stream);

pub const kind = .stream;
const Root = @This();

/// Per-mount settings, fixed at comptime.
pub const Options = struct {
    framing: Framing,
    /// The largest inbound message, in bytes, at least 1. A bigger one is a
    /// `message_too_large` fault and is skipped.
    max_message_len: usize = 64 * 1024 * 1024,
};

/// An inbound message, as a `recv` route gets it. `body` is valid for the
/// route's call only.
pub const Message = struct {
    body: []const u8,
    /// The message's position on the input, from 0.
    seq: u64,
};

/// The fd pair of a mount.
pub const Endpoints = struct {
    input: std.Io.File,
    output: std.Io.File,

    pub fn standard() Endpoints {
        return .{ .input = .stdin(), .output = .stdout() };
    }
};

/// Register on a mount's key to give it other fds than stdin and stdout:
/// `.static(.lsp, &endpoints_ctx)`. The driver reads and writes them but
/// does not own them, except that the `close` scheduler call closes the
/// output.
pub const EndpointsCtx = struct {
    endpoints: Endpoints,
};

/// The endpoints registered for the mount `inj` belongs to, or stdin and
/// stdout.
fn endpointsOf(inj: *dep.DepCtx) Endpoints {
    if (inj.contains(Endpoints)) return inj.require(Endpoints) catch unreachable;
    return .standard();
}

/// A JSON-RPC sink writing through a mount's scheduler: each message is a
/// `write` event, on the trace of `inj` (the route that sends it). Keep it
/// on the stack of the route and pass `sink()`:
///
/// ```zig
/// pub fn @"recv @rpc"(msg: stream.Message, inj: *core.deps.DepCtx, peer: *stream.jsonrpc.Peer) !void {
///     const out = stream.rpcSink(try inj.require(App.Scheduler(.lsp)), inj);
///     try peer.receive(Methods, msg.body, out.sink(), inj);
/// }
/// ```
pub fn RpcSink(comptime Scheduler: type) type {
    return struct {
        scheduler: Scheduler,
        inj: ?*dep.DepCtx,

        pub fn send(self: *const @This(), message: []const u8) !void {
            try self.scheduler.write(message, .{ .inj = self.inj });
        }

        pub fn sink(self: *const @This()) jsonrpc.Sink {
            return .of(self);
        }
    };
}

pub fn rpcSink(scheduler: anytype, inj: ?*dep.DepCtx) RpcSink(@TypeOf(scheduler)) {
    return .{ .scheduler = scheduler, .inj = inj };
}

pub const RouteKind = enum {
    /// An inbound message: `pub fn @"recv @id"(msg: stream.Message, ...)`.
    recv,
    /// An outbound message, sent through the scheduler:
    /// `pub fn @"send @id"(ctx: struct { ... }, ...) ![]const u8`.
    send,
    /// The input ended: `pub fn @"eof @id"(...)`.
    eof,
    /// Malformed framing on the input:
    /// `pub fn @"fault @id"(fault: stream.Fault, ...)`.
    fault,
};

/// A stream driver builder for one framing: `stream.Driver(.{ .framing =
/// .content_length }).new(.lsp).listen(true).jobs(1).routes(...).build()`.
/// A mount that only writes is `.listen(false).jobs(0)` and has only `send`
/// routes.
pub fn Driver(comptime options: Options) type {
    const B = struct {
        fn build(
            comptime driver_key: anytype,
            comptime listen: bool,
            comptime jobs: comptime_int,
            comptime Routes: []const type,
            comptime ErrorHandler: type,
        ) *const fn (comptime u12) type {
            return DriverBuilder(options, driver_key, listen, jobs, Routes, ErrorHandler);
        }
    };
    return shared.DriverBuilder(B.build, false);
}

/// The routes of `Routes` of one kind.
pub fn OfKind(comptime route_kind: RouteKind, comptime Routes: []const type) []const type {
    comptime {
        var out: []const type = &.{};
        for (Routes) |R| {
            if (R.route_kind == route_kind) out = out ++ .{R};
        }
        return out;
    }
}

/// The global event tag of a driver-local event (`<key>_<name>`).
fn eventTag(comptime ET: type, comptime key: anytype, comptime name: []const u8) ET {
    return @field(ET, @tagName(key) ++ "_" ++ name);
}

pub fn DriverBuilder(
    comptime options: Options,
    comptime driver_key: anytype,
    comptime listen: bool,
    comptime _jobs: comptime_int,
    comptime _Routes: []const type,
    comptime ErrorHandler: type,
) *const fn (comptime u12) type {
    _ = ErrorHandler;
    const RecvRoutes = OfKind(.recv, _Routes);
    const SendRoutes = OfKind(.send, _Routes);
    const EofRoutes = OfKind(.eof, _Routes);
    const FaultRoutes = OfKind(.fault, _Routes);
    comptime {
        if (options.max_message_len == 0) @compileError(std.fmt.comptimePrint(
            "Stream driver '{t}': max_message_len must be at least 1.",
            .{driver_key},
        ));
        if (_jobs > 1) @compileError(std.fmt.comptimePrint(
            "Stream driver '{t}': one reader per input, so at most 1 job, found: {d}",
            .{ driver_key, _jobs },
        ));
        for (.{ RecvRoutes, EofRoutes, FaultRoutes }, .{ "recv", "eof", "fault" }) |Rs, name| {
            if (Rs.len > 1) @compileError("Stream driver '" ++ @tagName(driver_key) ++
                "' has more than one '" ++ name ++ "' route: a mount takes at most one.");
            if (Rs.len > 0 and !listen) @compileError("Stream driver '" ++ @tagName(driver_key) ++
                "' has a '" ++ name ++ "' route but does not listen: use .listen(true).jobs(1).");
        }
    }
    const has_send = SendRoutes.len > 0;

    const H = struct {
        pub fn StreamHandler(comptime block_start: u12) type {
            return struct {
                pub const jobs = _jobs;
                pub const key = driver_key;
                pub const kind = Root.kind;
                pub const mount_options = options;
                pub const Routes = _Routes;
                pub const RouteKeys = shared.EnumerateRoutes(Routes);
                pub const Dependencies = shared.MergeDeps(Routes, &.{*mem.PersistentAllocator});
                pub const map = shared.RouteMap(Routes);
                /// What `Scheduler.send` takes: one route's context, by route.
                pub const SendContext = if (has_send) shared.UniteCallContext(SendRoutes) else void;

                const recv_route: ?type = if (RecvRoutes.len > 0) RecvRoutes[0] else null;
                const eof_route: ?type = if (EofRoutes.len > 0) EofRoutes[0] else null;
                const fault_route: ?type = if (FaultRoutes.len > 0) FaultRoutes[0] else null;

                /// An inbound message, owned by the event until it is
                /// recorded. The body is not recorded, only its length.
                pub const Inbound = struct {
                    body: []const u8,
                    seq: u64,
                    allocator: std.mem.Allocator,

                    pub fn release(self: Inbound) void {
                        self.allocator.free(self.body);
                    }

                    pub fn write(self: Inbound, w: *std.Io.Writer) !void {
                        try w.print(".{{.seq={d},.len={d}}}", .{ self.seq, self.body.len });
                    }
                };

                /// A `send` route's call: a deep copy of its context.
                pub const Outbound = if (has_send) struct {
                    ctx: SendContext,
                    allocator: std.mem.Allocator,

                    pub fn release(self: Outbound) void {
                        core.owned.deepFree(self.allocator, self.ctx);
                    }

                    pub fn write(self: Outbound, w: *std.Io.Writer) !void {
                        try w.print(".{{.route=\"{t}\"}}", .{std.meta.activeTag(self.ctx)});
                    }
                } else struct {};

                /// A raw outbound message: a copy of its bytes.
                pub const Bytes = struct {
                    bytes: []const u8,
                    allocator: std.mem.Allocator,

                    pub fn release(self: Bytes) void {
                        self.allocator.free(self.bytes);
                    }

                    pub fn write(self: Bytes, w: *std.Io.Writer) !void {
                        try w.print(".{{.len={d}}}", .{self.bytes.len});
                    }
                };

                pub const Close = struct {};

                pub const Eof = struct {
                    /// The bytes read from the input in all.
                    bytes: u64,
                };

                pub const EventType = enum(u12) {
                    /// A message came in.
                    recv = block_start,
                    /// A `send` route is to produce an outbound message.
                    send,
                    /// Raw bytes are to be written as one message.
                    write,
                    /// The output is to be closed.
                    close,
                    /// The input ended.
                    eof,
                    /// The input's framing is malformed.
                    fault,
                };

                pub const EventValues = union(EventType) {
                    recv: Inbound,
                    send: Outbound,
                    write: Bytes,
                    close: Close,
                    eof: Eof,
                    fault: Fault,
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
                        /// Inbound message bodies.
                        recv_allocator: std.mem.Allocator,
                        /// Copies of outbound messages and `send` contexts.
                        send_allocator: std.mem.Allocator,
                        /// The transports' own buffers.
                        io_allocator: std.mem.Allocator,
                        /// The reader task; null when not listening.
                        reader: ?std.Io.Future(void) = null,
                        /// Set by `stop()`: a reader not yet started never
                        /// starts.
                        stopped: bool = false,
                        /// Guards `reader` and `stopped`.
                        reader_mutex: std.Io.Mutex = .init,
                        /// Guards `output` and `output_state`: one message
                        /// is written at a time, whole.
                        output_mutex: std.Io.Mutex = .init,
                        output: transport.Output = undefined,
                        output_state: enum { unopened, open, closed } = .unopened,

                        pub const accepts = core.genAccepts(ET, EventType);

                        pub const Scheduler = struct {
                            parent: *Self,

                            /// Has the `send` route `data` names produce a
                            /// message, as its own event. `data` is deep
                            /// copied, so it may borrow from the caller.
                            /// Pass `inj` to continue the caller's trace.
                            pub fn send(self: Scheduler, data: SendContext, extra: struct { inj: ?*dep.DepCtx = null }) !void {
                                if (comptime !has_send) @compileError("Stream driver '" ++ @tagName(key) ++ "' has no 'send' routes.");
                                const p = self.parent;
                                const correlation = try correlationOf(extra.inj);
                                const copy = try core.owned.deepDupe(p.send_allocator, data);
                                errdefer core.owned.deepFree(p.send_allocator, copy);
                                try p.enqueue(.{ .send = .{ .ctx = copy, .allocator = p.send_allocator } }, correlation);
                            }

                            /// Writes `bytes` as one message, framed, as its
                            /// own event. `bytes` is copied.
                            pub fn write(self: Scheduler, bytes: []const u8, extra: struct { inj: ?*dep.DepCtx = null }) !void {
                                const p = self.parent;
                                const correlation = try correlationOf(extra.inj);
                                const copy = try p.send_allocator.dupe(u8, bytes);
                                errdefer p.send_allocator.free(copy);
                                try p.enqueue(.{ .write = .{ .bytes = copy, .allocator = p.send_allocator } }, correlation);
                            }

                            /// Closes the output once the events queued
                            /// before this one are handled (in queue order
                            /// with a single consumer). Writes after it fail
                            /// with `error.StreamClosed`.
                            pub fn close(self: Scheduler, extra: struct { inj: ?*dep.DepCtx = null }) !void {
                                const p = self.parent;
                                try p.enqueue(.{ .close = .{} }, try correlationOf(extra.inj));
                            }
                        };

                        fn correlationOf(inj: ?*dep.DepCtx) !CorrelationID {
                            const i = inj orelse return .unset;
                            const props = try i.require(EventProperties);
                            if (props.correlation_id.isUnset()) {
                                log.warn("scheduling from a handler without a correlation id (bug)", .{});
                            }
                            return props.correlation_id;
                        }

                        fn makeEvent(value: EventValues, correlation: CorrelationID) E {
                            return .{
                                .event_type = switch (value) {
                                    inline else => |_, tag| eventTag(ET, key, @tagName(tag)),
                                },
                                .event_data = @unionInit(EV, @tagName(key), value),
                                .properties = .{ .correlation_id = correlation },
                            };
                        }

                        /// From a route: never blocks, a full queue is an error.
                        fn enqueue(self: *Self, value: EventValues, correlation: CorrelationID) !void {
                            _ = self.queue.?.tryPush(self.io, makeEvent(value, correlation), std.time.ns_per_ms) catch |e| switch (e) {
                                error.WouldBlock => return error.QueueFull,
                                else => |err| return err,
                            };
                        }

                        /// From the reader: waits for room.
                        fn push(self: *Self, value: EventValues, correlation: CorrelationID) !void {
                            _ = try self.queue.?.push(self.io, makeEvent(value, correlation));
                        }

                        pub fn init(io: std.Io, allocator: mem.TaggedAllocator) !Self {
                            return .{
                                .io = io,
                                .recv_allocator = try allocator.allocatorFor("recv"),
                                .send_allocator = try allocator.allocatorFor("send"),
                                .io_allocator = try allocator.allocatorFor("io"),
                            };
                        }

                        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
                            _ = allocator;
                            self.stopReader();
                            self.output_mutex.lockUncancelable(self.io);
                            defer self.output_mutex.unlock(self.io);
                            // A closed output was released when it closed.
                            if (self.output_state == .open) self.output.deinit();
                            self.output_state = .closed;
                        }

                        pub fn bind(self: *Self, queue: *MPMCQueue(E)) void {
                            self.queue = queue;
                        }

                        pub fn scheduler(self: *Self) Scheduler {
                            return .{ .parent = self };
                        }

                        /// Starts the reader on the mount's input, unless
                        /// the mount only writes.
                        pub fn watch(
                            self: *Self,
                            io: std.Io,
                            group: *std.Io.Group,
                            deps: anytype,
                            allocator: mem.TaggedAllocator,
                        ) anyerror!void {
                            _ = group;
                            if (comptime !listen) return;
                            const input = blk: {
                                var sc = try dep.scope(deps, key, allocator.allocator());
                                defer sc.deinit();
                                break :blk endpointsOf(&sc.ctx).input;
                            };
                            // Its own task, not the server's watch group:
                            // a read blocks until the peer writes, so `stop`
                            // cancels it.
                            self.reader_mutex.lockUncancelable(io);
                            defer self.reader_mutex.unlock(io);
                            if (self.stopped) return;
                            self.reader = try io.concurrent(readLoop, .{ self, input });
                        }

                        pub fn stop(self: *Self) void {
                            self.stopReader();
                        }

                        fn stopReader(self: *Self) void {
                            self.reader_mutex.lockUncancelable(self.io);
                            defer self.reader_mutex.unlock(self.io);
                            self.stopped = true;
                            if (self.reader) |*r| {
                                r.cancel(self.io);
                                self.reader = null;
                            }
                        }

                        fn readLoop(self: *Self, file: std.Io.File) void {
                            self.readInput(file) catch |e| switch (e) {
                                error.Canceled => {},
                                else => log.err("[{t}] reading the input failed: {t}", .{ key, e }),
                            };
                        }

                        /// Reads, frames and enqueues until the input ends:
                        /// a `recv` per message, a `fault` per framing error,
                        /// then one `eof`. A transport error is a `transport`
                        /// fault and ends the input.
                        fn readInput(self: *Self, file: std.Io.File) !void {
                            var input = try transport.Input.init(self.io, self.io_allocator, file, options.max_message_len);
                            defer input.deinit();
                            var decoder = framing.Decoder.init(self.io_allocator, options.framing, options.max_message_len);
                            defer decoder.deinit();
                            var seq: u64 = 0;
                            var last: CorrelationID = .unset;
                            while (true) {
                                const chunk = input.next() catch |e| switch (e) {
                                    error.Canceled => return error.Canceled,
                                    else => {
                                        log.warn("[{t}] input failed: {t}", .{ key, e });
                                        try self.push(.{ .fault = .{ .kind = .transport, .offset = decoder.fed() } }, last);
                                        break;
                                    },
                                } orelse break;
                                last = chunk.correlation;
                                try decoder.feed(chunk.bytes);
                                while (decoder.next()) |item| try self.deliver(item, &seq, last);
                            }
                            if (decoder.finish()) |item| try self.deliver(item, &seq, last);
                            // The harness's `close` continues its own trace;
                            // the end of an fd carries no id of its own.
                            const end = if (input.closed_by.isUnset()) last else input.closed_by;
                            try self.push(.{ .eof = .{ .bytes = decoder.fed() } }, end);
                        }

                        fn deliver(self: *Self, item: framing.Item, seq: *u64, correlation: CorrelationID) !void {
                            switch (item) {
                                .message => |body| {
                                    const copy = try self.recv_allocator.dupe(u8, body);
                                    errdefer self.recv_allocator.free(copy);
                                    try self.push(.{ .recv = .{ .body = copy, .seq = seq.*, .allocator = self.recv_allocator } }, correlation);
                                    seq.* += 1;
                                },
                                .fault => |f| try self.push(.{ .fault = f }, correlation),
                            }
                        }

                        /// Continues the event's trace (or roots one) at
                        /// `route_id` and returns the stamped id.
                        fn stamp(inj: *dep.DepCtx, comptime route_id: []const u8) !CorrelationID {
                            const props = try core.event.stampRoute(inj, client_name, @tagName(Root.kind), @tagName(key), route_id);
                            return props.correlation_id;
                        }

                        /// The output, opened on first use.
                        fn openOutput(self: *Self, inj: *dep.DepCtx) !*transport.Output {
                            switch (self.output_state) {
                                .open => return &self.output,
                                .closed => return error.StreamClosed,
                                .unopened => {
                                    try self.output.init(self.io, self.io_allocator, endpointsOf(inj).output, options.framing);
                                    self.output_state = .open;
                                    return &self.output;
                                },
                            }
                        }

                        fn emit(self: *Self, inj: *dep.DepCtx, body: []const u8, correlation: CorrelationID) !void {
                            self.output_mutex.lockUncancelable(self.io);
                            defer self.output_mutex.unlock(self.io);
                            const out = try self.openOutput(inj);
                            try out.write(body, correlation);
                        }

                        fn closeOutput(self: *Self, inj: *dep.DepCtx, correlation: CorrelationID) !void {
                            self.output_mutex.lockUncancelable(self.io);
                            defer self.output_mutex.unlock(self.io);
                            if (self.output_state == .closed) return;
                            const out = try self.openOutput(inj);
                            self.output_state = .closed;
                            defer out.deinit();
                            try out.close(correlation);
                        }

                        pub fn handle(self: *Self, comptime ehint: ET, event: E, inj: *dep.DepCtx) anyerror!void {
                            const et: EventType = comptime @fromBackingInt(@intCast(@backingInt(ehint)));
                            const ev: EventValues = @field(event.event_data, @tagName(key));
                            switch (et) {
                                .recv => if (comptime recv_route) |R| {
                                    _ = try stamp(inj, R.id);
                                    try R.call(inj, .{ .body = ev.recv.body, .seq = ev.recv.seq });
                                } else {
                                    _ = try stamp(inj, "recv");
                                },
                                .send => if (comptime has_send) switch (ev.send.ctx) {
                                    inline else => |rctx, tag| {
                                        const R = SendRoutes[@backingInt(tag)];
                                        const correlation = try stamp(inj, R.id);
                                        const body = try R.call(inj, rctx);
                                        try self.emit(inj, body, correlation);
                                    },
                                } else unreachable,
                                .write => {
                                    const correlation = try stamp(inj, "write");
                                    try self.emit(inj, ev.write.bytes, correlation);
                                },
                                .close => {
                                    const correlation = try stamp(inj, "close");
                                    try self.closeOutput(inj, correlation);
                                },
                                .eof => if (comptime eof_route) |R| {
                                    _ = try stamp(inj, R.id);
                                    try R.call(inj, .{});
                                } else {
                                    _ = try stamp(inj, "eof");
                                },
                                .fault => if (comptime fault_route) |R| {
                                    _ = try stamp(inj, R.id);
                                    try R.call(inj, ev.fault);
                                } else {
                                    _ = try stamp(inj, "fault");
                                    log.warn("[{t}] malformed input at byte {d}: {t}", .{ key, ev.fault.offset, ev.fault.kind });
                                },
                            }
                        }
                    };
                }
            };
        }
    };

    return H.StreamHandler;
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

pub const Meta = struct { raw: []const u8 };

pub fn RouteBase(
    comptime HandlerFac: anytype,
    comptime parsed_id: []const u8,
    comptime _route_kind: RouteKind,
    comptime route_meta: Meta,
) type {
    return struct {
        pub const Handler = HandlerFac(@This());
        pub const id = parsed_id;
        pub const route_kind = _route_kind;
        pub const meta = route_meta;

        pub const CallContext = Handler.CallContext;
        pub const Dependencies = Handler.Dependencies;
        pub const call = Handler.call;
        pub const name = Handler.name;

        pub fn swap(comptime NextHandler: anytype) type {
            return RouteBase(NextHandler, parsed_id, route_kind, route_meta);
        }

        pub fn wrap(comptime NextHandlerFac: anytype) type {
            return RouteBase(NextHandlerFac(HandlerFac).make, parsed_id, route_kind, route_meta);
        }

        pub fn requires(comptime ct: anytype) void {
            if (comptime !core.meta.hasKey(CapabilityType, ct)) {
                @compileError(
                    "Required capability '" ++ @tagName(ct) ++ "' is not supported by STREAM routes.",
                );
            }
        }

        pub fn satisfies(comptime ct: anytype) bool {
            return core.meta.hasKey(CapabilityType, ct);
        }

        pub fn mod(comptime capability: Capability) type {
            return switch (capability) {
                inline .name => |n| RouteBase(HandlerFac, n, route_kind, route_meta),
            };
        }

        pub fn query(comptime ct: anytype) @FieldType(Capability, @tagName(ct)) {
            requires(ct);
            return switch (ct) {
                .name => parsed_id,
                else => unreachable,
            };
        }
    };
}

/// `"<kind> @<id>"`: the route kind and its id.
fn parseName(comptime fnname: []const u8) struct { RouteKind, []const u8 } {
    comptime {
        var it = std.mem.tokenizeScalar(u8, fnname, ' ');
        const kind_token = it.next() orelse @compileError("Empty stream route name.");
        const id_token = it.next() orelse @compileError(
            "Stream route '" ++ fnname ++ "' needs an id: \"" ++ kind_token ++ " @<id>\".",
        );
        if (it.next() != null) @compileError("Stream route '" ++ fnname ++ "' has extra tokens: \"<kind> @<id>\".");
        const route_kind = std.meta.stringToEnum(RouteKind, kind_token) orelse @compileError(
            "Stream route '" ++ fnname ++ "': unknown kind '" ++ kind_token ++ "' (recv, send, eof, fault).",
        );
        if (id_token.len < 2 or id_token[0] != '@') @compileError(
            "Stream route '" ++ fnname ++ "': the id must be '@<identifier>'.",
        );
        return .{ route_kind, id_token[1..] };
    }
}

/// The payload of a `send` route's return type: `[]const u8`, `[]u8`, or
/// either as `!T`, `?T`, `!?T`.
fn checkSendReturn(comptime fnname: []const u8, comptime T: type) void {
    const Payload = switch (@typeInfo(T)) {
        .error_union => |eu| eu.payload,
        else => T,
    };
    const Bare = switch (@typeInfo(Payload)) {
        .optional => |o| o.child,
        else => Payload,
    };
    if (Bare != []const u8 and Bare != []u8) @compileError(
        "Stream send route '" ++ fnname ++ "' must return the message's bytes ([]const u8, optionally ! or ?), found: " ++ @typeName(T),
    );
}

fn checkVoidReturn(comptime fnname: []const u8, comptime T: type) void {
    const Payload = switch (@typeInfo(T)) {
        .error_union => |eu| eu.payload,
        else => T,
    };
    if (Payload != void) @compileError("Stream route '" ++ fnname ++ "' must return void or !void, found: " ++ @typeName(T));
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
                const route_kind, const route_id = parseName(fnname);
                const fargs = meta.params(@TypeOf(f));
                for (fargs) |a| {
                    if (a.type == null) @compileError("Stream route '" ++ fnname ++ "' takes anytype, which DI can't resolve.");
                }
                const Ret = klib.meta.Return(f);

                // The first parameter, when it is the call's context rather
                // than a dependency.
                const __CallContext, const has_context = switch (route_kind) {
                    .recv => blk: {
                        if (fargs.len == 0 or fargs[0].type.? != Message) @compileError(
                            "Stream recv route '" ++ fnname ++ "' takes a stream.Message first.",
                        );
                        break :blk .{ Message, true };
                    },
                    .fault => blk: {
                        if (fargs.len == 0 or fargs[0].type.? != Fault) @compileError(
                            "Stream fault route '" ++ fnname ++ "' takes a stream.Fault first.",
                        );
                        break :blk .{ Fault, true };
                    },
                    .send => blk: {
                        const tuple = fargs.len > 0 and switch (@typeInfo(fargs[0].type.?)) {
                            .@"struct" => |s| s.is_tuple,
                            else => false,
                        };
                        break :blk if (tuple) .{ fargs[0].type.?, true } else .{ struct {}, false };
                    },
                    .eof => .{ struct {}, false },
                };
                switch (route_kind) {
                    .send => checkSendReturn(fnname, Ret),
                    else => checkVoidReturn(fnname, Ret),
                }

                const di_start_idx = if (has_context) 1 else 0;
                const __Dependencies = blk: {
                    var deps: [fargs.len - di_start_idx]type = undefined;
                    for (fargs[di_start_idx..fargs.len], 0..) |a, i| {
                        deps[i] = a.type.?;
                    }
                    break :blk deps;
                };
                const Output = if (route_kind == .send) []const u8 else void;

                const H = struct {
                    pub fn make(comptime Base: type) type {
                        _ = Base;
                        return struct {
                            pub const CallContext = __CallContext;
                            pub const Dependencies = __Dependencies;

                            pub fn name(inj: *dep.DepCtx) ![]const u8 {
                                const allocator = (try inj.require(mem.TaggedAllocator)).allocator();
                                return allocator.print("stream: {s}", .{fnname});
                            }

                            /// A send route's null result is `error.Canceled`:
                            /// nothing is written.
                            pub fn call(inj: *dep.DepCtx, context: CallContext) anyerror!Output {
                                var args: std.meta.ArgsTuple(@TypeOf(f)) = undefined;
                                inline for (0..di_start_idx) |i| {
                                    args[i] = context;
                                }
                                inline for (di_start_idx..args.len) |i| {
                                    args[i] = try inj.require(@TypeOf(args[i]));
                                }
                                const result = @call(.auto, f, args);
                                const value = switch (comptime @typeInfo(Ret)) {
                                    .error_union => try result,
                                    else => result,
                                };
                                if (comptime Output == void) return;
                                if (comptime @typeInfo(@TypeOf(value)) == .optional) {
                                    return value orelse return error.Canceled;
                                }
                                return value;
                            }
                        };
                    }
                };

                return self.extend(RouteBase(H.make, route_id, route_kind, .{ .raw = fnname }));
            }
        }
    };
}

// ---------------------------------------------------------------------------
// Comptime self-checks and unit tests. The tests that run a whole app over a
// pipe pair are in `app_test.zig`.

comptime {
    const Drv = Driver(.{ .framing = .newline })
        .new(.stream)
        .listen(true)
        .jobs(1)
        .routes(&.{})
        .build();
    core.driver.AssertDriver(Drv, .stream);

    // A mount that only writes: no reader, send routes only.
    const WriteOnly = struct {
        pub fn @"send @out"(ctx: struct { []const u8 }) []const u8 {
            return ctx[0];
        }
    };
    const Out = Driver(.{ .framing = .raw })
        .new(.out)
        .listen(false)
        .jobs(0)
        .routes(From(WriteOnly))
        .build();
    core.driver.AssertDriver(Out, .out);
    const Ds = core.driver.Drivers.new().client(.{ .name = "test" }).registerHandler(Out);
    _ = Ds.Handlers(Ds.EventList(), Ds.EventValues());
}

const TestRoutes = struct {
    pub fn @"recv @in"(msg: Message) void {
        _ = msg;
    }
    pub fn @"send @reply"(ctx: struct { []const u8 }) []const u8 {
        return ctx[0];
    }
    pub fn @"send @maybe"(ctx: struct { bool }, dependency: i64) !?[]const u8 {
        _ = dependency;
        return if (ctx[0]) "yes" else null;
    }
    pub fn @"eof @done"() void {}
    pub fn @"fault @bad"(f: Fault) !void {
        _ = f;
    }
};

const TestDriver = Driver(.{ .framing = .content_length })
    .new(.lsp)
    .listen(true)
    .jobs(1)
    .routes(From(TestRoutes))
    .build();

const TestRegistry = core.driver.Drivers.new().client(.{ .name = "test" }).registerHandler(TestDriver);
const TestET = TestRegistry.EventList();
const TestEV = TestRegistry.EventValues();
const TestHandler = TestRegistry.Handlers(TestET, TestEV)[1];
const TestEvent = Event(TestET, TestEV);

comptime {
    const Rs = From(TestRoutes);
    if (Rs.len != 5) @compileError("BUG: route count");
    if (OfKind(.send, Rs).len != 2) @compileError("BUG: send routes");
    const R = Rs[0];
    R.requires(.name);
    if (!std.mem.eql(u8, R.mod(.{ .name = "other" }).query(.name), "other")) @compileError("BUG: mod");
    if (OfKind(.recv, Rs)[0].route_kind != .recv) @compileError("BUG: kind");
    _ = TestRegistry.SchedulerMap()(.lsp);
}

const testing = std.testing;

test "route names parse into kinds and ids" {
    const Rs = comptime From(TestRoutes);
    try testing.expectEqualStrings("in", Rs[0].id);
    try testing.expectEqual(RouteKind.recv, Rs[0].route_kind);
    try testing.expectEqualStrings("recv @in", Rs[0].meta.raw);
    try testing.expectEqual(RouteKind.send, Rs[1].route_kind);
    try testing.expectEqual(RouteKind.eof, Rs[3].route_kind);
    try testing.expectEqual(RouteKind.fault, Rs[4].route_kind);
}

test "the scheduler copies what it enqueues, with the driver-prefixed event types" {
    var persistent = mem.PersistentAllocator.init(testing.io, testing.allocator);
    defer persistent.deinit();
    var h = try TestHandler.init(testing.io, try persistent.suballocator("stream:lsp:init"));
    defer h.deinit(testing.allocator);
    var buf: [4]TestEvent = undefined;
    var occ: [4]MPMCQueue(TestEvent).Occupancy = undefined;
    var q = MPMCQueue(TestEvent).init(&buf, &occ);
    h.bind(&q);

    var text = "borrowed".*;
    try h.scheduler().send(.{ .reply = .{&text} }, .{});
    try h.scheduler().write(&text, .{});
    try h.scheduler().close(.{});
    text[0] = 'X';

    const send_event = q.tryPop(testing.io, std.time.ns_per_ms).?;
    try testing.expectEqual(@field(TestET, "lsp_send"), send_event.event_type);
    const sent = @field(send_event.event_data, "lsp").send;
    defer sent.release();
    try testing.expectEqualStrings("borrowed", sent.ctx.reply[0]);

    const write_event = q.tryPop(testing.io, std.time.ns_per_ms).?;
    try testing.expectEqual(@field(TestET, "lsp_write"), write_event.event_type);
    const written = @field(write_event.event_data, "lsp").write;
    defer written.release();
    try testing.expectEqualStrings("borrowed", written.bytes);

    const close_event = q.tryPop(testing.io, std.time.ns_per_ms).?;
    try testing.expectEqual(@field(TestET, "lsp_close"), close_event.event_type);
    try testing.expect(close_event.properties.correlation_id.isUnset());
}

test "a full queue is an error for the scheduler, and its copies are freed" {
    var persistent = mem.PersistentAllocator.init(testing.io, testing.allocator);
    defer persistent.deinit();
    var h = try TestHandler.init(testing.io, try persistent.suballocator("stream:lsp:init"));
    defer h.deinit(testing.allocator);
    var buf: [1]TestEvent = undefined;
    var occ: [1]MPMCQueue(TestEvent).Occupancy = undefined;
    var q = MPMCQueue(TestEvent).init(&buf, &occ);
    h.bind(&q);
    try h.scheduler().close(.{});
    try testing.expectError(error.QueueFull, h.scheduler().write("x", .{}));
    try testing.expectError(error.QueueFull, h.scheduler().send(.{ .reply = .{"x"} }, .{}));
    _ = q.tryPop(testing.io, std.time.ns_per_ms).?;
    // testing.allocator reports a leak if the refused copies were kept.
}

test "a stop before the reader is started keeps it from starting" {
    const a = testing.allocator;
    const io = testing.io;
    const D = comptime core.driver.Drivers.new().client(.{ .name = "test" })
        .registerHandler(Driver(.{ .framing = .raw }).new(.in).listen(true).jobs(1).routes(&.{}).build());
    var persistent = mem.PersistentAllocator.init(io, a);
    defer persistent.deinit();
    const root = try persistent.suballocator("test");
    const di = try root.suballocator("di");
    const pipe = try transport.testPipe();
    defer for (pipe) |end| end.close(io);
    var endpoints: EndpointsCtx = .{ .endpoints = .{ .input = pipe[0], .output = pipe[1] } };
    var deps = dep.DependencyContainer(struct {}).newBlank(io, D, di).static(.in, &endpoints);
    defer deps.deinit(di);

    var h = try D.Handlers(D.EventList(), D.EventValues())[1].init(io, root);
    defer h.deinit(a);
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    h.stop();
    try h.watch(io, &group, &deps, root);
    try testing.expectEqual(null, h.reader);
}

test "the recorded payloads name lengths and routes, never bodies" {
    const a = testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    const H = TestDriver(100);
    const inbound: H.Inbound = .{ .body = "secret", .seq = 3, .allocator = a };
    try inbound.write(&aw.writer);
    const outbound: H.Outbound = .{ .ctx = .{ .reply = .{"secret"} }, .allocator = a };
    try outbound.write(&aw.writer);
    const bytes: H.Bytes = .{ .bytes = "secret", .allocator = a };
    try bytes.write(&aw.writer);
    try testing.expectEqualStrings(".{.seq=3,.len=6}.{.route=\"reply\"}.{.len=6}", aw.written());
}

test "send routes hand back the bytes the function returned" {
    const Rs = comptime From(TestRoutes);
    // No dependencies to resolve, so no injector is read.
    try testing.expectEqualStrings("hi", try Rs[1].call(undefined, .{"hi"}));
}

test {
    _ = framing;
    _ = transport;
}
