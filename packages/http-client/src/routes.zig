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

//! The comptime route model: both route forms (simple const declarations and
//! operation structs), their validation, the response routing table, the
//! `ResultOf` union for sync `invoke`, and the `RouteBase` middleware
//! contract.

const std = @import("std");
const PersistentAllocator = @import("kw-core").mem.PersistentAllocator;
const klib = @import("klib");
const core = @import("kw-core");
const dep = core.deps;
const Resolver = core.resolver.Resolver;

const Route = @import("Route.zig");
const codec = @import("codec.zig");
const request_mod = @import("request.zig");
const transport = @import("transport.zig");
const config_mod = @import("config.zig");
const engine = @import("engine.zig");
const provide = @import("provide.zig");
const kwcache = @import("kw-cache");

pub const Form = enum { simple, operation };

/// 2xx/3xx/4xx/5xx handler classes.
pub const Class = enum { success, redirect, client_error, server_error };

pub fn classOfStatus(s: u10) ?Class {
    return switch (s) {
        200...299 => .success,
        300...399 => .redirect,
        400...499 => .client_error,
        500...599 => .server_error,
        else => null,
    };
}

/// What a response handler matches. Precedence at dispatch:
/// direct -> class -> err -> any; `failed` is transport failure (no status).
pub const Match = union(enum) {
    direct: std.http.Status,
    class: Class,
    err,
    any,
    failed,
};

/// Comptime description of one declared response handler.
pub const HandlerDesc = struct {
    name: []const u8,
    match: Match,
    /// The declared ctx `body` type, if any.
    Body: ?type,
};

pub const ResponseMeta = struct {
    match: Match,
    PayloadIn: ?type,
};

pub const Meta = struct {
    /// Full declaration name — the docindex key.
    raw: []const u8,
    /// @name, or `raw`.
    name: []const u8,
    method: std.http.Method,
    /// The path template, with {captures} and [params].
    path: []const u8,
    provide: bool,
    /// Reserved for the future KWRC durable-recording mechanism; kwev
    /// records every handled event unconditionally.
    norecord: bool,
    /// The wire request body type (B), if any.
    PayloadOut: ?type,
    Captures: ?type,
    Query: ?type,
    responses: []const ResponseMeta,
};

/// The ctx type of ctx-less routes (a simple declaration, or an operation
/// whose `request` takes no context). One shared type — not a per-site
/// `struct {}` literal — so a route's `CallContext` is the SAME type across
/// `From(Routes, Context)` instantiations with different contexts; the
/// scheduler shim bridge (driver.zig) maps call-context unions by tag name
/// and relies on this identity.
const EmptyCtx = struct {};

/// The driver-resource fold handed to `call` (the sqlite `CallCtx` pattern):
/// the schedulable payload is just `ctx`; the transport and config are folded
/// in at call time by whoever holds them (the driver's dispatch, or the
/// scheduler's `parent` for sync invoke) — which is what lets `invoke` run
/// from any caller's scope without cross-category lookups.
pub fn Bound(comptime Ctx: type) type {
    return struct {
        transport: transport.Transport,
        conf: *config_mod.Config,
        ctx: Ctx,
        /// The correlation id for the outgoing x-correlation-id header.
        /// Async dispatch passes the event's stamped id; sync invoke passes
        /// a locally-hopped copy (wire-only, the event's Properties are
        /// never mutated).
        correlation: core.correlation.CorrelationID = .unset,
        /// Dispatch vs invoke semantics (failure routing). A runtime field
        /// so BOTH paths enter through the route's `call` — middleware wraps
        /// intercept sync invokes exactly like async dispatches.
        mode: engine.Mode = .dispatch,
    };
}

fn rebuildPath(comptime segments: []const Route.Segment) []const u8 {
    comptime {
        if (segments.len == 0) return "/";
        var out: []const u8 = "";
        for (segments) |s| {
            out = out ++ switch (s) {
                .static => |v| "/" ++ v,
                .capture => |v| "/{" ++ v ++ "}",
                .parameter => |v| "/[" ++ v ++ "]",
                .spread => |v| "/[..." ++ v ++ "]",
            };
        }
        return out;
    }
}

