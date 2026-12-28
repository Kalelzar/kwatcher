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

//! The driver-level error surface for the async path. Sync `invoke` never
//! comes through here — its failures propagate to the caller.
//!
//! The contract (duck-typed, checked at the builder):
//!
//! ```zig
//! pub fn onError(route_id: []const u8, phase: Phase, err: anyerror, inj: *dep.DepCtx) void;
//! ```

const std = @import("std");
const dep = @import("kw-core").deps;

const log = std.log.scoped(.http_client);

/// Where in the request lifecycle the failure happened.
pub const Phase = enum {
    /// The driver-owned request queue was full; the dispatch was dropped.
    queue_full,
    /// The route's `request` builder (or body encoding / URL assembly) failed.
    build,
    /// Connect/TLS/timeout/redirect-limit — no HTTP status exists. Only
    /// reaches the handler when the route declares no `failed` handler.
    transport,
    /// A response arrived but its body would not decode as declared.
    decode,
    /// The matched response handler itself returned an error.
    handler,
    /// A non-2xx response no handler matched.
    unrouted,
};

/// Map an engine error to its lifecycle phase; null means a signalling
/// error the async dispatcher must swallow silently (cancelled request,
/// transport failure already consumed by the route's own `failed` handler,
/// unrouted 2xx). The mapping is by error name and necessarily heuristic at
/// the decode/handler boundary: a handler returning e.g. `error.Overflow`
/// itself will be reported as `.decode`.
pub fn phaseOf(e: anyerror) ?Phase {
    return switch (e) {
        error.RequestCancelled,
        error.HandledTransportFailure,
        error.UnroutedSuccess,
        => null,

        error.UnexpectedStatus => .unrouted,

        error.InvalidUrl,
        error.TooManyRedirects,
        error.CrossOriginRedirect,
        error.RedirectMissingLocation,
        error.RedirectInvalidLocation,
        error.BodyNotAllowedForMethod,
        error.StreamBodyFailed,
        error.TransportUnavailable,
        error.ConnectionRefused,
        error.ConnectionResetByPeer,
        error.ConnectionTimedOut,
        error.NetworkUnreachable,
        error.TemporaryNameServerFailure,
        error.NameServerFailure,
        error.UnknownHostName,
        error.HostLacksNetworkAddresses,
        error.TlsInitializationFailed,
        error.UnexpectedConnectFailure,
        error.ReadFailed,
        error.WriteFailed,
        error.EndOfStream,
        error.HttpHeadersInvalid,
        error.HttpHeadersOversize,
        error.HttpContentEncodingUnsupported,
        => .transport,

        error.UnexpectedContentType,
        error.UnexpectedToken,
        error.InvalidCharacter,
        error.UnexpectedEndOfInput,
        error.UnknownField,
        error.MissingField,
        error.DuplicateField,
        error.Overflow,
        error.InvalidNumber,
        error.InvalidEnumTag,
        error.LengthMismatch,
        error.SyntaxError,
        => .decode,

        else => .handler,
    };
}

pub const DefaultErrorHandler = struct {
    pub fn onError(route_id: []const u8, phase: Phase, err: anyerror, inj: *dep.DepCtx) void {
        _ = inj;
        log.err("egress '{s}' failed during {t}: {t}", .{ route_id, phase, err });
    }
};
