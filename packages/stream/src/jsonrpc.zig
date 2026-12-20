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

//! JSON-RPC 2.0 over messages (KWSPEC design §9.5). It is middleware, not
//! part of a driver: it takes whole messages (a stream mount's `recv`
//! route, a WebSocket frame, a test's string) and hands its own messages to
//! a `Sink`, so any message source can use it. Std-only.
//!
//! - `Peer.receive` decodes one message: it dispatches requests and
//!   notifications to the methods of a container by name, sends a response
//!   for each request (a result or an error object, with the request's id),
//!   answers malformed JSON and invalid requests as the spec says, handles
//!   batches, and pairs responses from the other side with the requests
//!   waiting for them.
//! - `Peer.request` sends a request of our own and waits for its answer,
//!   paired by id, up to a timeout; `Peer.notify` sends a notification.
//!   Method handlers get both through `Call`.
//!
//! A method is a `pub fn` of the methods container, named by the method:
//!
//! ```zig
//! const Methods = struct {
//!     pub fn initialize(params: jsonrpc.Params(InitParams), call: jsonrpc.Call) !InitResult { ... }
//!     pub fn @"textDocument/didOpen"(params: jsonrpc.Params(DidOpen), call: jsonrpc.Call) !void { ... }
//! };
//! ```
//!
//! Its parameters: `jsonrpc.Params(T)` first, if it takes the request's
//! params (parsed into `T` with `std.json`, unknown fields ignored, valid for
//! the call only); `jsonrpc.Call` anywhere; anything else is resolved by the
//! `env` given to `receive` (`env.require(T)`, e.g. a kwatcher `*DepCtx`).
//! It returns the result (anything `std.json.Stringify` writes; `void` is
//! `null`), or `Response(T)` to choose its own error object. A Zig error is
//! an error object: `error.InvalidParams` is -32602, any other -32603 with
//! the error's name as `data`. A notification's result is dropped, and its
//! failure only logged.

const std = @import("std");
const Io = std.Io;
const json = std.json;
const Allocator = std.mem.Allocator;

const log = std.log.scoped(.jsonrpc);

/// The `jsonrpc` member of every message.
pub const version = "2.0";

/// The error codes the spec defines.
pub const codes = struct {
    pub const parse_error: i64 = -32700;
    pub const invalid_request: i64 = -32600;
    pub const method_not_found: i64 = -32601;
    pub const invalid_params: i64 = -32602;
    pub const internal_error: i64 = -32603;
};

/// A response's error member.
pub const ErrorObject = struct {
    code: i64,
    message: []const u8,
    data: ?json.Value = null,
};

/// A response: what `Peer.request` gets back, and what a method may return
/// to send an error object of its own.
pub fn Response(comptime T: type) type {
    return union(enum) {
        result: T,
        @"error": ErrorObject,

        pub const jsonrpc_result = T;
    };
}

/// A method's first parameter when it takes the request's params:
/// `params.value` is them, parsed into `T`. Valid for the call only.
pub fn Params(comptime T: type) type {
    return struct {
        value: T,

        pub const jsonrpc_params = T;
    };
}

/// Where a peer's outbound messages go, one whole message per call: a
/// stream mount's scheduler (`stream.rpcSink`), a WebSocket, a test's list.
pub const Sink = struct {
    context: *anyopaque,
    sendFn: *const fn (context: *anyopaque, message: []const u8) anyerror!void,

    pub fn send(self: Sink, message: []const u8) anyerror!void {
        return self.sendFn(self.context, message);
    }

    /// A sink calling `ptr.send(message)`. `ptr` must outlive the sink.
    pub fn of(ptr: anytype) Sink {
        const P = @TypeOf(ptr);
        const Gen = struct {
            fn send(context: *anyopaque, message: []const u8) anyerror!void {
                const self: P = @ptrCast(@alignCast(context));
                return self.send(message);
            }
        };
        return .{ .context = @ptrCast(@constCast(ptr)), .sendFn = Gen.send };
    }
};

pub const RequestOptions = struct {
    /// How long to wait for the answer (on the awake clock).
    timeout: Io.Duration = .fromSeconds(30),
};

/// What a method gets about the call it serves, and its way back to the
/// other side.
pub const Call = struct {
    peer: *Peer,
    /// Where the response, and anything the method sends, goes.
    sink: Sink,
    /// The request's id; null for a notification.
    id: ?json.Value,
    method: []const u8,

    /// `Peer.request` on this call's sink.
    pub fn request(self: Call, comptime T: type, method: []const u8, params: anytype, options: RequestOptions) !json.Parsed(Response(T)) {
        return self.peer.request(self.sink, T, method, params, options);
    }

    /// `Peer.notify` on this call's sink.
    pub fn notify(self: Call, method: []const u8, params: anytype) !void {
        return self.peer.notify(self.sink, method, params);
    }
};

const stringify_options: json.Stringify.Options = .{ .emit_null_optional_fields = false };