/// Validate every `[param]`/`[...spread]` spec against the app's
/// RouteContext up front — the resolver's own compile error names a missing
/// path; spreads additionally must resolve to a literal string (they are
/// spliced verbatim, so only `[]const u8` makes sense).
fn validateParams(comptime parsed: Route.Parsed, comptime Context: type) void {
    comptime {
        for (parsed.segments) |seg| {
            switch (seg) {
                .parameter => |spec| _ = Resolver(Context).resolveType(spec),
                .spread => |spec| {
                    const T = Resolver(Context).resolveType(spec);
                    if (T != []const u8)
                        @compileError("spread parameter '[..." ++ spec ++
                            "]' must resolve to []const u8 (it is spliced verbatim); got '" ++ @typeName(T) ++ "'");
                },
                else => {},
            }
        }
    }
}

/// Peel an error union off a return type.
fn Peel(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .error_union => |eu| eu.payload,
        else => T,
    };
}

/// Is this parameter type a handler ctx struct (as opposed to a DI dep)?
/// Rule: the first parameter is the ctx iff it is a plain (non-tuple,
/// non-pointer) struct. DI dependencies are taken by pointer (or are
/// vtable/interface structs — take those *after* a `ctx` or use a pointer).
fn isCtxStruct(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => |s| !s.is_tuple,
        else => false,
    };
}

fn diDeps(comptime f: anytype, comptime start: usize) []const type {
    comptime {
        const params = @typeInfo(@TypeOf(f)).@"fn".params;
        var deps: []const type = &.{};
        for (params[start..]) |p| {
            deps = deps ++ .{p.type orelse @compileError("egress route handlers cannot take generic parameters")};
        }
        return deps;
    }
}

fn checkAllowedFields(
    comptime T: type,
    comptime allowed: []const []const u8,
    comptime where: []const u8,
) void {
    comptime {
        for (std.meta.fields(T)) |f| {
            for (allowed) |a| {
                if (std.mem.eql(u8, f.name, a)) break;
            } else {
                var list: []const u8 = "";
                for (allowed, 0..) |a, i| list = list ++ (if (i == 0) "" else ", ") ++ a;
                @compileError(where ++ ": unknown field '" ++ f.name ++ "' (allowed: " ++ list ++ ")");
            }
        }
    }
}

/// Structural equality for ctx sub-structs: handlers may re-declare the
/// captures/query shape inline (anonymous struct types are nominally
/// distinct), so "must match Ctx's" means same field names with identical
/// field types, both directions.
fn sameShape(comptime A: type, comptime B: type) bool {
    comptime {
        if (A == B) return true;
        if (@typeInfo(A) != .@"struct" or @typeInfo(B) != .@"struct") return false;
        const af = std.meta.fields(A);
        const bf = std.meta.fields(B);
        if (af.len != bf.len) return false;
        for (af) |f| {
            if (!@hasField(B, f.name)) return false;
            if (@FieldType(B, f.name) != f.type) return false;
        }
        return true;
    }
}

/// Both-directions capture-set equality between the path and Ctx.captures.
fn checkCaptureSet(
    comptime parsed: Route.Parsed,
    comptime Captures: type,
    comptime where: []const u8,
) void {
    comptime {
        for (parsed.capture_names) |n| {
            if (!@hasField(Captures, n))
                @compileError(where ++ ": path capture '{" ++ n ++ "}' has no matching field in Ctx.captures");
        }
        for (std.meta.fields(Captures)) |f| {
            for (parsed.capture_names) |n| {
                if (std.mem.eql(u8, f.name, n)) break;
            } else @compileError(where ++ ": Ctx.captures field '" ++ f.name ++ "' matches no {capture} in the path");
        }
    }
}

pub const RequestReturnInfo = struct {
    /// The wire body type (B), or null for body-less requests.
    Body: ?type = null,
    returns_override: bool = false,
    /// `?...` return: null cancels the request silently.
    optional: bool = false,
    error_union: bool = false,
};

