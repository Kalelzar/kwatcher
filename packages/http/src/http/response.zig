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
const http = @import("../http.zig");
const core = @import("kw-core");

/// An RFC 7807 problem-details payload describing an error response.
pub const ProblemDetails = struct {
    type: anyerror,
    /// A short, human-readable summary of the problem.
    title: []const u8,
    details: ?[]const u8 = null,
    instance: []const u8,
    additional_details: []const struct {
        type: anyerror,
        title: []const u8,
        details: ?[]const u8 = null,
    } = &.{},
};

pub fn ApiResult(
    comptime Result: type,
    comptime Error: type,
    comptime expected_statuses: anytype,
) type {
    const StatusEnum = Enumize(expected_statuses);
    const StatusUnion = Unionize(
        expected_statuses,
        StatusEnum,
        Result,
        Error,
    );

    return StatusUnion;
}

pub fn Json(
    comptime Result: type,
    comptime expected_statuses: anytype,
) type {
    const StatusEnum = Enumize(expected_statuses);
    return struct {
        const statuses = StatusEnum;
        pub const ContentType = "application/json";
        value: ApiResult(Result, ProblemDetails, expected_statuses),

        pub fn write(self: *const @This(), io: std.Io, writer: *std.Io.Writer, res: *http.Response) !void {
            _ = io;
            res.content_type = .JSON;
            res.status = @backingInt(std.meta.activeTag(self.value));
            // NOTE: We might want to set content_type to application/problem+json for 400+ codes
            switch (self.value) {
                inline else => |payload| {
                    if (@TypeOf(payload) != void) {
                        const fmt = std.json.fmt(payload, .{});
                        try fmt.format(writer);
                    }
                },
            }
        }

        pub fn Extend(new_statuses: anytype) type {
            const Eql = struct {
                pub fn eql(a: anytype, b: anytype) bool {
                    return toStatus(a) == toStatus(b);
                }
            };
            const stats = core.shared.SetUnionEql(
                @TypeOf(expected_statuses[0]),
                expected_statuses,
                new_statuses,
                Eql,
            );
            return Json(Result, stats);
        }
    };
}

/// A schema, as zpack for everybody who doesn't ask for JSON (`Accept`).
/// Errors are always JSON.
pub fn Payload(
    comptime Schema: type,
    comptime expected_statuses: anytype,
) type {
    if (!core.codec.zpackEncodable(Schema)) @compileError(@typeName(Schema) ++ " can't be packed. Payload() takes the version of a schema.");
    return struct {
        const statuses = Enumize(expected_statuses);
        /// For the docs.
        pub const AllowedTypes = enum { @"application/zpack", @"application/json" };
        value: ApiResult(Schema, ProblemDetails, expected_statuses),

        pub fn writeAs(self: *const @This(), encoding: core.schema.Encoding, res: *http.Response) !void {
            res.status = @backingInt(std.meta.activeTag(self.value));
            switch (self.value) {
                inline else => |payload| if (@TypeOf(payload) != void) {
                    const encoded = try core.codec.encodePayload(payload, res.arena, if (@TypeOf(payload) == Schema) encoding else .json);
                    res.header("Content-Type", encoded.content_type);
                    try res.writer().writeAll(encoded.body);
                },
            }
        }
    };
}

pub fn toStatus(status: anytype) std.http.Status {
    const S = @TypeOf(status);
    const res: std.http.Status = sw: switch (S) {
        []const u8, []u8 => std.meta.stringToEnum(std.http.Status, status) orelse blk: {
            const int = std.fmt.parseInt(u10, status, 10) catch {
                @compileError("Expected status to be either the canonical name or a status code.");
            };
            const numerically: std.http.Status = @fromBackingInt(@intCast(int));
            break :blk numerically;
        },
        usize, u64, u32, u16, isize, i64, i32, i16, u10, comptime_int => @fromBackingInt(@intCast(status)),
        @EnumLiteral() => @field(std.http.Status, @tagName(status)),
        else => {
            const ti = @typeInfo(S);
            typedef: switch (ti) {
                .array => |a| {
                    if (a.child == u8) {
                        continue :sw []const u8;
                    }
                },
                .pointer => |p| {
                    const ti2 = @typeInfo(p.child);

                    switch (ti2) {
                        .array => {
                            continue :typedef ti2;
                        },
                        else => @compileError("Unsupported pointer status type: " ++ @typeName(S)),
                    }
                },
                else => @compileError("Unsupported status type: " ++ @typeName(S)),
            }
        },
    };
    return res;
}