/// One side of a JSON-RPC connection: the requests it is waiting on. Safe to
/// use from several threads (consumers) at once.
pub const Peer = struct {
    io: Io,
    allocator: Allocator,
    mutex: Io.Mutex = .init,
    /// Our requests waiting for an answer, by id.
    pending: std.AutoHashMapUnmanaged(i64, *Waiter) = .empty,
    next_id: i64 = 1,
    closed: bool = false,

    const Waiter = struct {
        event: Io.Event = .unset,
        /// Set before `event`.
        answer: Answer = .closed,
    };

    const Answer = union(enum) {
        /// The response's `result` member, as JSON, owned by the peer's
        /// allocator.
        result: []u8,
        /// Its `error` member, likewise.
        @"error": []u8,
        /// A response with this id that is not one.
        invalid,
        /// The connection closed first.
        closed,
    };

    pub fn init(io: Io, allocator: Allocator) Peer {
        return .{ .io = io, .allocator = allocator };
    }

    /// Once nothing uses the peer any more.
    pub fn deinit(self: *Peer) void {
        self.close();
        self.pending.deinit(self.allocator);
    }

    /// The connection ended: the requests waiting for an answer fail with
    /// `error.Closed` now, and so do new ones.
    pub fn close(self: *Peer) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.closed = true;
        var it = self.pending.valueIterator();
        while (it.next()) |waiter| {
            waiter.*.answer = .closed;
            waiter.*.event.set(self.io);
        }
        self.pending.clearRetainingCapacity();
    }

    /// Sends a request for `method` with `params` (a struct or tuple, or
    /// `null` for none) and waits for its answer, its `result` parsed into
    /// `T` (`std.json.Value` takes anything) or its error object. Deinit the
    /// result. Fails with `error.Timeout` after `options.timeout`,
    /// `error.Closed` if the connection closes first, `error.InvalidReply`
    /// for an answer that is not a response or does not parse into `T`.
    ///
    /// The answer arrives through `receive` on another thread: from a
    /// kwatcher route, run more than one consumer, or the route waiting here
    /// holds the only one and the answer never reaches it.
    pub fn request(self: *Peer, sink: Sink, comptime T: type, method: []const u8, params: anytype, options: RequestOptions) !json.Parsed(Response(T)) {
        var waiter: Waiter = .{};
        const id = try self.register(&waiter);
        const message = encodeRequest(self.allocator, id, method, params) catch |e| {
            _ = self.forget(id);
            return e;
        };
        defer self.allocator.free(message);
        sink.send(message) catch |e| {
            self.abandon(id, &waiter);
            return e;
        };
        const timeout: Io.Timeout = .{ .duration = .{ .raw = options.timeout, .clock = .awake } };
        waiter.event.waitTimeout(self.io, timeout) catch |e| switch (e) {
            // Unless the answer took it off the list at the same moment: then
            // it is being set, and is taken.
            error.Timeout => if (self.forget(id)) return error.Timeout else waiter.event.waitUncancelable(self.io),
            error.Canceled => {
                self.abandon(id, &waiter);
                return error.Canceled;
            },
        };
        return self.decode(T, waiter.answer);
    }

    /// Sends a notification for `method` with `params` (`null` for none).
    pub fn notify(self: *Peer, sink: Sink, method: []const u8, params: anytype) !void {
        const message = try encodeRequest(self.allocator, null, method, params);
        defer self.allocator.free(message);
        try sink.send(message);
    }

    /// Decodes `message` and acts on it: requests and notifications go to
    /// the methods of `Methods`, a response wakes the request waiting for
    /// it. Whatever has to be answered (responses, errors) goes to `sink` as
    /// one message, a batch's as one array. `env` resolves the methods'
    /// other parameters (`env.require(T)`); `{}` when they have none.
    ///
    /// Errors are the sink's and allocation failures only: everything wrong
    /// with the message, or in a method, is answered on the wire.
    pub fn receive(self: *Peer, comptime Methods: type, message: []const u8, sink: Sink, env: anytype) !void {
        comptime checkMethods(Methods, @TypeOf(env));
        var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena_state.deinit();
        if (try self.reply(Methods, arena_state.allocator(), message, sink, env)) |bytes| try sink.send(bytes);
    }

    fn reply(self: *Peer, comptime Methods: type, arena: Allocator, message: []const u8, sink: Sink, env: anytype) !?[]const u8 {
        const doc = json.parseFromSliceLeaky(json.Value, arena, message, .{ .duplicate_field_behavior = .use_last }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return try errorResponse(arena, .null, codes.parse_error, "Parse error", null),
        };
        const items = switch (doc) {
            .array => |a| a.items,
            else => return self.handle(Methods, arena, doc, sink, env),
        };
        if (items.len == 0) return try invalidRequest(arena, .null);
        // A batch: the answers in one array, none for notifications only.
        var out: Io.Writer.Allocating = .init(arena);
        var count: usize = 0;
        for (items) |item| {
            const one = try self.handle(Methods, arena, item, sink, env) orelse continue;
            out.writer.writeByte(if (count == 0) '[' else ',') catch return error.OutOfMemory;
            out.writer.writeAll(one) catch return error.OutOfMemory;
            count += 1;
        }
        if (count == 0) return null;
        out.writer.writeByte(']') catch return error.OutOfMemory;
        return out.written();
    }

    /// One message, or one element of a batch: the response to send, if any.
    fn handle(self: *Peer, comptime Methods: type, arena: Allocator, item: json.Value, sink: Sink, env: anytype) !?[]const u8 {
        const obj = switch (item) {
            .object => |o| o,
            else => return try invalidRequest(arena, .null),
        };
        // No `id` member: a notification. `"id": null` is a request (the
        // spec discourages it, but answers it).
        const id: ?json.Value = if (obj.get("id")) |v| switch (v) {
            .integer, .string, .number_string, .null => v,
            else => return try invalidRequest(arena, .null),
        } else null;
        const reply_id = id orelse .null;
        const has_version = if (obj.get("jsonrpc")) |v| v == .string and std.mem.eql(u8, v.string, version) else false;
        if (!has_version) return try invalidRequest(arena, reply_id);
        if (obj.get("method")) |m| {
            const method = switch (m) {
                .string => |s| s,
                else => return try invalidRequest(arena, reply_id),
            };
            const params = obj.get("params");
            if (params) |p| switch (p) {
                .array, .object => {},
                else => return try invalidRequest(arena, reply_id),
            };
            return self.dispatch(Methods, arena, method, params, id, sink, env);
        }
        if (obj.contains("result") or obj.contains("error")) {
            try self.settleResponse(obj, id);
            return null;
        }
        return try invalidRequest(arena, reply_id);
    }

    fn dispatch(
        self: *Peer,
        comptime Methods: type,
        arena: Allocator,
        method: []const u8,
        params: ?json.Value,
        id: ?json.Value,
        sink: Sink,
        env: anytype,
    ) !?[]const u8 {
        const call: Call = .{ .peer = self, .sink = sink, .id = id, .method = method };
        inline for (comptime methodNames(Methods)) |name| {
            if (std.mem.eql(u8, method, name)) return invoke(Methods, name, arena, call, params, env);
        }
        if (id) |i| return try errorResponse(arena, i, codes.method_not_found, "Method not found", null);
        log.debug("notification of an unknown method: {s}", .{method});
        return null;
    }

    /// A response from the other side: the answer of the request waiting
    /// for its id, or dropped (with a warning) when none is.
    fn settleResponse(self: *Peer, obj: json.ObjectMap, id: ?json.Value) !void {
        const result = obj.get("result");
        const err = obj.get("error");
        // Our requests' ids are integers.
        const key: i64 = blk: {
            if (id) |v| if (v == .integer) break :blk v.integer;
            if (err) |e| {
                log.warn("the other side reports an error for no request of ours: {f}", .{json.fmt(e, .{})});
            } else {
                log.warn("a response to no request of ours", .{});
            }
            return;
        };
        const valid = (result == null) != (err == null) and (err == null or err.? == .object);
        const answer: Answer = if (!valid) .invalid else if (result) |r|
            .{ .result = try stringifyAlloc(self.allocator, r) }
        else
            .{ .@"error" = try stringifyAlloc(self.allocator, err.?) };
        if (!self.settle(key, answer)) {
            switch (answer) {
                .result, .@"error" => |bytes| self.allocator.free(bytes),
                else => {},
            }
            log.warn("a response to no pending request: id {d}", .{key});
        }
    }

    fn register(self: *Peer, waiter: *Waiter) !i64 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closed) return error.Closed;
        const id = self.next_id;
        try self.pending.put(self.allocator, id, waiter);
        self.next_id += 1;
        return id;
    }

    /// Takes `id` off the pending requests; false when an answer (or
    /// `close`) took it first, and so is setting its waiter.
    fn forget(self: *Peer, id: i64) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.pending.remove(id);
    }

    /// Gives up on `id`'s answer, freeing it if it was already on its way.
    fn abandon(self: *Peer, id: i64, waiter: *Waiter) void {
        if (self.forget(id)) return;
        waiter.event.waitUncancelable(self.io);
        switch (waiter.answer) {
            .result, .@"error" => |bytes| self.allocator.free(bytes),
            else => {},
        }
    }

    /// Wakes the request waiting for `id` with `answer`; false when none is.
    fn settle(self: *Peer, id: i64, answer: Answer) bool {
        const waiter = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const entry = self.pending.fetchRemove(id) orelse return false;
            break :blk entry.value;
        };
        waiter.answer = answer;
        waiter.event.set(self.io);
        return true;
    }

    fn decode(self: *Peer, comptime T: type, answer: Answer) !json.Parsed(Response(T)) {
        const bytes = switch (answer) {
            .closed => return error.Closed,
            .invalid => return error.InvalidReply,
            .result, .@"error" => |b| b,
        };
        defer self.allocator.free(bytes);
        const arena = try self.allocator.create(std.heap.ArenaAllocator);
        errdefer self.allocator.destroy(arena);
        arena.* = .init(self.allocator);
        errdefer arena.deinit();
        const options: json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };
        const value: Response(T) = switch (answer) {
            .result => .{ .result = json.parseFromSliceLeaky(T, arena.allocator(), bytes, options) catch |e| return replyError(e) },
            .@"error" => .{ .@"error" = json.parseFromSliceLeaky(ErrorObject, arena.allocator(), bytes, options) catch |e| return replyError(e) },
            else => unreachable,
        };
        return .{ .arena = arena, .value = value };
    }
};