pub fn analyzeRequestReturn(comptime T: type, comptime where: []const u8) RequestReturnInfo {
    comptime {
        var info = RequestReturnInfo{};
        var t = T;
        if (@typeInfo(t) == .error_union) {
            info.error_union = true;
            t = @typeInfo(t).error_union.payload;
        }
        if (@typeInfo(t) == .optional) {
            info.optional = true;
            t = @typeInfo(t).optional.child;
        }
        if (t == void) return info;
        if (request_mod.isRequestOverride(t)) {
            info.returns_override = true;
            const B = t.Body;
            if (B != void) info.Body = B;
        } else {
            info.Body = t;
        }
        if (info.Body) |B| {
            switch (codec.classify(B)) {
                .one_of => @compileError(where ++ ": OneOf is a response-side construct; it cannot be a request body"),
                .codec => if (!codec.codecCanWrite(B))
                    @compileError(where ++ ": codec '" ++ @typeName(B) ++ "' implements no `write`; it cannot be a request body"),
                else => {},
            }
        }
        return info;
    }
}

const reserved_handler_names = [_]struct { []const u8, Match }{
    .{ "success", .{ .class = .success } },
    .{ "redirect", .{ .class = .redirect } },
    .{ "client_error", .{ .class = .client_error } },
    .{ "server_error", .{ .class = .server_error } },
    .{ "error", .err },
    .{ "any", .any },
    .{ "failed", .failed },
};

fn classifyHandlerName(comptime name: []const u8, comptime where: []const u8) Match {
    comptime {
        for (reserved_handler_names) |r| {
            if (std.mem.eql(u8, name, r[0])) return r[1];
        }
        if (std.meta.stringToEnum(std.http.Status, name)) |status| {
            return .{ .direct = status };
        }
        @compileError(where ++ ": '" ++ name ++
            "' is neither a std.http.Status tag (ok, created, not_found, ...) nor a reserved handler name " ++
            "(success, redirect, client_error, server_error, error, any, failed)");
    }
}

/// Everything the engine needs to know about one handler, comptime.
pub const HandlerShape = struct {
    name: []const u8,
    match: Match,
    /// Declared ctx fields (absent fields are simply not built).
    has_ctx: bool,
    Body: ?type = null,
    has_status: bool = false,
    has_headers: bool = false,
    has_captures: bool = false,
    has_query: bool = false,
    /// The handler's *declared* captures/query types (structurally equal to
    /// the route Ctx's, possibly nominally distinct — the engine converts
    /// field-by-field when building the handler ctx).
    CapturesT: ?type = null,
    QueryT: ?type = null,
    /// `failed` only.
    has_err: bool = false,
    has_attempts: bool = false,
    /// Handler return type with any error union peeled (ResultOf payload).
    Payload: type,
};

fn shapeOf(
    comptime Op: type,
    comptime name: []const u8,
    comptime match: Match,
    comptime Captures: type,
    comptime Query: type,
    comptime where: []const u8,
) HandlerShape {
    comptime {
        const f = @field(Op, name);
        const params = @typeInfo(@TypeOf(f)).@"fn".params;
        const has_ctx = params.len > 0 and isCtxStruct(params[0].type.?);
        var shape = HandlerShape{
            .name = name,
            .match = match,
            .has_ctx = has_ctx,
            .Payload = Peel(klib.meta.Return(f)),
        };
        if (!has_ctx) return shape;

        const Ctx = params[0].type.?;
        const w = where ++ ": handler '" ++ name ++ "'";
        if (match == .failed) {
            checkAllowedFields(Ctx, &.{ "err", "attempts" }, w);
            if (@hasField(Ctx, "err")) {
                shape.has_err = true;
                if (@FieldType(Ctx, "err") != anyerror)
                    @compileError(w ++ ": ctx.err must be anyerror");
            }
            if (@hasField(Ctx, "attempts")) {
                shape.has_attempts = true;
                if (@FieldType(Ctx, "attempts") != u32)
                    @compileError(w ++ ": ctx.attempts must be u32");
            }
            return shape;
        }

        checkAllowedFields(Ctx, &.{ "body", "status", "headers", "captures", "query" }, w);
        if (@hasField(Ctx, "body")) {
            const B = @FieldType(Ctx, "body");
            if (codec.classify(B) == .codec and !codec.codecCanRead(B))
                @compileError(w ++ ": codec '" ++ @typeName(B) ++ "' implements no `read`; it cannot be a response body");
            shape.Body = B;
        }
        if (@hasField(Ctx, "status")) {
            shape.has_status = true;
            if (@FieldType(Ctx, "status") != std.http.Status)
                @compileError(w ++ ": ctx.status must be std.http.Status");
        }
        if (@hasField(Ctx, "headers")) {
            shape.has_headers = true;
            if (@FieldType(Ctx, "headers") != codec.HeaderView)
                @compileError(w ++ ": ctx.headers must be client.HeaderView");
        }
        if (@hasField(Ctx, "captures")) {
            shape.has_captures = true;
            shape.CapturesT = @FieldType(Ctx, "captures");
            if (!sameShape(@FieldType(Ctx, "captures"), Captures))
                @compileError(w ++ ": ctx.captures shape differs from the route Ctx's captures struct");
        }
        if (@hasField(Ctx, "query")) {
            shape.has_query = true;
            shape.QueryT = @FieldType(Ctx, "query");
            if (!sameShape(@FieldType(Ctx, "query"), Query))
                @compileError(w ++ ": ctx.query shape differs from the route Ctx's query struct");
        }
        return shape;
    }
}

