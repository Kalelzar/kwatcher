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

//! The transport interface: a ptr+vtable dependency (the AMQP `Client`
//! pattern) so tests and recordings can swap the wire out from under the
//! routes. The real implementation (`StdTransport`, one shared
//! `std.http.Client` per driver with its keep-alive pool) lives in
//! `std_transport.zig`.

const std = @import("std");
const request = @import("request.zig");
const CorrelationID = @import("kw-core").correlation.CorrelationID;

pub const Header = request.Header;
pub const StreamBody = request.StreamBody;

/// Redirect handling for one request. The transport always receives raw 3xx
/// from the protocol layer and owns the follow loop; statuses claimed by the
/// route's declared 3xx handlers are returned raw instead of followed.
pub const RedirectPolicy = struct {
    max: u8,
    /// Follow redirects that leave the request's origin?
    cross_origin: bool,
    /// Direct 3xx statuses claimed by handlers (returned raw, never followed).
    claimed: []const u10 = &.{},
    /// A `redirect` class handler claims all of 3xx.
    class_claimed: bool = false,

    pub fn claims(self: RedirectPolicy, status: u10) bool {
        if (self.class_claimed) return true;
        for (self.claimed) |c| if (c == status) return true;
        return false;
    }
};

/// The request body as the transport sees it. Buffered bodies are
/// pre-encoded into the scope arena (Content-Length known up front);
/// streams are drained onto the wire (chunked when the length is unknown).
pub const BodyPlan = union(enum) {
    none,
    buffered: struct {
        content_type: []const u8,
        /// Mutable: `std.http.Client.Request.sendBodyComplete` uses the body
        /// slice as its write buffer. Always arena-encoded, so this is fine.
        bytes: []u8,
    },
    stream: StreamBody,
};

/// Everything the transport needs to perform one exchange.
pub const Wire = struct {
    method: std.http.Method,
    url: []const u8,
    /// Fully assembled: driver defaults, correlation, Accept, overrides.
    headers: []const Header,
    body: BodyPlan,
    timeout_ms: u64,
    redirects: RedirectPolicy,
    /// For transports that record or relay the call (the real one ignores
    /// these): the route's name, the correlation id of the event behind the
    /// call (the one `x-correlation-id` carries), and whether the route
    /// opted out of recording (`norecord`, `!` after the verb).
    route: []const u8 = "",
    correlation: CorrelationID = .unset,
    norecord: bool = false,
};

/// One response, live until `release()`. `headers` are copied into the
/// allocator given to `open` (they must survive the connection returning to
/// the keep-alive pool); the reader streams the body and is valid exactly
/// until `release()`.
pub const Exchange = struct {
    status: std.http.Status,
    headers: []const Header,
    reader: *std.Io.Reader,
    ctx: *anyopaque,
    release_fn: *const fn (ctx: *anyopaque) void,

    pub fn contentType(self: *const Exchange) ?[]const u8 {
        for (self.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "content-type")) return h.value;
        }
        return null;
    }

    /// Drains any unread remainder so the connection can return to the pool
    /// (or tears it down), then invalidates `reader`.
    pub fn release(self: *const Exchange) void {
        self.release_fn(self.ctx);
    }
};

/// What a mount's transport is built from, besides its config: the mount's
/// driver key and the process environment. The real transport needs
/// neither; the KWSPEC test client (`test_transport.zig`) finds its fds in
/// the environment under the key.
pub const Mount = struct {
    /// The driver key (DI category) of the mount, e.g. `github`.
    key: []const u8,
    environ: *const std.process.Environ.Map,
};

/// A mount's base transport, constructed and owned: the same type whichever
/// transport it is, so the code that holds one can't tell the test client
/// from the real transport (`default.zig`, "The test-client build").
pub const Owned = struct {
    transport: Transport,
    /// Frees what `transport.ptr` points to, with the allocator it was
    /// constructed with.
    destroy: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator) void,
    allocator: std.mem.Allocator,

    pub fn deinit(self: Owned) void {
        self.destroy(self.transport.ptr, self.allocator);
    }
};

/// How a mount constructs its base transport: `std_transport.zig` and
/// `test_transport.zig` each have one (`forMount`); `base_transport.zig`
/// picks this build's.
pub const ForMount = fn (io: std.Io, allocator: std.mem.Allocator, conf: *const @import("config.zig").Config, mount: Mount) anyerror!Owned;

pub const Transport = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Performs the exchange (including any redirect following the
        /// policy allows). `allocator` is the caller's scope arena: response
        /// headers land there, and any transport-internal per-exchange state
        /// may too (it dies with the scope, after `release`).
        open: *const fn (ptr: *anyopaque, wire: Wire, allocator: std.mem.Allocator) anyerror!Exchange,
    };

    pub fn open(self: Transport, wire: Wire, allocator: std.mem.Allocator) anyerror!Exchange {
        return self.vtable.open(self.ptr, wire, allocator);
    }
};