fn replyError(e: anyerror) error{ OutOfMemory, InvalidReply } {
    return if (e == error.OutOfMemory) error.OutOfMemory else error.InvalidReply;
}

/// The `pub fn`s of `Methods`: its methods, by name.
fn methodNames(comptime Methods: type) []const []const u8 {
    comptime {
        var names: []const []const u8 = &.{};
        for (std.meta.declarations(Methods)) |d| {
            if (@typeInfo(@TypeOf(@field(Methods, d))) == .@"fn") names = names ++ .{d};
        }
        return names;
    }
}

fn isParams(comptime P: type) bool {
    return switch (@typeInfo(P)) {
        .@"struct" => @hasDecl(P, "jsonrpc_params"),
        else => false,
    };
}

fn isResponse(comptime R: type) bool {
    return switch (@typeInfo(R)) {
        .@"union" => @hasDecl(R, "jsonrpc_result"),
        else => false,
    };
}

fn checkMethods(comptime Methods: type, comptime Env: type) void {
    for (methodNames(Methods)) |name| {
        const info = @typeInfo(@TypeOf(@field(Methods, name))).@"fn";
        for (info.param_types, 0..) |p, i| {
            const P = p orelse @compileError("JSON-RPC method '" ++ name ++ "' takes anytype, which can't be resolved.");
            if (isParams(P)) {
                if (i != 0) @compileError("JSON-RPC method '" ++ name ++ "': jsonrpc.Params must be the first parameter.");
                continue;
            }
            if (P == Call) continue;
            if (Env == void) @compileError("JSON-RPC method '" ++ name ++ "' needs a " ++ @typeName(P) ++
                ", but receive was given no env to resolve it.");
        }
    }
}