/// The `ResultOf` union for sync invoke: one member per response handler
/// (transport failures run `failed` and surface as invoke's error return, so
/// `failed` is excluded), payload = the handler's peeled return type.
fn ResultUnion(comptime shapes: []const HandlerShape) type {
    comptime {
        var count: usize = 0;
        for (shapes) |s| {
            if (s.match != .failed) count += 1;
        }
        var enum_fields: [count]std.builtin.Type.EnumField = undefined;
        var union_fields: [count]std.builtin.Type.UnionField = undefined;
        var i: usize = 0;
        for (shapes) |s| {
            if (s.match == .failed) continue;
            enum_fields[i] = .{ .name = s.name ++ "\x00", .value = i };
            union_fields[i] = .{
                .name = s.name ++ "\x00",
                .type = s.Payload,
                .alignment = @alignOf(s.Payload),
            };
            i += 1;
        }
        const Tag = @Type(.{ .@"enum" = .{
            .tag_type = std.math.IntFittingRange(0, if (count == 0) 0 else count - 1),
            .fields = &enum_fields,
            .decls = &.{},
            .is_exhaustive = true,
        } });
        return @Type(.{ .@"union" = .{
            .layout = .auto,
            .tag_type = Tag,
            .fields = &union_fields,
            .decls = &.{},
        } });
    }
}

// ---------------------------------------------------------------------------
// RouteBase
// ---------------------------------------------------------------------------

pub const CapabilityType = enum { name, method, path };

pub const Capability = union(CapabilityType) {
    name: []const u8,
    method: std.http.Method,
    path: []const Route.Segment,
};

fn modParsed(comptime parsed: Route.Parsed, comptime capability: Capability) Route.Parsed {
    comptime {
        var next = parsed;
        switch (capability) {
            .name => |n| next.id = n,
            .method => |m| next.method = m,
            .path => |segments| {
                next.segments = segments;
                var captures: []const []const u8 = &.{};
                var params: []const []const u8 = &.{};
                for (segments) |s| switch (s) {
                    .capture => |c| captures = captures ++ .{c},
                    .parameter, .spread => |p| params = params ++ .{p},
                    .static => {},
                };
                next.capture_names = captures;
                next.param_specs = params;
            },
        }
        return next;
    }
}

