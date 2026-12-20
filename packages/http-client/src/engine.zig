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

//! The one shared request engine: builds the request, performs the exchange
//! through the route's bound transport, routes the response to the matched
//! handler. The mode rides the `Bound` fold at runtime: `.dispatch` (async
//! pool) discards the handler result and reports failures to the driver;
//! `.invoke` (sync) returns the matched handler's result and propagates
//! failures to the caller. Both paths enter through the route's `call`, so
//! middleware wraps intercept sync invokes exactly like async dispatches.
//!
//! `Base` is the RouteBase (identity + parsed route string — `mod`-able by
//! middleware); `Model` is the innermost route factory's comptime bundle
//! (handlers, table, codec info). The split is what keeps the wrap contract
//! small: wrappers re-export the handful of decls RouteBase names, never the
//! engine internals.
//!
//! Signalling errors (never bugs, filtered by the async dispatcher):
//! - `error.RequestCancelled` — the route's `request` returned null.
//! - `error.HandledTransportFailure` — a transport failure that the route's
//!   own `failed` handler already consumed (async only).
//! - `error.UnroutedSuccess` — a 2xx nothing matched (async: debug-logged).

const std = @import("std");
const metac = @import("kw-core").meta;
const PersistentAllocator = @import("kw-core").mem.PersistentAllocator;
const TaggedAllocator = @import("kw-core").mem.TaggedAllocator;
const core = @import("kw-core");
const dep = core.deps;

const log = std.log.scoped(.http_client);

const routes = @import("routes.zig");
const codec = @import("codec.zig");
const request_mod = @import("request.zig");
const transport_mod = @import("transport.zig");
const url_mod = @import("url.zig");

const Header = transport_mod.Header;

pub const Mode = enum {
    /// Async path: called by the driver's request pool; the handler result
    /// is discarded, failures go to the driver ErrorHandler.
    dispatch,
    /// Sync path: runs on the caller's thread; the matched handler's result
    /// is returned; failures propagate to the caller.
    invoke,
};

/// Copy a structurally-equal struct field-by-field (handlers may declare
/// their captures/query shape inline as a nominally distinct type).
fn convert(comptime Dst: type, src: anytype) Dst {
    var out: Dst = undefined;
    inline for (metac.fields(Dst)) |f| {
        @field(out, f.name) = @field(src, f.name);
    }
    return out;
}

fn scopedAllocator(inj: *dep.DepCtx) !std.mem.Allocator {
    const scoped = try inj.require(core.mem.ScopedAllocator);
    return scoped.value;
}

/// Scoped DI context backing request/response body memory. The pooled scope
/// allocator is a single ~8KiB bump block — plenty for URLs and headers,
/// far too small for real response bodies — so bodies go through a lazily
/// created arena on this ctx instead (the AuthCtx pattern): the hub tears it
/// down at scope end, which is exactly the documented lifetime of handler
/// results ("they die with the caller's scope"). Registered per driver
/// category by `defaultFor`; when absent (bare test fixtures, foreign-scope
/// invokes without registration) the engine falls back to the scope block.
pub const RequestArena = struct {
    arena: ?std.heap.ArenaAllocator = null,

    pub fn deconstruct(self: *RequestArena) void {
        if (self.arena) |*a| a.deinit();
        self.arena = null;
    }
};

/// The allocator for body-sized data (wire bodies, decoded values).
fn bodyAllocator(inj: *dep.DepCtx, fallback: std.mem.Allocator) std.mem.Allocator {
    const ctx = inj.require(*RequestArena) catch return fallback;
    if (ctx.arena == null) {
        const route_alloc = inj.require(TaggedAllocator) catch return fallback;
        ctx.arena = std.heap.ArenaAllocator.init(route_alloc.allocator());
    }
    return ctx.arena.?.allocator();
}