pub fn Enumize(comptime statuses: anytype) type {
    @setEvalBranchQuota(20000);
    comptime {
        var names: [statuses.len][:0]const u8 = undefined;
        var values: [statuses.len]u10 = undefined;
        for (statuses, 0..) |status, i| {
            const stringly = toStatus(status);
            names[i] = @tagName(stringly);
            values[i] = @backingInt(stringly);
        }

        const field_names = names;
        const field_values = values;
        return @Enum(u10, .exhaustive, &field_names, &field_values);
    }
}

pub fn Unionize(
    comptime statuses: anytype,
    comptime Tag: type,
    comptime Result: type,
    comptime Error: type,
) type {
    @setEvalBranchQuota(5000);
    var names: [statuses.len][:0]const u8 = undefined;
    var types: [statuses.len]type = undefined;
    for (statuses, 0..) |status, i| {
        const stringly = toStatus(status);

        // God only knows if this is correct
        const T = switch (@backingInt(stringly)) {
            100...203, 205...299 => Result,
            204 => void,
            300...399 => void,
            400...599 => Error,
            else => void,
        };

        names[i] = @tagName(stringly);
        types[i] = T;
    }

    const field_names = names;
    const field_types = types;
    const attrs: [field_names.len]std.lang.Type.Union.FieldAttributes = @splat(.{});
    return @Union(.auto, Tag, &field_names, &field_types, &attrs);
}

pub fn Request(comptime Body: ?type) type {
    return FullRequest(Body, null);
}

/// A request context with typed path captures: `Captured(Body, struct { id: []const u8 })`
/// for a route like `GET /things/{id}`. The capture struct's fields are
/// filled by the driver from the route template, in order.
pub fn Captured(comptime Body: ?type, comptime Captures: type) type {
    return RequestWith(Body, null, Captures);
}

/// A result type that can return a file from disk.
/// @see InternalFile for files embedded in the executable.
pub fn File(
    comptime _ContentType: []const u8,
) type {
    return struct {
        pub const ContentType = _ContentType;
        value: std.fs.File,

        pub fn write(self: *const @This(), io: std.Io, writer: *std.Io.Writer, res: *http.Response) !void {
            _ = io;
            _ = writer;
            defer self.value.close();
            res.header("Content-Type", ContentType);

            var buffer: [1024]u8 = undefined;

            const file_size = (try self.value.stat()).size;
            var temp: [64]u8 = undefined;
            res.header("Content-Length", try std.fmt.bufPrint(&temp, "{d}", .{file_size}));

            var reader = self.value.readerStreaming(&.{});
            try res.writeHeader();

            res.written = true;

            var streamWriter = res.conn.stream.writer(&buffer);
            const wi = &streamWriter.interface;

            var switched_to_blocking = false;
            defer if (switched_to_blocking) res.conn.nonblockingMode() catch {};

            while (true) {
                const n = wi.sendFile(&reader, .unlimited) catch |err| switch (err) {
                    error.EndOfStream => break,
                    else => return err,
                };
                if (n != 0) continue;

                // No progress: either a stashed error or a benign mode-switch retry.
                const se = streamWriter.file_writer.sendfile_err orelse continue;
                streamWriter.file_writer.sendfile_err = null;
                if (se != error.WouldBlock) return se;
                if (!switched_to_blocking) {
                    try res.conn.blockingMode();
                    switched_to_blocking = true;
                }
            }

            try wi.flush();
        }
    };
}