pub fn RouteBase(
    comptime HandlerFac: anytype,
    comptime parsed: Route.Parsed,
    comptime md: anytype,
) type {
    return struct {
        // FIXME: This is very gross but it gives us the flexibility we need.
        pub const Handler = HandlerFac(@This());
        pub const id = parsed.id;
        pub const inner = parsed;
        pub const method = parsed.method;

        pub const CallContext = Handler.CallContext;
        pub const Dependencies = Handler.Dependencies;
        pub const Result = Handler.Result;
        pub const call = Handler.call;
        pub const name = Handler.name;
        pub const form = Handler.form;
        pub const meta = Handler.meta;

        /// Provenance metadata: an anonymous tuple threaded through
        /// swap/wrap/mod; middleware appends via `wrapWith`.
        pub const metadata = md;

        pub fn getMeta(comptime T: type) ?T {
            inline for (md) |entry| {
                if (@TypeOf(entry) == T) return entry;
            }
            return null;
        }

        pub fn swap(comptime NextHandler: anytype) type {
            return RouteBase(NextHandler, parsed, md);
        }

        pub fn wrap(comptime NextHandlerFac: anytype) type {
            return RouteBase(NextHandlerFac(HandlerFac).make, parsed, md);
        }

        pub fn wrapWith(comptime NextHandlerFac: anytype, comptime meta_entry: anytype) type {
            return RouteBase(NextHandlerFac(HandlerFac).make, parsed, md ++ .{meta_entry});
        }

        pub fn withMeta(comptime new_md: anytype) type {
            return RouteBase(HandlerFac, parsed, new_md);
        }

        pub fn requires(comptime ct: anytype) void {
            if (comptime !core.meta.hasKey(CapabilityType, ct)) {
                @compileError(
                    "Required capability '" ++ @tagName(ct) ++ "' is not supported by egress HTTP routes.",
                );
            }
        }

        pub fn satisfies(comptime ct: anytype) bool {
            return core.meta.hasKey(CapabilityType, ct);
        }

        pub fn mod(comptime capability: Capability) type {
            return RouteBase(HandlerFac, modParsed(parsed, capability), md);
        }

        pub fn query(comptime ct: anytype) @FieldType(Capability, @tagName(ct)) {
            requires(ct);
            return switch (ct) {
                .name => parsed.id,
                .method => parsed.method,
                .path => parsed.segments,
                else => unreachable,
            };
        }
    };
}

// ---------------------------------------------------------------------------
// Simple declaration routes
// ---------------------------------------------------------------------------

pub fn SimpleRoute(
    comptime parsed: Route.Parsed,
    comptime Schema: type,
    comptime Context: type,
) type {
    comptime {
        const where = "egress route '" ++ parsed.raw ++ "'";
        if (parsed.capture_names.len > 0)
            @compileError(where ++ ": {capture} segments are only legal in operation (struct) routes — only those can type them");
        if (codec.classify(Schema) == .stream)
            @compileError(where ++ ": streaming types are not allowed in simple declaration routes; there is no handler to consume the stream — use an operation route");
        if (codec.classify(Schema) == .codec and !codec.codecCanRead(Schema))
            @compileError(where ++ ": codec '" ++ @typeName(Schema) ++ "' implements no `read`; it cannot be a response schema");
        validateParams(parsed, Context);
    }

    const route_meta = Meta{
        .raw = parsed.raw,
        .name = parsed.id,
        .method = parsed.method,
        .path = rebuildPath(parsed.segments),
        .provide = parsed.provide,
        .norecord = parsed.norecord,
        .PayloadOut = null,
        .Captures = null,
        .Query = null,
        .responses = &.{.{ .match = .{ .class = .success }, .PayloadIn = Schema }},
    };

    // Everything the engine needs, bundled by THIS factory (not read back
    // through `Base.Handler`, which is the outermost wrapper): the wrap
    // contract stays small and middleware never re-exports engine internals.
    const M = struct {
        pub const form: Form = .simple;
        pub const Ctx = EmptyCtx;
        pub const Result = Schema;
        pub const ResponseSchema = Schema;
        pub const RContext = Context;
        pub const accept = codec.deriveAccept(&.{Schema});
        pub const shapes: []const HandlerShape = &.{};
    };

    const H = struct {
        pub fn make(comptime Base: type) type {
            return struct {
                pub const form: Form = .simple;
                pub const CallContext = M.Ctx;
                pub const Result = Schema;
                pub const meta = route_meta;
                pub const model = M;
                pub const Dependencies: []const type = if (parsed.provide)
                    &.{ core.mem.ScopedAllocator, kwcache.Cache(provide.Provided(Schema)), *core.mem.PoolAllocator }
                else
                    &.{core.mem.ScopedAllocator};

                pub fn name(inj: *dep.DepCtx) ![]const u8 {
                    const allocator = (try inj.require(core.mem.TaggedAllocator)).allocator();
                    return std.fmt.allocPrint(allocator, "http_client: {s}", .{parsed.id});
                }

                pub fn call(inj: *dep.DepCtx, bound: Bound(CallContext)) anyerror!Result {
                    return engine.perform(Base, M, inj, bound);
                }
            };
        }
    };

    return RouteBase(H.make, parsed, .{});
}