const HeaderList = struct {
    items: std.ArrayList(Header) = .empty,
    allocator: std.mem.Allocator,

    /// Last-wins on name collision (the secret mark goes with the value).
    fn put(self: *HeaderList, header: Header) !void {
        for (self.items.items) |*h| {
            if (std.ascii.eqlIgnoreCase(h.name, header.name)) {
                h.value = header.value;
                h.secret = header.secret;
                return;
            }
        }
        try self.items.append(self.allocator, header);
    }

    fn has(self: *const HeaderList, name: []const u8) bool {
        for (self.items.items) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, name)) return true;
        }
        return false;
    }
};

fn assembleHeaders(
    comptime accept: []const u8,
    conf: *const @import("config.zig").Config,
    correlation: core.correlation.CorrelationID,
    extra: []const Header,
    allocator: std.mem.Allocator,
) ![]const Header {
    var list = HeaderList{ .allocator = allocator };
    for (conf.default_headers) |h| try list.put(h);

    if (conf.propagate_correlation and !correlation.isUnset()) {
        try list.put(.{ .name = "x-correlation-id", .value = try allocator.print("{f}", .{correlation}) });
    }

    // Derived Accept; an explicit one (defaults or per-request headers) wins.
    var explicit_accept = list.has("accept");
    for (extra) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "accept")) explicit_accept = true;
    }
    if (!explicit_accept) try list.put(.{ .name = "accept", .value = accept });

    for (extra) |h| try list.put(h);

    return list.items.items;
}

fn redirectPolicy(comptime Model: type, conf: *const @import("config.zig").Config) transport_mod.RedirectPolicy {
    return .{
        .max = conf.redirects.max,
        .cross_origin = conf.redirects.cross_origin,
        .claimed = if (comptime Model.form == .operation) Model.claimed else &.{},
        .class_claimed = if (comptime Model.form == .operation) Model.class_claimed else false,
    };
}

pub fn perform(
    comptime Base: type,
    comptime Model: type,
    inj: *dep.DepCtx,
    bound: routes.Bound(Model.Ctx),
) anyerror!Model.Result {
    const allocator = try scopedAllocator(inj);
    return switch (comptime Model.form) {
        .simple => performSimple(Base, Model, inj, bound, allocator),
        .operation => performOperation(Base, Model, inj, bound, allocator),
    };
}

// ---------------------------------------------------------------------------
// Simple declaration routes
// ---------------------------------------------------------------------------

fn performSimple(
    comptime Base: type,
    comptime Model: type,
    inj: *dep.DepCtx,
    bound: routes.Bound(Model.Ctx),
    allocator: std.mem.Allocator,
) anyerror!Model.Result {
    const target = try url_mod.build(
        Base.inner.segments,
        Model.RContext,
        inj,
        bound.conf.base_uri,
        .{},
        .{},
        allocator,
    );
    const headers = try assembleHeaders(Model.accept, bound.conf, bound.correlation, &.{}, allocator);

    const ex = try bound.transport.open(.{
        .method = Base.method,
        .url = target,
        .headers = headers,
        .body = .none,
        .timeout_ms = bound.conf.timeout_ms,
        .redirects = redirectPolicy(Model, bound.conf),
        .route = Base.id,
        .correlation = bound.correlation,
        .norecord = Base.inner.norecord,
    }, allocator);
    defer ex.release();

    if (ex.status.class() != .success) {
        log.warn("{s}: unexpected status {d}", .{ Base.id, @backingInt(ex.status) });
        return error.UnexpectedStatus;
    }

    const value = try codec.decodeAs(Model.ResponseSchema, ex.reader, bodyAllocator(inj, allocator), ex.contentType());

    if (comptime Base.inner.provide) {
        @import("provide.zig").store(Model.ResponseSchema, inj, value, allocator) catch |e| {
            log.warn("{s}: failed to store PROVIDE value: {t}", .{ Base.id, e });
        };
    }

    return value;
}

// ---------------------------------------------------------------------------
// Operation routes
// ---------------------------------------------------------------------------