/// Runs method `name` for `call`: the response to send, if it is a request.
fn invoke(comptime Methods: type, comptime name: []const u8, arena: Allocator, call: Call, params: ?json.Value, env: anytype) !?[]const u8 {
    const f = @field(Methods, name);
    const F = @TypeOf(f);
    var args: std.meta.ArgsTuple(F) = undefined;
    inline for (@typeInfo(F).@"fn".param_types, 0..) |p, i| {
        const P = p.?;
        if (comptime isParams(P)) {
            const value = json.parseFromValueLeaky(P.jsonrpc_params, arena, params orelse .null, .{ .ignore_unknown_fields = true }) catch |e| {
                if (e == error.OutOfMemory) return error.OutOfMemory;
                return failed(arena, call, codes.invalid_params, "Invalid params", @errorName(e));
            };
            args[i] = .{ .value = value };
        } else if (P == Call) {
            args[i] = call;
        } else {
            args[i] = env.require(P) catch |e| return failed(arena, call, codes.internal_error, "Internal error", @errorName(e));
        }
    }
    const Ret = @typeInfo(F).@"fn".return_type.?;
    const returned = @call(.auto, f, args);
    const value = if (comptime @typeInfo(Ret) == .error_union) returned catch |e| {
        if (@as(anyerror, e) == error.InvalidParams) return failed(arena, call, codes.invalid_params, "Invalid params", @errorName(e));
        return failed(arena, call, codes.internal_error, "Internal error", @errorName(e));
    } else returned;
    const id = call.id orelse return null;
    if (comptime isResponse(@TypeOf(value))) return switch (value) {
        .result => |r| try encodeResponse(arena, id, "result", r),
        .@"error" => |e| try encodeResponse(arena, id, "error", e),
    };
    return try encodeResponse(arena, id, "result", value);
}

/// A method failed: its error object for a request; for a notification,
/// only a warning.
fn failed(arena: Allocator, call: Call, code: i64, message: []const u8, data: []const u8) !?[]const u8 {
    const id = call.id orelse {
        log.warn("notification {s} failed: {s} ({s})", .{ call.method, message, data });
        return null;
    };
    return try errorResponse(arena, id, code, message, data);
}

fn invalidRequest(arena: Allocator, id: json.Value) ![]const u8 {
    return errorResponse(arena, id, codes.invalid_request, "Invalid Request", null);
}

fn errorResponse(arena: Allocator, id: json.Value, code: i64, message: []const u8, data: ?[]const u8) ![]const u8 {
    return encodeResponse(arena, id, "error", ErrorObject{
        .code = code,
        .message = message,
        .data = if (data) |d| .{ .string = d } else null,
    });
}

fn encodeResponse(arena: Allocator, id: json.Value, comptime member: []const u8, value: anytype) ![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    writeResponse(&out.writer, id, member, value) catch return error.OutOfMemory;
    return out.written();
}