/// A strong ETag (quoted hash) for `bytes`, computable at comptime — so an `@embedFile`'d
/// asset gets a stable validator baked into the binary with no runtime hashing.
pub fn etag(comptime bytes: []const u8) []const u8 {
    @setEvalBranchQuota(bytes.len * 4 + 4_000);
    return std.fmt.comptimePrint("\"{x}\"", .{std.hash.Wyhash.hash(0, bytes)});
}

/// The bare hex hash of `bytes`, for fingerprinting a URL (e.g. `…/{fp}/icon.svg`) so the
/// path itself versions the asset and `Cache-Control: immutable` becomes correct. Same hash
/// as `etag`, without the quotes a path segment can't carry.
pub fn fingerprint(comptime bytes: []const u8) []const u8 {
    @setEvalBranchQuota(bytes.len * 4 + 4_000);
    return std.fmt.comptimePrint("{x}", .{std.hash.Wyhash.hash(0, bytes)});
}

/// A result type that serves bytes embedded in the executable (e.g. via `@embedFile`),
/// as opposed to `File`, which `sendFile`s a handle from disk. Writes straight to the
/// response writer like `Json`/`Many` — no streaming dance, the bytes are already in memory.
///
/// Set `tag` to emit an `ETag` validator (a comptime `etag(...)` for embedded assets). The
/// caller owns `Cache-Control` (it knows whether the URL is fingerprinted/immutable), so this
/// type emits no freshness policy of its own.
pub fn InternalFile(
    comptime _ContentType: []const u8,
) type {
    return struct {
        pub const ContentType = _ContentType;
        value: []const u8,
        tag: ?[]const u8 = null,

        pub fn write(self: *const @This(), io: std.Io, writer: *std.Io.Writer, res: *http.Response) !void {
            _ = io;
            if (self.tag) |t| res.header("ETag", t);
            res.content_type = null;
            res.header("Content-Type", ContentType);
            try writer.writeAll(self.value);
        }
    };
}

/// Per-thread compressor storage for `Gzip`, re-initialized for every response.
/// The compressor (~230KiB) and its window (64KiB) are too large for the
/// worker stack, and allocating them per response maps and unmaps them every
/// time. Created on a thread's first gzip response and kept for the process
/// lifetime.
const GzipState = struct {
    window: [std.compress.flate.max_window_len]u8,
    compress: std.compress.flate.Compress,

    threadlocal var current: ?*GzipState = null;

    fn get() !*GzipState {
        if (current) |s| return s;
        const s = try std.heap.page_allocator.create(GzipState);
        current = s;
        return s;
    }
};

pub fn Gzip(
    comptime Inner: type,
) type {
    return struct {
        pub const ContentType = Inner.ContentType;
        value: @FieldType(Inner, "value"),

        pub fn write(self: *const @This(), io: std.Io, writer: *std.Io.Writer, res: *http.Response) !void {
            const state = try GzipState.get();
            const compressor = &state.compress;
            compressor.* = try std.compress.flate.Compress.init(writer, &state.window, .gzip, .default);
            const wi = &compressor.writer;

            const inner = Inner{
                .value = self.value,
            };

            try inner.write(io, wi, res);
            try compressor.finish();

            if (!res.written) {
                res.header("Content-Encoding", "gzip");
            }
        }
    };
}

/// Build an exhaustive enum whose fields are the `ContentType` of each formatter type, so
/// `Many` can tag which representation a response is rendered as. Generic — a formatter is any
/// type with a `pub const ContentType: []const u8` and a `write(self, writer, res)` (e.g. `Json`,
/// or the template formatter in `kw-http-template`).
pub fn ContentTypes(comptime Formatters: []const type) type {
    const Tag = core.meta.UIntShrink(Formatters.len);
    const names, const values = comptime blk: {
        var names: [Formatters.len][:0]const u8 = undefined;
        var values: [Formatters.len]Tag = undefined;
        for (Formatters, 0..) |F, i| {
            // TODO: Formally verify no duplicate content type?
            // This will error out anyway but might as well give a sane error maybe?
            names[i] = F.ContentType;
            values[i] = i;
        }
        const out_names = names;
        const out_values = values;
        break :blk .{ out_names, out_values };
    };

    return @Enum(Tag, .exhaustive, &names, &values);
}