fn performOperation(
    comptime Base: type,
    comptime Model: type,
    inj: *dep.DepCtx,
    bound: routes.Bound(Model.Ctx),
    allocator: std.mem.Allocator,
) anyerror!Model.Result {
    const info = Model.request_info;
    const Op = Model.Operation;
    const Captures = Model.CapturesT;
    const Query = Model.QueryT;

    // -- run the request builder (DI after the ctx param) -------------------
    const rf = Op.request;
    var args: std.meta.ArgsTuple(@TypeOf(rf)) = undefined;
    const di_start = comptime if (Model.has_ctx_param) 1 else 0;
    if (comptime Model.has_ctx_param) args[0] = bound.ctx;
    inline for (di_start..args.len) |i| {
        args[i] = try inj.require(@TypeOf(args[i]));
    }
    const raw_ret = @call(.auto, rf, args);
    const unerr = if (comptime info.error_union) try raw_ret else raw_ret;
    const ret = blk: {
        if (comptime info.optional) {
            break :blk unerr orelse return error.RequestCancelled;
        }
        break :blk unerr;
    };

    // -- effective captures/query/body/overrides ----------------------------
    var captures: Captures = if (comptime @hasField(Model.Ctx, "captures")) bound.ctx.captures else .{};
    var query: Query = if (comptime @hasField(Model.Ctx, "query")) bound.ctx.query else .{};
    var extra_headers: []const Header = &.{};
    var timeout_ms: u64 = bound.conf.timeout_ms;
    var base_uri: []const u8 = bound.conf.base_uri;

    var plan: transport_mod.BodyPlan = .none;
    if (comptime info.Body) |B| {
        const body_alloc = bodyAllocator(inj, allocator);
        if (comptime info.returns_override) {
            if (ret.body) |body_value| plan = try planBody(B, body_value, body_alloc);
        } else {
            plan = try planBody(B, ret, body_alloc);
        }
    }
    if (comptime info.returns_override) {
        switch (ret.captures) {
            .passthrough => {},
            .value => |v| captures = v,
        }
        switch (ret.query) {
            .passthrough => {},
            .value => |v| query = v,
        }
        extra_headers = ret.headers;
        if (ret.timeout_ms) |ms| timeout_ms = ms;
        if (ret.base_uri) |uri| base_uri = uri;
    }

    const target = try url_mod.build(
        Base.inner.segments,
        Model.RContext,
        inj,
        base_uri,
        captures,
        query,
        allocator,
    );
    const headers = try assembleHeaders(Model.accept, bound.conf, bound.correlation, extra_headers, allocator);

    // -- the exchange -------------------------------------------------------
    const ex = bound.transport.open(.{
        .method = Base.method,
        .url = target,
        .headers = headers,
        .body = plan,
        .timeout_ms = timeout_ms,
        .redirects = redirectPolicy(Model, bound.conf),
        .route = Base.id,
        .correlation = bound.correlation,
        .norecord = Base.inner.norecord,
    }, allocator) catch |e| {
        return runFailed(Model, inj, e, bound.mode);
    };
    defer ex.release();

    // -- response routing ---------------------------------------------------
    if (Model.table.route(ex.status)) |idx| {
        inline for (Model.shapes, 0..) |shape, i| {
            if (comptime shape.match != .failed) {
                if (i == idx) {
                    return runHandler(Base, Model, shape, inj, &ex, captures, query, allocator);
                }
            }
        }
        unreachable;
    }

    if (ex.status.class() == .success) {
        log.debug("{s}: unrouted {d} response dropped", .{ Base.id, @backingInt(ex.status) });
        return error.UnroutedSuccess;
    }
    log.warn("{s}: unrouted status {d}", .{ Base.id, @backingInt(ex.status) });
    return error.UnexpectedStatus;
}