fn writeResponse(w: *Io.Writer, id: json.Value, comptime member: []const u8, value: anytype) Io.Writer.Error!void {
    var s: json.Stringify = .{ .writer = w, .options = stringify_options };
    try s.beginObject();
    try s.objectField("jsonrpc");
    try s.write(version);
    try s.objectField("id");
    try s.write(id);
    try s.objectField(member);
    if (@TypeOf(value) == void) try s.write(null) else try s.write(value);
    try s.endObject();
}

/// A request (`id` set) or notification, as JSON.
fn encodeRequest(allocator: Allocator, id: ?i64, method: []const u8, params: anytype) Allocator.Error![]u8 {
    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    writeRequest(&out.writer, id, method, params) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeRequest(w: *Io.Writer, id: ?i64, method: []const u8, params: anytype) Io.Writer.Error!void {
    var s: json.Stringify = .{ .writer = w, .options = stringify_options };
    try s.beginObject();
    try s.objectField("jsonrpc");
    try s.write(version);
    if (id) |i| {
        try s.objectField("id");
        try s.write(i);
    }
    try s.objectField("method");
    try s.write(method);
    if (@TypeOf(params) != @TypeOf(null)) {
        try s.objectField("params");
        try s.write(params);
    }
    try s.endObject();
}

fn stringifyAlloc(allocator: Allocator, value: json.Value) Allocator.Error![]u8 {
    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    json.Stringify.value(value, .{}, &out.writer) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

// ---------------------------------------------------------------------------
// Tests. The message source here is the test itself (strings in, a list
// out); `app_test.zig` drives the same code through the stream driver.

const testing = std.testing;

/// A sink keeping what is sent, from any thread; `sent` is set on each.
const Outbox = struct {
    mutex: Io.Mutex = .init,
    messages: std.ArrayList([]u8) = .empty,
    sent: Io.Event = .unset,

    pub fn send(self: *Outbox, message: []const u8) !void {
        const copy = try testing.allocator.dupe(u8, message);
        errdefer testing.allocator.free(copy);
        self.mutex.lockUncancelable(testing.io);
        defer self.mutex.unlock(testing.io);
        try self.messages.append(testing.allocator, copy);
        self.sent.set(testing.io);
    }

    fn sink(self: *Outbox) Sink {
        return .of(self);
    }

    fn deinit(self: *Outbox) void {
        for (self.messages.items) |m| testing.allocator.free(m);
        self.messages.deinit(testing.allocator);
    }
};

const Tally = struct { sum: i64 = 0, hellos: usize = 0 };

const no_env: TestEnv = .{ .tally = null };

/// What resolves the methods' other parameters, as a kwatcher `*DepCtx`
/// would.
const TestEnv = struct {
    tally: ?*Tally,

    pub fn require(self: TestEnv, comptime T: type) !T {
        if (T == *Tally) return self.tally orelse error.DependencyNotFound;
        @compileError("no " ++ @typeName(T) ++ " in tests");
    }
};

fn integer(v: ?json.Value) !i64 {
    const value = v orelse return error.InvalidParams;
    return if (value == .integer) value.integer else error.InvalidParams;
}

/// The methods of the spec's examples (jsonrpc.org, section 7), and some.
const SpecMethods = struct {
    /// By position or by name.
    pub fn subtract(params: Params(json.Value)) !i64 {
        return switch (params.value) {
            .array => |a| if (a.items.len == 2) try integer(a.items[0]) - try integer(a.items[1]) else error.InvalidParams,
            .object => |o| try integer(o.get("minuend")) - try integer(o.get("subtrahend")),
            else => error.InvalidParams,
        };
    }

    pub fn sum(params: Params([]const i64)) i64 {
        var total: i64 = 0;
        for (params.value) |n| total += n;
        return total;
    }

    pub fn update(params: Params([]const i64), tally: *Tally) void {
        for (params.value) |n| tally.sum += n;
    }

    pub fn notify_hello(params: Params([]const i64), tally: *Tally) void {
        _ = params;
        tally.hellos += 1;
    }

    pub fn get_data() struct { []const u8, i64 } {
        return .{ "hello", 5 };
    }

    pub fn divide(params: Params(struct { a: i64, b: i64 })) Response(i64) {
        if (params.value.b == 0) return .{ .@"error" = .{ .code = 1, .message = "division by zero" } };
        return .{ .result = @divTrunc(params.value.a, params.value.b) };
    }

    pub fn broken() !void {
        return error.Broken;
    }

    pub fn nothing() void {}
};

/// `message` into a fresh peer serving `SpecMethods`: what it sent back.
fn expectReplies(message: []const u8, expected: []const []const u8) !void {
    var tally: Tally = .{};
    try expectRepliesWith(.{ .tally = &tally }, message, expected);
}

fn expectRepliesWith(env: TestEnv, message: []const u8, expected: []const []const u8) !void {
    var peer: Peer = .init(testing.io, testing.allocator);
    defer peer.deinit();
    var outbox: Outbox = .{};
    defer outbox.deinit();
    try peer.receive(SpecMethods, message, outbox.sink(), env);
    try testing.expectEqual(expected.len, outbox.messages.items.len);
    for (expected, outbox.messages.items) |e, got| try testing.expectEqualStrings(e, got);
}

test "the spec's examples: requests by position and by name, notifications, unknown methods" {
    try expectReplies(
        \\{"jsonrpc": "2.0", "method": "subtract", "params": [42, 23], "id": 1}
    , &.{
        \\{"jsonrpc":"2.0","id":1,"result":19}
    });
    try expectReplies(
        \\{"jsonrpc": "2.0", "method": "subtract", "params": [23, 42], "id": 2}
    , &.{
        \\{"jsonrpc":"2.0","id":2,"result":-19}
    });
    try expectReplies(
        \\{"jsonrpc": "2.0", "method": "subtract", "params": {"subtrahend": 23, "minuend": 42}, "id": 3}
    , &.{
        \\{"jsonrpc":"2.0","id":3,"result":19}
    });
    try expectReplies(
        \\{"jsonrpc": "2.0", "method": "foobar", "id": "1"}
    , &.{
        \\{"jsonrpc":"2.0","id":"1","error":{"code":-32601,"message":"Method not found"}}
    });

    // A notification runs, and is not answered.
    var tally: Tally = .{};
    try expectRepliesWith(.{ .tally = &tally },
        \\{"jsonrpc": "2.0", "method": "update", "params": [1,2,3,4,5]}
    , &.{});
    try testing.expectEqual(@as(i64, 15), tally.sum);
    try expectReplies(
        \\{"jsonrpc": "2.0", "method": "foobar"}
    , &.{});
}

test "the spec's examples: parse errors and invalid requests" {
    const parse_error =
        \\{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Parse error"}}
    ;
    const invalid =
        \\{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"Invalid Request"}}
    ;
    try expectReplies(
        \\{"jsonrpc": "2.0", "method": "foobar, "params": "bar", "baz]
    , &.{parse_error});
    try expectReplies(
        \\{"jsonrpc": "2.0", "method": 1, "params": "bar"}
    , &.{invalid});
    // A batch that is not JSON is one parse error.
    try expectReplies(
        \\[
        \\  {"jsonrpc": "2.0", "method": "sum", "params": [1,2,4], "id": "1"},
        \\  {"jsonrpc": "2.0", "method"
        \\]
    , &.{parse_error});
    try expectReplies("", &.{parse_error});
    try expectReplies("{}", &.{invalid});
    try expectReplies("42", &.{invalid});
}

test "the spec's examples: batches" {
    const invalid =
        \\{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"Invalid Request"}}
    ;
    // An empty batch is one invalid request, not an empty array.
    try expectReplies("[]", &.{invalid});
    try expectReplies("[1]", &.{"[" ++ invalid ++ "]"});
    try expectReplies("[1,2,3]", &.{"[" ++ invalid ++ "," ++ invalid ++ "," ++ invalid ++ "]"});

    var tally: Tally = .{};
    try expectRepliesWith(.{ .tally = &tally },
        \\[
        \\  {"jsonrpc": "2.0", "method": "sum", "params": [1,2,4], "id": "1"},
        \\  {"jsonrpc": "2.0", "method": "notify_hello", "params": [7]},
        \\  {"jsonrpc": "2.0", "method": "subtract", "params": [42,23], "id": "2"},
        \\  {"foo": "boo"},
        \\  {"jsonrpc": "2.0", "method": "foo.get", "params": {"name": "myself"}, "id": "5"},
        \\  {"jsonrpc": "2.0", "method": "get_data", "id": "9"}
        \\]
    , &.{
        \\[{"jsonrpc":"2.0","id":"1","result":7},{"jsonrpc":"2.0","id":"2","result":19},{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"Invalid Request"}},{"jsonrpc":"2.0","id":"5","error":{"code":-32601,"message":"Method not found"}},{"jsonrpc":"2.0","id":"9","result":["hello",5]}]
    });
    try testing.expectEqual(@as(usize, 1), tally.hellos);

    // Notifications only: nothing at all comes back.
    try expectRepliesWith(.{ .tally = &tally },
        \\[
        \\  {"jsonrpc": "2.0", "method": "notify_sum", "params": [1,2,4]},
        \\  {"jsonrpc": "2.0", "method": "notify_hello", "params": [7]}
        \\]
    , &.{});
    try testing.expectEqual(@as(usize, 2), tally.hellos);
}

test "what a method returns or fails with is its response, with the request's id" {
    // A null id is answered with it.
    try expectReplies(
        \\{"jsonrpc":"2.0","method":"nothing","id":null}
    , &.{
        \\{"jsonrpc":"2.0","id":null,"result":null}
    });
    try expectReplies(
        \\{"jsonrpc":"2.0","method":"divide","params":{"a":7,"b":2},"id":"x"}
    , &.{
        \\{"jsonrpc":"2.0","id":"x","result":3}
    });
    // The method's own error object.
    try expectReplies(
        \\{"jsonrpc":"2.0","method":"divide","params":{"a":7,"b":0},"id":4}
    , &.{
        \\{"jsonrpc":"2.0","id":4,"error":{"code":1,"message":"division by zero"}}
    });
    // Params that don't parse, and a method's own InvalidParams.
    try expectReplies(
        \\{"jsonrpc":"2.0","method":"divide","params":{"a":7},"id":5}
    , &.{
        \\{"jsonrpc":"2.0","id":5,"error":{"code":-32602,"message":"Invalid params","data":"MissingField"}}
    });
    try expectReplies(
        \\{"jsonrpc":"2.0","method":"subtract","params":["a",1],"id":6}
    , &.{
        \\{"jsonrpc":"2.0","id":6,"error":{"code":-32602,"message":"Invalid params","data":"InvalidParams"}}
    });
    // Any other error, and a dependency the env does not have.
    try expectReplies(
        \\{"jsonrpc":"2.0","method":"broken","id":7}
    , &.{
        \\{"jsonrpc":"2.0","id":7,"error":{"code":-32603,"message":"Internal error","data":"Broken"}}
    });
    try expectRepliesWith(.{ .tally = null },
        \\{"jsonrpc":"2.0","method":"update","params":[1],"id":8}
    , &.{
        \\{"jsonrpc":"2.0","id":8,"error":{"code":-32603,"message":"Internal error","data":"DependencyNotFound"}}
    });
    // A notification's failure is not answered.
    try expectReplies(
        \\{"jsonrpc":"2.0","method":"broken"}
    , &.{});
}

test "requests that break the spec's rules are invalid, with their id when it is one" {
    const invalid_9 =
        \\{"jsonrpc":"2.0","id":9,"error":{"code":-32600,"message":"Invalid Request"}}
    ;
    const invalid_null =
        \\{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"Invalid Request"}}
    ;
    // No, or another, version.
    try expectReplies(
        \\{"method":"sum","params":[1],"id":9}
    , &.{invalid_9});
    try expectReplies(
        \\{"jsonrpc":"1.0","method":"sum","params":[1],"id":9}
    , &.{invalid_9});
    // Params that are not structured.
    try expectReplies(
        \\{"jsonrpc":"2.0","method":"sum","params":1,"id":9}
    , &.{invalid_9});
    // An id that can't be one.
    try expectReplies(
        \\{"jsonrpc":"2.0","method":"sum","params":[1],"id":{"n":9}}
    , &.{invalid_null});
    try expectReplies(
        \\{"jsonrpc":"2.0","method":"sum","params":[1],"id":1.5}
    , &.{invalid_null});
    // Neither a request nor a response.
    try expectReplies(
        \\{"jsonrpc":"2.0","id":9}
    , &.{invalid_9});
}

