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

const Header = @import("request.zig").Header;

pub const Config = struct {
    /// scheme://host[:port][/prefix] — route paths append to the prefix.
    base_uri: []const u8,
    /// Default per-request deadline.
    timeout_ms: u64 = 30_000,
    /// Keep-alive pool: connections persist across requests so steady
    /// traffic does not pay TCP/TLS setup per call.
    keepalive: struct {
        max_connections: u16 = 4,
        /// Best-effort: the std connection pool caps count, it does not age
        /// connections; idle aging is not implemented in v0.
        idle_timeout_ms: u64 = 60_000,
    } = .{},
    redirects: struct {
        max: u8 = 10,
        /// Follow redirects that leave the configured origin?
        cross_origin: bool = false,
    } = .{},
    /// Headers attached to every request (auth belongs in middleware or
    /// `request` overrides, not here, unless it truly is static; mark it
    /// `secret` so recordings carry its fingerprint, not the value).
    default_headers: []const Header = &.{},
    /// Stamp outgoing requests with the current correlation id
    /// (`x-correlation-id`, hex-64 wire form).
    propagate_correlation: bool = true,
    /// TLS trust pinning. When any path is set the driver trusts exactly the
    /// pinned certificates and never scans the system store. A self-signed
    /// upstream is handled by pinning its certificate (it verifies against
    /// itself as a bundle root). Empty (default) keeps std behavior: the
    /// system store is scanned on first HTTPS use.
    tls: struct {
        ca_bundle_paths: []const []const u8 = &.{},
        ca_bundle_dirs: []const []const u8 = &.{},
    } = .{},
    /// Capacity of the driver-owned request queue feeding the request pool.
    queue_size: u32 = 256,
    /// Record this mount's outbound calls as KWRC v4 (kw-core
    /// `src/utils/KWRC.md`, driver `http-client`): each start writes
    /// `<recording_dir>/<driver key>_<unix seconds>_<nonce>.kwrc`. Routes
    /// declared `norecord` (`!` after the verb) are never recorded; secret
    /// headers (`Header.secret`) are recorded as fingerprints. Off when null.
    recording_dir: ?[]const u8 = null,
};
