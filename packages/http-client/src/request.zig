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

//! Request-side value types: headers, streamed bodies, and (in M4) the
//! per-request override object.

const std = @import("std");

/// A single request/response header.
pub const Header = struct {
    name: []const u8,
    value: []const u8,
    /// A secret value (a credential): a recording carries KWEV's fingerprint
    /// of it (kw-core `redact`: its length and BLAKE3 hash), never the
    /// value. It goes on the wire as is.
    secret: bool = false,
};

/// A streamed request body: the driver drains the reader onto the wire.
/// `*std.Io.Reader` as a body type is sugar for this with the defaults.
pub const StreamBody = struct {
    reader: *std.Io.Reader,
    content_type: []const u8 = "application/octet-stream",
    /// Known size -> Content-Length; null -> chunked transfer.
    content_length: ?u64 = null,
};

pub fn Override(comptime T: type) type {
    return union(enum) { passthrough, value: T };
}

/// The captures struct declared by an operation route's Ctx (empty when the
/// route has none).
pub fn CapturesOf(comptime Ctx: type) type {
    return if (@hasField(Ctx, "captures")) @FieldType(Ctx, "captures") else struct {};
}

/// The query struct declared by an operation route's Ctx (empty when the
/// route has none).
pub fn QueryOf(comptime Ctx: type) type {
    return if (@hasField(Ctx, "query")) @FieldType(Ctx, "query") else struct {};
}

/// The override object a `request` builder may return: the wire body plus
/// per-request adjustments. Overridden captures/query are what actually hit
/// the URL and what response handlers observe.
pub fn Request(comptime Ctx: type, comptime B: type) type {
    return struct {
        pub const __kw_request_override = {};
        pub const CtxT = Ctx;
        pub const Body = B;

        /// The wire body. `null` sends no body.
        body: ?B = null,
        /// Override the user-supplied captures/query; `.passthrough` keeps
        /// what the scheduler provided.
        captures: Override(CapturesOf(Ctx)) = .passthrough,
        query: Override(QueryOf(Ctx)) = .passthrough,
        /// Extra request headers, appended after driver defaults
        /// (last-wins on name collision). Mark credentials `.secret`.
        headers: []const Header = &.{},
        /// Per-request deadline; `null` uses the driver config.
        timeout_ms: ?u64 = null,
        /// Aim this one request at another origin (dynamic-target escape
        /// hatch). `null` uses the driver's configured base_uri.
        base_uri: ?[]const u8 = null,
    };
}

pub fn isRequestOverride(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "__kw_request_override");
}