/// One direction of two peers wired back to back: a message sent on it is
/// received, at once, by the peer at the other end.
fn Wire(comptime Methods: type) type {
    return struct {
        to: *Peer,
        /// The other direction: where the receiving peer answers.
        back: Sink = undefined,
        env: TestEnv,

        pub fn send(self: *@This(), message: []const u8) !void {
            try self.to.receive(Methods, message, self.back, self.env);
        }
    };
}

/// The client side: answers the server's own requests.
const ClientMethods = struct {
    pub fn @"workspace/configuration"(params: Params(struct { section: []const u8 })) !struct { verbose: bool } {
        if (!std.mem.eql(u8, params.value.section, "lsp")) return error.InvalidParams;
        return .{ .verbose = true };
    }
};

/// The server side: `ask` asks the client before it answers.
const ServerMethods = struct {
    pub fn subtract(params: Params(json.Value)) !i64 {
        return SpecMethods.subtract(params);
    }

    pub fn update(params: Params([]const i64), tally: *Tally) void {
        SpecMethods.update(params, tally);
    }

    pub fn ask(call: Call) !bool {
        const config = try call.request(struct { verbose: bool }, "workspace/configuration", .{ .section = "lsp" }, .{});
        defer config.deinit();
        return switch (config.value) {
            .result => |r| r.verbose,
            .@"error" => error.Refused,
        };
    }
};