fn planBody(comptime B: type, value: anytype, allocator: std.mem.Allocator) !transport_mod.BodyPlan {
    switch (comptime codec.classify(B)) {
        .stream => {
            if (comptime B == *std.Io.Reader) {
                return .{ .stream = .{ .reader = value } };
            }
            return .{ .stream = value };
        },
        else => {
            var out = std.Io.Writer.Allocating.init(allocator);
            try codec.encode(B, value, &out.writer);
            return .{ .buffered = .{
                .content_type = comptime codec.requestContentType(B).?,
                .bytes = try out.toOwnedSlice(),
            } };
        },
    }
}

/// Transport failure: run the route's `failed` handler if declared. Sync
/// invoke always surfaces the original error afterwards; async dispatch
/// reports `HandledTransportFailure` (filtered silently) when a handler
/// consumed it, so only unhandled failures reach the driver ErrorHandler.
fn runFailed(comptime Model: type, inj: *dep.DepCtx, err: anyerror, mode: Mode) anyerror {
    const failed_idx: ?usize = comptime blk: {
        for (Model.shapes, 0..) |s, i| {
            if (s.match == .failed) break :blk i;
        }
        break :blk null;
    };
    if (comptime failed_idx) |idx| {
        const shape = Model.shapes[idx];
        const f = @field(Model.Operation, shape.name);
        var args: std.meta.ArgsTuple(@TypeOf(f)) = undefined;
        const di_start = comptime if (shape.has_ctx) 1 else 0;
        if (comptime shape.has_ctx) {
            const CtxT = metac.params(@TypeOf(f))[0].type.?;
            var c: CtxT = undefined;
            if (comptime shape.has_err) c.err = err;
            if (comptime shape.has_attempts) c.attempts = 1;
            args[0] = c;
        }
        inline for (di_start..args.len) |i| {
            args[i] = inj.require(@TypeOf(args[i])) catch |e| return e;
        }
        const result = @call(.auto, f, args);
        switch (comptime @typeInfo(@TypeOf(result))) {
            .error_union => _ = result catch |e| return e,
            else => {},
        }
        return switch (mode) {
            .invoke => err,
            .dispatch => error.HandledTransportFailure,
        };
    }
    return err;
}

fn runHandler(
    comptime Base: type,
    comptime Model: type,
    comptime shape: routes.HandlerShape,
    inj: *dep.DepCtx,
    ex: *const transport_mod.Exchange,
    captures: anytype,
    query: anytype,
    allocator: std.mem.Allocator,
) anyerror!Model.Result {
    const f = @field(Model.Operation, shape.name);
    var args: std.meta.ArgsTuple(@TypeOf(f)) = undefined;
    const di_start = comptime if (shape.has_ctx) 1 else 0;

    if (comptime shape.has_ctx) {
        const CtxT = metac.params(@TypeOf(f))[0].type.?;
        var c: CtxT = undefined;
        if (comptime shape.Body) |B| {
            if (comptime codec.classify(B) == .stream) {
                c.body = ex.reader;
            } else {
                c.body = codec.decodeAs(B, ex.reader, bodyAllocator(inj, allocator), ex.contentType()) catch |e| {
                    log.warn("{s}: failed to decode {d} response body as {s}: {t}", .{
                        Base.id, @backingInt(ex.status), @typeName(B), e,
                    });
                    return e;
                };
            }
        }
        if (comptime shape.has_status) c.status = ex.status;
        if (comptime shape.has_headers) c.headers = .{ .headers = ex.headers };
        if (comptime shape.has_captures) c.captures = convert(shape.CapturesT.?, captures);
        if (comptime shape.has_query) c.query = convert(shape.QueryT.?, query);
        args[0] = c;
    }
    inline for (di_start..args.len) |i| {
        args[i] = try inj.require(@TypeOf(args[i]));
    }

    const result = @call(.auto, f, args);
    const payload = switch (comptime @typeInfo(@TypeOf(result))) {
        .error_union => try result,
        else => result,
    };
    return @unionInit(Model.Result, shape.name, payload);
}