// ---------------------------------------------------------------------------
// Operation routes
// ---------------------------------------------------------------------------

pub fn OperationRoute(
    comptime parsed: Route.Parsed,
    comptime Op: type,
    comptime Context: type,
) type {
    const where = "egress route '" ++ parsed.raw ++ "'";

    comptime {
        if (parsed.provide)
            @compileError(where ++ ": PROVIDE is only legal on simple declaration routes (an operation route with captures has no single cacheable value; keyed caching is future work)");
        if (!@hasDecl(Op, "request"))
            @compileError(where ++ ": an operation route without `request` is a compile error — `request` is the type anchor; the simple declaration form exists precisely for the request-less case");
        if (@typeInfo(@TypeOf(Op.request)) != .@"fn")
            @compileError(where ++ ": `request` must be a function");
        validateParams(parsed, Context);
    }

    // -- request anchor ----------------------------------------------------
    const req_params = @typeInfo(@TypeOf(Op.request)).@"fn".params;
    const has_req_ctx = req_params.len > 0 and comptime isCtxStruct(req_params[0].type.?);
    const ReqCtx = if (has_req_ctx) req_params[0].type.? else EmptyCtx;

    comptime {
        checkAllowedFields(ReqCtx, &.{ "captures", "query", "body" }, where ++ ": request context");
        if (@hasField(ReqCtx, "captures")) {
            if (@typeInfo(@FieldType(ReqCtx, "captures")) != .@"struct")
                @compileError(where ++ ": Ctx.captures must be a struct");
        } else if (parsed.capture_names.len > 0) {
            @compileError(where ++ ": the path has {captures} but the request context declares no `captures` field");
        }
        if (@hasField(ReqCtx, "query")) {
            if (@typeInfo(@FieldType(ReqCtx, "query")) != .@"struct")
                @compileError(where ++ ": Ctx.query must be a struct");
        }
        checkCaptureSet(parsed, request_mod.CapturesOf(ReqCtx), where);
    }

    const Captures = request_mod.CapturesOf(ReqCtx);
    const Query = request_mod.QueryOf(ReqCtx);
    const req_info = comptime analyzeRequestReturn(klib.meta.Return(Op.request), where ++ ": request");

    // -- response handlers -------------------------------------------------
    const handler_shapes: []const HandlerShape = comptime blk: {
        @setEvalBranchQuota(std.meta.declarations(Op).len * 400 + 4000);
        var shapes: []const HandlerShape = &.{};
        for (std.meta.declarations(Op)) |d| {
            if (std.mem.eql(u8, d.name, "request")) continue;
            const decl = @field(Op, d.name);
            if (@typeInfo(@TypeOf(decl)) != .@"fn") continue; // Ctx and friends
            const match = classifyHandlerName(d.name, where);
            if (match == .direct) {
                for (shapes) |s| {
                    if (s.match == .direct and s.match.direct == match.direct)
                        @compileError(where ++ ": handlers '" ++ s.name ++ "' and '" ++ d.name ++
                            "' both claim status " ++ d.name);
                }
            }
            shapes = shapes ++ .{shapeOf(Op, d.name, match, Captures, Query, where)};
        }
        break :blk shapes;
    };

    // -- routing table -----------------------------------------------------
    const Table = struct {
        /// direct -> class -> err (4xx/5xx) -> any; first match wins.
        pub fn route(status: std.http.Status) ?usize {
            const s: u10 = @intFromEnum(status);
            inline for (handler_shapes, 0..) |h, i| {
                switch (h.match) {
                    .direct => |d| if (@intFromEnum(d) == s) return i,
                    else => {},
                }
            }
            const cls = classOfStatus(s);
            inline for (handler_shapes, 0..) |h, i| {
                switch (h.match) {
                    .class => |c| if (cls != null and c == cls.?) return i,
                    else => {},
                }
            }
            if (cls == .client_error or cls == .server_error) {
                inline for (handler_shapes, 0..) |h, i| {
                    if (h.match == .err) return i;
                }
            }
            inline for (handler_shapes, 0..) |h, i| {
                if (h.match == .any) return i;
            }
            return null;
        }

        pub fn failedIndex() ?usize {
            inline for (handler_shapes, 0..) |h, i| {
                if (h.match == .failed) return i;
            }
            return null;
        }
    };

    // Declaring a 3xx handler opts the route out of auto-following for the
    // statuses it covers.
    const claimed_redirects: []const u10 = comptime blk: {
        var claimed: []const u10 = &.{};
        for (handler_shapes) |h| {
            switch (h.match) {
                .direct => |d| {
                    const s: u10 = @intFromEnum(d);
                    if (classOfStatus(s) == .redirect) claimed = claimed ++ .{s};
                },
                else => {},
            }
        }
        break :blk claimed;
    };
    const redirect_class_claimed = comptime blk: {
        for (handler_shapes) |h| {
            if (h.match == .class and h.match.class == .redirect) break :blk true;
            if (h.match == .any) break :blk true;
        }
        break :blk false;
    };

    // -- meta / accept / deps ----------------------------------------------
    const route_meta = comptime blk: {
        var responses: []const ResponseMeta = &.{};
        for (handler_shapes) |h| {
            responses = responses ++ .{ResponseMeta{ .match = h.match, .PayloadIn = h.Body }};
        }
        break :blk Meta{
            .raw = parsed.raw,
            .name = parsed.id,
            .method = parsed.method,
            .path = rebuildPath(parsed.segments),
            .provide = false,
            .norecord = parsed.norecord,
            .PayloadOut = req_info.Body,
            .Captures = if (@hasField(ReqCtx, "captures")) Captures else null,
            .Query = if (@hasField(ReqCtx, "query")) Query else null,
            .responses = responses,
        };
    };

    const accept_header = comptime blk: {
        var body_types: []const type = &.{};
        for (handler_shapes) |h| {
            if (h.match == .failed) continue;
            if (h.Body) |B| body_types = body_types ++ .{B};
        }
        break :blk codec.deriveAccept(body_types);
    };

    const deps = comptime blk: {
        var d: []const type = &.{core.mem.ScopedAllocator};
        d = d ++ diDeps(Op.request, if (has_req_ctx) 1 else 0);
        for (handler_shapes) |h| {
            const f = @field(Op, h.name);
            d = d ++ diDeps(f, if (h.has_ctx) 1 else 0);
        }
        break :blk d;
    };

    // Everything the engine needs, bundled by THIS factory (not read back
    // through `Base.Handler`, which is the outermost wrapper): the wrap
    // contract stays small and middleware never re-exports engine internals.
    const M = struct {
        pub const form: Form = .operation;
        pub const Operation = Op;
        pub const Ctx = ReqCtx;
        pub const CapturesT = Captures;
        pub const QueryT = Query;
        pub const Result = ResultUnion(handler_shapes);
        pub const RContext = Context;
        pub const accept = accept_header;
        pub const shapes = handler_shapes;
        pub const table = Table;
        pub const request_info = req_info;
        pub const has_ctx_param = has_req_ctx;
        pub const claimed = claimed_redirects;
        pub const class_claimed = redirect_class_claimed;
    };

    const H = struct {
        pub fn make(comptime Base: type) type {
            return struct {
                pub const form: Form = .operation;
                pub const CallContext = M.Ctx;
                pub const Result = M.Result;
                pub const meta = route_meta;
                pub const model = M;
                pub const Dependencies = deps;

                pub fn name(inj: *dep.DepCtx) ![]const u8 {
                    const allocator = (try inj.require(core.mem.TaggedAllocator)).allocator();
                    return std.fmt.allocPrint(allocator, "http_client: {s}", .{parsed.id});
                }

                pub fn call(inj: *dep.DepCtx, bound: Bound(CallContext)) anyerror!Result {
                    return engine.perform(Base, M, inj, bound);
                }
            };
        }
    };

    return RouteBase(H.make, parsed, .{});
}