test "an in-memory message source: requests both ways between two peers wired back to back" {
    const io = testing.io;
    var tally: Tally = .{};
    var client: Peer = .init(io, testing.allocator);
    defer client.deinit();
    var server: Peer = .init(io, testing.allocator);
    defer server.deinit();
    var to_server: Wire(ServerMethods) = .{ .to = &server, .env = .{ .tally = &tally } };
    var to_client: Wire(ClientMethods) = .{ .to = &client, .env = .{ .tally = null } };
    to_server.back = .of(&to_client);
    to_client.back = .of(&to_server);

    const diff = try client.request(.of(&to_server), i64, "subtract", .{ 42, 23 }, .{});
    defer diff.deinit();
    try testing.expectEqual(@as(i64, 19), diff.value.result);

    // The server's method sends its own request to the client and waits for
    // the answer before it answers.
    const asked = try client.request(.of(&to_server), bool, "ask", null, .{});
    defer asked.deinit();
    try testing.expect(asked.value.result);

    // An error object comes back as one.
    const unknown = try client.request(.of(&to_server), json.Value, "foobar", .{ .x = 1 }, .{});
    defer unknown.deinit();
    try testing.expectEqual(codes.method_not_found, unknown.value.@"error".code);
    try testing.expectEqualStrings("Method not found", unknown.value.@"error".message);

    // A result that is not the type asked for.
    try testing.expectError(error.InvalidReply, client.request(.of(&to_server), bool, "subtract", .{ 1, 2 }, .{}));

    try client.notify(.of(&to_server), "update", .{ 4, 5 });
    try testing.expectEqual(@as(i64, 9), tally.sum);
    try testing.expectEqual(@as(usize, 0), client.pending.count());
    try testing.expectEqual(@as(usize, 0), server.pending.count());
}