/// A response value that can be rendered as one of several content types. `to` selects which
/// formatter `write` dispatches to (the caller — e.g. the template middleware — sets it from
/// content negotiation). Generic over the formatter set; carries no rendering logic of its own.
pub fn Many(comptime T: type, comptime Formatters: []const type) type {
    const CTs = ContentTypes(Formatters);

    return struct {
        value: T,
        to: CTs,

        pub const AllowedTypes = CTs;

        pub fn write(self: *const @This(), io: std.Io, writer: *std.Io.Writer, res: *http.Response) !void {
            switch (self.to) {
                inline else => |t| {
                    const i = comptime @backingInt(t);
                    const F = Formatters[i];
                    const f: F = .{
                        .value = self.value,
                    };
                    try f.write(io, writer, res);
                },
            }

            res.content_type = null;
            res.header("content-type", @tagName(self.to));
        }
    };
}

/// An HTML-only response marker: same status-union value shape as `Json` but with
/// `ContentType = "text/html"`. It has no `write` of its own — it's resolved/rendered by the
/// `kw-http-template` middleware, which reads `ContentType` to route it to the template path.
/// Kept here next to `Json` because it's a generic result-type builder with no zmpl dependency.
pub fn Html(comptime Result: type, comptime statuses: anytype) type {
    return struct {
        pub const ContentType = "text/html";
        value: ApiResult(Result, ProblemDetails, statuses),
    };
}

// Ref all decls
comptime {
    _ = ProblemDetails;

    _ = ApiResult(struct { x: u8 }, ProblemDetails, .{ .ok, .bad_request });

    const J = Json(struct { x: u8 }, .{ .ok, .bad_request });
    _ = &J.write;
    _ = J.Extend(.{.created});

    _ = Enumize(.{ .ok, 404 });
    _ = Enumize(.{"accepted"});
    _ = Unionize(.{.ok}, Enumize(.{.ok}), struct {}, ProblemDetails);

    _ = Request(null);
    _ = Request(struct { name: []const u8 });
    _ = FullRequest(struct {}, struct { q: []const u8 });
    _ = Captured(null, struct { id: []const u8 });
    _ = RequestWith(struct {}, struct { q: []const u8 }, struct { id: u64 });

    const H = Html(struct { x: u8 }, .{ .ok, .bad_request });
    _ = @FieldType(H, "value");
    _ = H.ContentType;

    _ = &InternalFile("image/svg+xml").write;

    // Mirror real usage: `Many`'s `T` is the status union (a formatter's `value` field), and each
    // formatter must have a `write`. Reuse `J` (a `Json`) above as that formatter (the template
    // formatter qualifies too, but it lives in kw-http-template). One formatter exercises it.
    const M = Many(@FieldType(J, "value"), &.{J});
    _ = &M.write;
    _ = M.AllowedTypes;
}

pub fn FullRequest(comptime Body: ?type, comptime Query: ?type) type {
    return RequestWith(Body, Query, null);
}

/// The general request context: `request`, `response`, plus `body`, `query`
/// and `captures` fields for whichever of the three types are given.
pub fn RequestWith(comptime Body: ?type, comptime Query: ?type, comptime Captures: ?type) type {
    comptime var names: []const [:0]const u8 = &.{ "request", "response" };
    comptime var types: []const type = &.{ *http.Request, *http.Response };
    if (Body) |B| {
        names = names ++ .{"body"};
        types = types ++ .{B};
    }
    if (Query) |Q| {
        names = names ++ .{"query"};
        types = types ++ .{Q};
    }
    if (Captures) |C| {
        names = names ++ .{"captures"};
        types = types ++ .{C};
    }

    const field_names = names;
    const field_types = types;
    const attrs: [field_names.len]std.lang.Type.Struct.FieldAttributes = @splat(.{});
    return @Struct(.auto, null, field_names, field_types, &attrs);
}