fn requestSubtract(peer: *Peer, sink: Sink, timeout: Io.Duration) !json.Parsed(Response(i64)) {
    return peer.request(sink, i64, "subtract", .{ 5, 3 }, .{ .timeout = timeout });
}

test "a request waits for its answer, paired by id, from another thread" {
    const io = testing.io;
    var peer: Peer = .init(io, testing.allocator);
    defer peer.deinit();
    var outbox: Outbox = .{};
    defer outbox.deinit();
    var task = try io.concurrent(requestSubtract, .{ &peer, outbox.sink(), Io.Duration.fromSeconds(30) });
    try outbox.sent.wait(io);
    try testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":1,"method":"subtract","params":[5,3]}
    , outbox.messages.items[0]);
    // Another id first: no request of ours waits for it.
    try peer.receive(SpecMethods,
        \\{"jsonrpc":"2.0","id":2,"result":0}
    , outbox.sink(), no_env);
    try peer.receive(SpecMethods,
        \\{"jsonrpc":"2.0","id":1,"result":2}
    , outbox.sink(), no_env);
    const answer = try task.await(io);
    defer answer.deinit();
    try testing.expectEqual(@as(i64, 2), answer.value.result);
    // Responses are never answered.
    try testing.expectEqual(@as(usize, 1), outbox.messages.items.len);
}

test "a request without an answer times out and is forgotten; a late answer is dropped" {
    const io = testing.io;
    var peer: Peer = .init(io, testing.allocator);
    defer peer.deinit();
    var outbox: Outbox = .{};
    defer outbox.deinit();
    try testing.expectError(error.Timeout, requestSubtract(&peer, outbox.sink(), .fromMilliseconds(20)));
    try testing.expectEqual(@as(usize, 0), peer.pending.count());
    try peer.receive(SpecMethods,
        \\{"jsonrpc":"2.0","id":1,"result":2}
    , outbox.sink(), no_env);
    try testing.expectEqual(@as(usize, 1), outbox.messages.items.len);
    // The next request has a new id.
    try testing.expectError(error.Timeout, requestSubtract(&peer, outbox.sink(), .fromMilliseconds(1)));
    try testing.expect(std.mem.find(u8, outbox.messages.items[1], "\"id\":2") != null);
}

test "a malformed response to a waiting request is InvalidReply" {
    const io = testing.io;
    var peer: Peer = .init(io, testing.allocator);
    defer peer.deinit();
    var outbox: Outbox = .{};
    defer outbox.deinit();
    var task = try io.concurrent(requestSubtract, .{ &peer, outbox.sink(), Io.Duration.fromSeconds(30) });
    try outbox.sent.wait(io);
    try peer.receive(SpecMethods,
        \\{"jsonrpc":"2.0","id":1,"result":2,"error":{"code":1,"message":"both"}}
    , outbox.sink(), no_env);
    try testing.expectError(error.InvalidReply, task.await(io));
}

test "close fails the waiting requests and every later one" {
    const io = testing.io;
    var peer: Peer = .init(io, testing.allocator);
    defer peer.deinit();
    var outbox: Outbox = .{};
    defer outbox.deinit();
    var task = try io.concurrent(requestSubtract, .{ &peer, outbox.sink(), Io.Duration.fromSeconds(30) });
    try outbox.sent.wait(io);
    peer.close();
    try testing.expectError(error.Closed, task.await(io));
    try testing.expectError(error.Closed, requestSubtract(&peer, outbox.sink(), .fromSeconds(30)));
    try testing.expectEqual(@as(usize, 1), outbox.messages.items.len);
}

test "a request the sink refuses is an error and not left waiting" {
    const Refusing = struct {
        pub fn send(_: *const @This(), _: []const u8) !void {
            return error.QueueFull;
        }
    };
    var peer: Peer = .init(testing.io, testing.allocator);
    defer peer.deinit();
    const refusing: Refusing = .{};
    try testing.expectError(error.QueueFull, requestSubtract(&peer, .of(&refusing), .fromSeconds(30)));
    try testing.expectEqual(@as(usize, 0), peer.pending.count());
    try testing.expectError(error.QueueFull, peer.notify(.of(&refusing), "update", null));
}
