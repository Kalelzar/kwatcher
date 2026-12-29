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

//! The real transport: one shared `std.http.Client` per driver instance.
//! The client is documented threadsafe and its keep-alive `ConnectionPool`
//! is mutexed, so the request pool's workers and sync `invoke` all drive
//! requests through this one instance concurrently.
//!
//! Redirects are always received raw (`redirect_behavior = .unhandled`) and
//! followed here, so per-route claimed 3xx statuses can be delivered to
//! their handlers instead. Unlike std's internal follower, buffered request
//! bodies CAN be re-sent after a redirect (we hold the full bytes); streamed
//! bodies cannot (`error.UnrewindableBody`).
//!
//! Divergence from the surface doc: bodies on GET/HEAD/DELETE-style methods
//! (`method.requestHasBody() == false`) are rejected with
//! `error.BodyNotAllowedForMethod` — std.http asserts on them, so "your
//! feet" would be a crash, not a request.

const std = @import("std");
const builtin = @import("builtin");

const log = std.log.scoped(.http_client);

const transport_mod = @import("transport.zig");
const config_mod = @import("config.zig");

const Transport = transport_mod.Transport;
const Wire = transport_mod.Wire;
const Exchange = transport_mod.Exchange;
const Header = transport_mod.Header;

/// The transport of one mount, as `default.zig` constructs it
/// (`base_transport.zig`; the test client's `forMount` has the same type).
/// The real transport needs only the config.
pub fn forMount(io: std.Io, allocator: std.mem.Allocator, conf: *const config_mod.Config, mount: transport_mod.Mount) anyerror!transport_mod.Owned {
    _ = mount;
    const self = try allocator.create(StdTransport);
    errdefer allocator.destroy(self);
    self.* = try StdTransport.init(io, allocator, conf);
    return .{ .transport = self.transport(), .destroy = destroyOwned, .allocator = allocator };
}

fn destroyOwned(ptr: *anyopaque, allocator: std.mem.Allocator) void {
    const self: *StdTransport = @ptrCast(@alignCast(ptr));
    self.deinit();
    allocator.destroy(self);
}

pub const StdTransport = struct {
    io: std.Io,
    client: std.http.Client,
    /// Persistent allocator for per-exchange holders: they carry the
    /// transfer + decompression buffers (~72KiB), far too big for the pooled
    /// scope arenas the engine allocates from.
    allocator: std.mem.Allocator,
    /// Runs the dials: one task each that has a timeout, one for the name's
    /// lookup, and one per address. Not tasks of `io`: the app may limit
    /// those, and then servers that never answer would take them from other
    /// requests.
    dial_threads: std.Io.Threaded,

    /// `io` must be a `std.Io.Threaded`, or wrap one: it is also used from
    /// `dial_threads`, which can interrupt its calls to cancel a dial.
    pub fn init(io: std.Io, allocator: std.mem.Allocator, conf: *const config_mod.Config) !StdTransport {
        var self = StdTransport{
            .io = io,
            .client = .{ .allocator = allocator, .io = io },
            .allocator = allocator,
            .dial_threads = .init(allocator, .{ .async_limit = .unlimited }),
        };
        errdefer self.deinit();

        self.client.connection_pool.free_size = conf.keepalive.max_connections;

        // TLS pinning: trust exactly the configured certificates and never
        // scan the system store. Load failures surface here, at startup —
        // not per-request.
        const tls = conf.tls;
        if (tls.ca_bundle_paths.len > 0 or tls.ca_bundle_dirs.len > 0) {
            const now = std.Io.Clock.real.now(io);
            for (tls.ca_bundle_paths) |path| {
                try self.client.ca_bundle.addCertsFromFilePath(allocator, io, now, .cwd(), path);
            }
            for (tls.ca_bundle_dirs) |dir| {
                try self.client.ca_bundle.addCertsFromDirPath(allocator, io, .cwd(), dir);
            }
            // A set `now` tells the client the bundle is loaded: no system rescan.
            self.client.now = now;
        }

        return self;
    }

    pub fn deinit(self: *StdTransport) void {
        self.client.deinit();
        self.dial_threads.deinit();
    }

    pub fn transport(self: *StdTransport) Transport {
        return .{
            .ptr = self,
            .vtable = &.{ .open = openImpl },
        };
    }

    /// The Io of a dial: the app's, but its tasks run on `dial_threads`.
    ///
    /// std tries all addresses of a host at once with `Io.async`. Without a
    /// task to spare, Threaded runs such a call on the calling thread, so an
    /// Io as busy as an app's would try them one after another, and an
    /// address that doesn't answer would hold up a connection already made.
    fn dialIo(self: *StdTransport) std.Io {
        const own = self.dial_threads.io();
        // Only an Io with a Threaded behind it can start tasks with
        // Threaded's function; what else it replaces expects a Threaded too.
        if (self.io.vtable.async != own.vtable.async) return self.io;
        return .{ .userdata = own.userdata, .vtable = self.io.vtable };
    }

    /// Opens a connection to the first address of `host` that accepts one,
    /// and adds it to the client's pool as in use. Checks certificates
    /// against the current time.
    ///
    /// std checks them against `client.now`, which it sets once and reads
    /// without a lock on the way into the handshake. A lock around that read
    /// would be held for the whole handshake, so one server that never
    /// answers would block every new connection. Instead each handshake runs
    /// in a client of its own, with its own `now`. The CA bundle is a copy:
    /// on Windows std may replace, and free, the bundle during a handshake.
    ///
    /// Fails with `error.Timeout`, the connection closed, when connecting
    /// and the handshake take longer than `timeout_ms`; 0 waits forever.
    fn connect(self: *StdTransport, host: std.Io.net.HostName, port: u16, protocol: std.http.Client.Protocol, timeout_ms: u64) (std.http.Client.RequestError || std.Io.Timeout.Error || std.Io.ConcurrentError)!*std.http.Client.Connection {
        const client = &self.client;
        var dialer: std.http.Client = .{
            .allocator = client.allocator,
            .io = self.dialIo(),
            .ca_bundle = if (protocol == .tls) try self.copyCaBundle() else .empty,
            .now = std.Io.Clock.real.now(self.io),
            .ssl_key_log = client.ssl_key_log,
            // A connection's allocation is sized by its client's buffer
            // sizes, when it is freed too: both clients must agree.
            .tls_buffer_size = client.tls_buffer_size,
            .read_buffer_size = client.read_buffer_size,
            .write_buffer_size = client.write_buffer_size,
        };
        defer dialer.deinit();

        const conn = if (timeout_ms == 0)
            try dialer.connectTcp(host, port, protocol)
        else
            try self.dialWithin(&dialer, host, port, protocol, timeout_ms);
        dialer.connection_pool.used.remove(&conn.pool_node);
        conn.client = client;
        conn.stream_reader.io = client.io;
        conn.stream_writer.io = client.io;
        errdefer conn.destroy(self.io);
        try client.connection_pool.addUsed(self.io, conn);
        return conn;
    }

    /// `dialer.connectTcp` with a deadline. std connects and handshakes in
    /// one call and hands out the socket only afterwards, so the call runs
    /// on a thread of its own and is canceled at the deadline: that
    /// interrupts whatever it waits for, and it closes its socket.
    fn dialWithin(self: *StdTransport, dialer: *std.http.Client, host: std.Io.net.HostName, port: u16, protocol: std.http.Client.Protocol, timeout_ms: u64) (std.http.Client.ConnectTcpError || std.Io.Timeout.Error || std.Io.ConcurrentError)!*std.http.Client.Connection {
        const io = dialer.io;
        const deadline: std.Io.Clock.Timestamp = .fromNow(io, .{
            .raw = .fromMilliseconds(std.math.cast(i64, timeout_ms) orelse std.math.maxInt(i64)),
            .clock = .awake,
        });
        var done: std.Io.Event = .unset;
        var dialing = try self.dial_threads.io().concurrent(dial, .{ dialer, host, port, protocol, &done });
        // Zig 0.17.0 calls every early wake-up a timeout, and a cancelation is
        // one. Waiting again tells them apart.
        const waited = while (true) {
            done.waitTimeout(io, .{ .deadline = deadline }) catch |err| {
                if (err == error.Timeout and deadline.durationFromNow(io).raw.nanoseconds > 0) continue;
                break err;
            };
            break {};
        };
        // Once done, there is nothing left to cancel.
        const result = dialing.cancel(self.dial_threads.io());
        errdefer if (result) |conn| {
            dialer.connection_pool.used.remove(&conn.pool_node);
            conn.destroy(io);
        } else |_| {};
        try waited;
        // The wait also succeeds when the dial was done only after the deadline.
        if (deadline.durationFromNow(io).raw.nanoseconds <= 0) return error.Timeout;
        return result;
    }

    fn dial(dialer: *std.http.Client, host: std.Io.net.HostName, port: u16, protocol: std.http.Client.Protocol, done: *std.Io.Event) std.http.Client.ConnectTcpError!*std.http.Client.Connection {
        defer done.set(dialer.io);
        return dialer.connectTcp(host, port, protocol);
    }

    /// Without configured CA files, loads the system's certificates first,
    /// once: `client.now` is null until then, as it would be with std.
    fn copyCaBundle(self: *StdTransport) error{ OutOfMemory, Canceled, CertificateBundleLoadFailure }!std.crypto.Certificate.Bundle {
        const client = &self.client;
        const gpa = client.allocator;
        try client.ca_bundle_lock.lock(self.io);
        defer client.ca_bundle_lock.unlock(self.io);
        if (client.now == null) {
            const now = std.Io.Clock.real.now(self.io);
            client.ca_bundle.rescan(gpa, self.io, now) catch |err| switch (err) {
                error.Canceled => |e| return e,
                else => return error.CertificateBundleLoadFailure,
            };
            client.now = now;
        }

        var copy: std.crypto.Certificate.Bundle = .empty;
        errdefer copy.deinit(gpa);
        try copy.bytes.appendSlice(gpa, client.ca_bundle.bytes.items);
        try copy.map.ensureTotalCapacityContext(gpa, client.ca_bundle.map.count(), .{ .cb = &copy });
        var it = client.ca_bundle.map.iterator();
        while (it.next()) |entry| {
            copy.map.putAssumeCapacityNoClobberContext(entry.key_ptr.*, entry.value_ptr.*, .{ .cb = &copy });
        }
        return copy;
    }

    /// Everything one live exchange needs, in stable (arena) memory: the
    /// Response holds a pointer to the Request, so the Request must not move
    /// after `receiveHead`.
    const Holder = struct {
        req: std.http.Client.Request,
        response: std.http.Client.Response,
        decompress: std.http.Decompress,
        reader: *std.Io.Reader,
        gpa: std.mem.Allocator,
        transfer_buf: [8192]u8,
        decompress_buf: [std.compress.flate.max_window_len]u8,

        fn release(ctx: *anyopaque) void {
            const holder: *Holder = @ptrCast(@alignCast(ctx));
            // Drain the unread remainder so the protocol reader reaches its
            // terminal state and deinit can return the connection to the
            // keep-alive pool instead of closing it. A fully-read body has
            // already returned the protocol reader to `.ready` — draining
            // again would touch a dead state-union field.
            switch (holder.req.reader.state) {
                .ready => {},
                else => _ = holder.reader.discardRemaining() catch {},
            }
            holder.req.deinit();
            holder.gpa.destroy(holder);
        }
    };

    /// Best-effort socket deadline: std.http has no per-request timeout, so
    /// the read/write timeouts land on the socket. A timed-out syscall
    /// surfaces as a read/write failure (=> transport failure upstream).
    fn setSocketTimeouts(conn: *std.http.Client.Connection, timeout_ms: u64) void {
        if (builtin.os.tag == .windows) return; // timeval-based setsockopt is POSIX-only
        const stream = conn.stream_reader.stream;
        const tv = std.posix.timeval{
            .sec = @intCast(timeout_ms / std.time.ms_per_s),
            .usec = @intCast((timeout_ms % std.time.ms_per_s) * std.time.us_per_ms),
        };
        const bytes = std.mem.asBytes(&tv);
        std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, bytes) catch {};
        std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, bytes) catch {};
    }

    fn sameOrigin(a: std.Uri, b: std.Uri) bool {
        if (!std.ascii.eqlIgnoreCase(a.scheme, b.scheme)) return false;
        var abuf: [std.Io.net.HostName.max_len]u8 = undefined;
        var bbuf: [std.Io.net.HostName.max_len]u8 = undefined;
        const ahost = std.Io.net.HostName.fromUri(a, &abuf) catch return false;
        const bhost = std.Io.net.HostName.fromUri(b, &bbuf) catch return false;
        if (!std.ascii.eqlIgnoreCase(ahost.bytes, bhost.bytes)) return false;
        return a.port == b.port;
    }

    fn openImpl(ptr: *anyopaque, wire: Wire, allocator: std.mem.Allocator) anyerror!Exchange {
        const self: *StdTransport = @ptrCast(@alignCast(ptr));

        var uri = std.Uri.parse(wire.url) catch return error.InvalidUrl;
        var method = wire.method;
        var body = wire.body;
        var redirects_left: u16 = wire.redirects.max;

        // Split our headers into std's shape: Content-Type rides the
        // overridable standard slot; everything else is extra. Accept-
        // Encoding is pinned to what we can actually decompress (flate).
        const content_type: ?[]const u8 = switch (body) {
            .none => null,
            .buffered => |b| b.content_type,
            .stream => |s| s.content_type,
        };
        const extra = try allocator.alloc(std.http.Header, wire.headers.len);
        // std sends its own User-Agent unless told not to.
        var user_agent: std.http.Client.Request.Headers.Value = .default;
        for (wire.headers, 0..) |h, i| {
            extra[i] = .{ .name = h.name, .value = h.value };
            if (std.ascii.eqlIgnoreCase(h.name, "user-agent")) user_agent = .omit;
        }

        while (true) {
            // Acquire any pooled keep-alive connection ourselves (instead of
            // letting `request` do it) so a mid-exchange failure can be
            // classified: dying on a *reused* connection usually means the
            // server silently closed it while idle — retryable on a fresh
            // connection — whereas a fresh connection failing is a real error.
            const protocol = std.http.Client.Protocol.fromUri(uri) orelse
                return error.UnsupportedUriScheme;
            var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
            const conn_host = try std.Io.net.HostName.fromUri(uri, &host_buf);
            const conn_port: u16 = uri.port orelse switch (protocol) {
                .plain => 80,
                .tls => 443,
            };
            const pooled = try self.client.connection_pool.findConnection(self.io, .{
                .host = conn_host,
                .port = conn_port,
                .protocol = protocol,
            });

            const holder = try self.allocator.create(Holder);
            holder.gpa = self.allocator;
            errdefer self.allocator.destroy(holder);
            const connection = pooled orelse try self.connect(conn_host, conn_port, protocol, wire.timeout_ms);
            holder.req = self.client.request(method, uri, .{
                .redirect_behavior = .unhandled,
                .connection = connection,
                .headers = .{
                    .content_type = if (content_type != null and body != .none)
                        .{ .override = content_type.? }
                    else
                        .default,
                    .accept_encoding = .{ .override = "gzip, deflate" },
                    .user_agent = user_agent,
                },
                .extra_headers = extra,
            }) catch |err| {
                // `request` never took ownership; the acquired connection
                // would otherwise be stranded on the pool's used list.
                connection.closing = true;
                self.client.connection_pool.release(connection, self.io);
                return err;
            };
            var req_alive = true;
            errdefer if (req_alive) holder.req.deinit();

            // No zstd: our decompress window buffer is flate-sized.
            holder.req.accept_encoding[@backingInt(std.http.ContentEncoding.zstd)] = false;

            if (wire.timeout_ms > 0) {
                if (holder.req.connection) |conn| setSocketTimeouts(conn, wire.timeout_ms);
            }

            // The aux buffer is only touched by receiveHead's internal
            // redirect handling, which `.unhandled` never enters.
            var no_redirect_buf: [0]u8 = .{};

            const exchange_err: ?anyerror = exchange: {
                switch (body) {
                    .none => holder.req.sendBodiless() catch |e| break :exchange e,
                    .buffered => |b| {
                        if (!method.requestHasBody()) return error.BodyNotAllowedForMethod;
                        holder.req.sendBodyComplete(b.bytes) catch |e| break :exchange e;
                    },
                    .stream => |s| {
                        if (!method.requestHasBody()) return error.BodyNotAllowedForMethod;
                        holder.req.transfer_encoding = if (s.content_length) |len|
                            .{ .content_length = len }
                        else
                            .chunked;
                        var bw = holder.req.sendBody(&holder.transfer_buf) catch |e| break :exchange e;
                        _ = s.reader.streamRemaining(&bw.writer) catch break :exchange error.StreamBodyFailed;
                        bw.end() catch |e| break :exchange e;
                        holder.req.connection.?.flush() catch |e| break :exchange e;
                    },
                }
                holder.response = holder.req.receiveHead(&no_redirect_buf) catch |e| break :exchange e;
                break :exchange null;
            };
            if (exchange_err) |err| {
                // The connection died mid-exchange; its protocol state is
                // indeterminate. Request.deinit trusts reader.state, and a
                // pre-response failure leaves that at `.ready` — without this
                // mark the corpse would return to the pool and poison every
                // future request to this host:port.
                if (holder.req.connection) |conn| conn.closing = true;
                const stale_reuse = pooled != null and switch (err) {
                    error.WriteFailed,
                    error.ReadFailed,
                    error.HttpConnectionClosing,
                    error.HttpRequestTruncated,
                    => true,
                    else => false,
                };
                if (stale_reuse and body != .stream) {
                    // The server closed the idle connection under us. Drop it
                    // and go again: each pass consumes one pooled connection,
                    // so this bottoms out at a fresh connect. Streamed bodies
                    // can't re-send (their reader is drained) and surface the
                    // error instead.
                    holder.req.deinit();
                    self.allocator.destroy(holder);
                    continue;
                }
                return err;
            }
            const status = holder.response.head.status;

            if (status.class() == .redirect and !wire.redirects.claims(@backingInt(status))) {
                if (redirects_left == 0) return error.TooManyRedirects;
                redirects_left -= 1;

                const location = holder.response.head.location orelse
                    return error.RedirectMissingLocation;

                // Resolve relative to the current URI. resolveInPlace wants
                // the reference at the start of a scratch buffer it may also
                // use for merging paths.
                const aux = try allocator.alloc(u8, location.len + wire.url.len + 64);
                @memcpy(aux[0..location.len], location);
                // The location slice dies with the response buffers on
                // deinit; it has been copied into `aux` already.
                holder.req.deinit();
                req_alive = false;

                var aux_slice: []u8 = aux;
                const new_uri = uri.resolveInPlace(location.len, &aux_slice) catch {
                    return error.RedirectInvalidLocation;
                };

                if (!sameOrigin(uri, new_uri) and !wire.redirects.cross_origin) {
                    return error.CrossOriginRedirect;
                }

                // std's method-rewrite rules (Request.redirect): 303 always
                // becomes a body-less GET; 301/302 do only for POST.
                if (switch (status) {
                    .see_other => true,
                    .moved_permanently, .found => method == .POST,
                    else => false,
                }) {
                    method = .GET;
                    body = .none;
                } else if (body == .stream) {
                    // A drained reader has no rewind; buffered bodies are
                    // simply re-sent.
                    return error.UnrewindableBody;
                }

                uri = new_uri;
                self.allocator.destroy(holder);
                continue;
            }

            // Terminal response. Copy headers into the arena BEFORE touching
            // the body reader (reader() invalidates the head's strings).
            var count: usize = 0;
            var it = holder.response.head.iterateHeaders();
            while (it.next()) |_| count += 1;
            const headers = try allocator.alloc(Header, count);
            it = holder.response.head.iterateHeaders();
            var i: usize = 0;
            while (it.next()) |h| : (i += 1) {
                headers[i] = .{
                    .name = try allocator.dupe(u8, h.name),
                    .value = try allocator.dupe(u8, h.value),
                };
            }

            // These never have a body, whatever Content-Length says: there it
            // is the length a full response would have had. std only knows
            // this about HEAD, and only in `reader`.
            if (method == .HEAD or status.class() == .informational or status == .no_content or status == .not_modified) {
                holder.req.reader.state = .ready;
                holder.reader = .ending;
            } else {
                holder.reader = holder.response.readerDecompressing(
                    &holder.transfer_buf,
                    &holder.decompress,
                    &holder.decompress_buf,
                );
            }

            return .{
                .status = status,
                .headers = headers,
                .reader = holder.reader,
                .ctx = holder,
                .release_fn = Holder.release,
            };
        }
    }
};

// ---------------------------------------------------------------------------
// Tests — against an in-process std.http.Server on an ephemeral port, or for
// HTTPS (std's Server has no TLS) the server in tls_test_server.zig.
// ---------------------------------------------------------------------------

const t = std.testing;

const TestHandlerFn = *const fn (req: *std.http.Server.Request, port: u16) anyerror!void;

/// Serve exactly `total` requests across however many connections the
/// client opens, then exit.
fn serveN(listener: *std.Io.net.Server, total: usize, handler: TestHandlerFn, port: u16) void {
    var served: usize = 0;
    while (served < total) {
        const conn = listener.accept(t.io) catch return;
        defer conn.close(t.io);
        var recv_buf: [8192]u8 = undefined;
        var send_buf: [8192]u8 = undefined;
        var reader = conn.reader(t.io, &recv_buf);
        var writer = conn.writer(t.io, &send_buf);
        var server = std.http.Server.init(&reader.interface, &writer.interface);
        while (served < total) {
            var req = server.receiveHead() catch break;
            served += 1;
            handler(&req, port) catch return;
        }
    }
}

/// Serve exactly `total` requests, one per connection, closing each
/// connection right after its response WITHOUT a `connection: close` header —
/// the silent idle-close a reverse proxy's keepalive timeout produces. The
/// client pools such a connection believing it is still alive.
fn serveOnePerConn(listener: *std.Io.net.Server, total: usize, handler: TestHandlerFn, port: u16) void {
    var served: usize = 0;
    while (served < total) {
        const conn = listener.accept(t.io) catch return;
        defer conn.close(t.io);
        var recv_buf: [8192]u8 = undefined;
        var send_buf: [8192]u8 = undefined;
        var reader = conn.reader(t.io, &recv_buf);
        var writer = conn.writer(t.io, &send_buf);
        var server = std.http.Server.init(&reader.interface, &writer.interface);
        var req = server.receiveHead() catch continue;
        served += 1;
        handler(&req, port) catch return;
    }
}

const Upstream = struct {
    listener: std.Io.net.Server,
    thread: std.Thread,
    port: u16,

    fn start(total: usize, handler: TestHandlerFn) !*Upstream {
        const self = try t.allocator.create(Upstream);
        errdefer t.allocator.destroy(self);
        const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        self.listener = try addr.listen(t.io, .{ .reuse_address = true });
        self.port = self.listener.socket.address.getPort();
        self.thread = try std.Thread.spawn(.{}, serveN, .{ &self.listener, total, handler, self.port });
        return self;
    }

    fn startSilentClose(total: usize, handler: TestHandlerFn) !*Upstream {
        const self = try t.allocator.create(Upstream);
        errdefer t.allocator.destroy(self);
        const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        self.listener = try addr.listen(t.io, .{ .reuse_address = true });
        self.port = self.listener.socket.address.getPort();
        self.thread = try std.Thread.spawn(.{}, serveOnePerConn, .{ &self.listener, total, handler, self.port });
        return self;
    }

    fn stop(self: *Upstream) void {
        self.thread.join();
        self.listener.deinit(t.io);
        t.allocator.destroy(self);
    }

    fn url(self: *Upstream, allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
        return allocator.print("http://127.0.0.1:{d}{s}", .{ self.port, path });
    }
};

fn testWire(target: []const u8, body: transport_mod.BodyPlan, redirects: transport_mod.RedirectPolicy) Wire {
    return .{
        .method = .GET,
        .url = target,
        .headers = &.{},
        .body = body,
        .timeout_ms = 5_000,
        .redirects = redirects,
    };
}

fn readAllBody(ex: *const Exchange, allocator: std.mem.Allocator) ![]const u8 {
    return ex.reader.allocRemaining(allocator, .unlimited);
}

/// Answers the way a file server answers "only if changed": no body, but the
/// length and encoding of the one it did not send.
fn handleBodiless(req: *std.http.Server.Request, port: u16) anyerror!void {
    _ = port;
    const out = req.server.out;
    if (std.mem.eql(u8, req.head.target, "/full")) return req.respond("full", .{});
    try out.writeAll(if (std.mem.eql(u8, req.head.target, "/head"))
        "HTTP/1.1 200 OK\r\ncontent-length: 5000\r\n\r\n"
    else
        "HTTP/1.1 304 Not Modified\r\ncontent-length: 5000\r\ncontent-encoding: gzip\r\netag: \"x\"\r\n\r\n");
    try out.flush();
    req.server.reader.state = .ready;
}

test "a response without a body is complete at once, and its connection is reused" {
    var up = try Upstream.start(3, handleBodiless);
    defer up.stop();
    var st = try StdTransport.init(t.io, t.allocator, &.{ .base_uri = "unused" });
    defer st.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // One connection serves all three: a client that waited for the missing
    // body, or left the connection out of step, would not get to the last.
    for ([_][]const u8{ "/head", "/unchanged", "/full" }, [_]u16{ 200, 304, 200 }, [_][]const u8{ "", "", "full" }) |path, status, body| {
        var wire = testWire(try up.url(a, path), .none, .{ .max = 0, .cross_origin = false, .claimed = &.{304} });
        if (std.mem.eql(u8, path, "/head")) wire.method = .HEAD;
        var ex = try st.transport().open(wire, a);
        defer ex.release();
        try t.expectEqual(status, @backingInt(ex.status));
        try t.expectEqualStrings(body, try readAllBody(&ex, a));
    }
}

test "plain 200 with body and headers" {
    const H = struct {
        fn handle(req: *std.http.Server.Request, port: u16) anyerror!void {
            _ = port;
            try req.respond("{\"total\":1}", .{
                .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
            });
        }
    };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const up = try Upstream.start(1, H.handle);
    defer up.stop();

    var tp = try StdTransport.init(t.io, t.allocator, &.{ .base_uri = "unused" });
    defer tp.deinit();

    const target = try up.url(arena.allocator(), "/api/thing");
    const ex = try tp.transport().open(testWire(target, .none, .{ .max = 3, .cross_origin = false }), arena.allocator());
    try t.expectEqual(std.http.Status.ok, ex.status);
    try t.expectEqualStrings("application/json", ex.contentType().?);
    const body = try readAllBody(&ex, arena.allocator());
    try t.expectEqualStrings("{\"total\":1}", body);
    ex.release();
}

test "a caller's User-Agent replaces the default one" {
    const H = struct {
        fn handle(req: *std.http.Server.Request, port: u16) anyerror!void {
            _ = port;
            var count: usize = 0;
            var last: []const u8 = "";
            var it = req.iterateHeaders();
            while (it.next()) |h| {
                if (!std.ascii.eqlIgnoreCase(h.name, "user-agent")) continue;
                count += 1;
                last = h.value;
            }
            var buf: [64]u8 = undefined;
            try req.respond(try std.fmt.bufPrint(&buf, "{d} {s}", .{ count, last }), .{});
        }
    };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const up = try Upstream.start(2, H.handle);
    defer up.stop();

    var tp = try StdTransport.init(t.io, t.allocator, &.{ .base_uri = "unused" });
    defer tp.deinit();

    var wire = testWire(try up.url(arena.allocator(), "/"), .none, .{ .max = 0, .cross_origin = false });
    var got: [2][]const u8 = undefined;
    for ([_][]const Header{ &.{}, &.{.{ .name = "User-Agent", .value = "caller/1.0" }} }, &got) |headers, *answer| {
        wire.headers = headers;
        const ex = try tp.transport().open(wire, arena.allocator());
        defer ex.release();
        answer.* = try readAllBody(&ex, arena.allocator());
    }
    try t.expect(std.mem.startsWith(u8, got[0], "1 zig/"));
    try t.expectEqualStrings("1 caller/1.0", got[1]);
}

test "stale pooled connection is destroyed and retried, not re-pooled" {
    // Regression: a keep-alive connection the server silently closed while
    // idle used to fail the next request in ~µs AND return to the pool with
    // reader.state == .ready, permanently poisoning the host:port until
    // process restart. Every request after the first must transparently
    // retry on a fresh connection and succeed.
    const H = struct {
        fn handle(req: *std.http.Server.Request, port: u16) anyerror!void {
            _ = port;
            try req.respond("ok", .{});
        }
    };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const up = try Upstream.startSilentClose(3, H.handle);
    defer up.stop();

    var tp = try StdTransport.init(t.io, t.allocator, &.{ .base_uri = "unused" });
    defer tp.deinit();

    // On failure the serve thread would block in accept() and deadlock
    // up.stop(); feed it the requests the client never made.
    var completed = false;
    defer if (!completed) {
        for (0..3) |_| {
            const addr = std.Io.net.IpAddress.parse("127.0.0.1", up.port) catch break;
            const conn = addr.connect(t.io, .{ .mode = .stream }) catch break;
            var send_buf: [128]u8 = undefined;
            var w = conn.writer(t.io, &send_buf);
            w.interface.writeAll("GET / HTTP/1.1\r\nhost: x\r\n\r\n") catch {};
            w.interface.flush() catch {};
            // No read: a connect that lands after the serve thread exits is
            // never accepted, and reading it would block forever.
            conn.close(t.io);
        }
    };

    const target = try up.url(arena.allocator(), "/probe");
    const policy = transport_mod.RedirectPolicy{ .max = 3, .cross_origin = false };
    // Request 1: fresh connection; released back to the pool, then the
    // server closes it behind our back. Requests 2 and 3 each land on a
    // corpse first and must recover.
    for (0..3) |_| {
        const ex = try tp.transport().open(testWire(target, .none, policy), arena.allocator());
        try t.expectEqual(std.http.Status.ok, ex.status);
        const body = try readAllBody(&ex, arena.allocator());
        try t.expectEqualStrings("ok", body);
        ex.release();
    }
    completed = true;
}

test "unclaimed redirect is followed transparently" {
    const H = struct {
        fn handle(req: *std.http.Server.Request, port: u16) anyerror!void {
            _ = port;
            if (std.mem.eql(u8, req.head.target, "/start")) {
                try req.respond("", .{
                    .status = .found,
                    .extra_headers = &.{.{ .name = "location", .value = "/next" }},
                });
            } else {
                try t.expectEqualStrings("/next", req.head.target);
                try req.respond("arrived", .{});
            }
        }
    };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const up = try Upstream.start(2, H.handle);
    defer up.stop();

    var tp = try StdTransport.init(t.io, t.allocator, &.{ .base_uri = "unused" });
    defer tp.deinit();

    const target = try up.url(arena.allocator(), "/start");
    const ex = try tp.transport().open(testWire(target, .none, .{ .max = 3, .cross_origin = false }), arena.allocator());
    try t.expectEqual(std.http.Status.ok, ex.status);
    const body = try readAllBody(&ex, arena.allocator());
    try t.expectEqualStrings("arrived", body);
    ex.release();
}

test "claimed redirect is delivered raw" {
    const H = struct {
        fn handle(req: *std.http.Server.Request, port: u16) anyerror!void {
            _ = port;
            try req.respond("", .{
                .status = .found,
                .extra_headers = &.{.{ .name = "location", .value = "/elsewhere" }},
            });
        }
    };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const up = try Upstream.start(1, H.handle);
    defer up.stop();

    var tp = try StdTransport.init(t.io, t.allocator, &.{ .base_uri = "unused" });
    defer tp.deinit();

    const target = try up.url(arena.allocator(), "/start");
    const ex = try tp.transport().open(testWire(target, .none, .{
        .max = 3,
        .cross_origin = false,
        .claimed = &.{@backingInt(std.http.Status.found)},
    }), arena.allocator());
    try t.expectEqual(std.http.Status.found, ex.status);
    var view = false;
    for (ex.headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "location")) {
            try t.expectEqualStrings("/elsewhere", h.value);
            view = true;
        }
    }
    try t.expect(view);
    ex.release();
}

test "redirect limit surfaces as TooManyRedirects" {
    const H = struct {
        fn handle(req: *std.http.Server.Request, port: u16) anyerror!void {
            _ = port;
            try req.respond("", .{
                .status = .found,
                .extra_headers = &.{.{ .name = "location", .value = "/loop" }},
            });
        }
    };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const up = try Upstream.start(3, H.handle);
    defer up.stop();

    var tp = try StdTransport.init(t.io, t.allocator, &.{ .base_uri = "unused" });
    defer tp.deinit();

    const target = try up.url(arena.allocator(), "/loop");
    try t.expectError(
        error.TooManyRedirects,
        tp.transport().open(testWire(target, .none, .{ .max = 2, .cross_origin = false }), arena.allocator()),
    );
}

test "cross-origin redirect is refused by default" {
    const H = struct {
        fn handle(req: *std.http.Server.Request, port: u16) anyerror!void {
            _ = port;
            try req.respond("", .{
                .status = .found,
                .extra_headers = &.{.{ .name = "location", .value = "http://127.0.0.1:1/x" }},
            });
        }
    };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const up = try Upstream.start(1, H.handle);
    defer up.stop();

    var tp = try StdTransport.init(t.io, t.allocator, &.{ .base_uri = "unused" });
    defer tp.deinit();

    const target = try up.url(arena.allocator(), "/start");
    try t.expectError(
        error.CrossOriginRedirect,
        tp.transport().open(testWire(target, .none, .{ .max = 3, .cross_origin = false }), arena.allocator()),
    );
}

test "303 rewrites the method to GET and drops the body" {
    const H = struct {
        fn handle(req: *std.http.Server.Request, port: u16) anyerror!void {
            _ = port;
            if (std.mem.eql(u8, req.head.target, "/submit")) {
                try t.expectEqual(std.http.Method.POST, req.head.method);
                var buf: [64]u8 = undefined;
                const r = try req.readerExpectContinue(&buf);
                var sink: [64]u8 = undefined;
                _ = try r.readSliceShort(&sink);
                try req.respond("", .{
                    .status = .see_other,
                    .extra_headers = &.{.{ .name = "location", .value = "/done" }},
                });
            } else {
                try t.expectEqual(std.http.Method.GET, req.head.method);
                try req.respond("ok", .{});
            }
        }
    };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const up = try Upstream.start(2, H.handle);
    defer up.stop();

    var tp = try StdTransport.init(t.io, t.allocator, &.{ .base_uri = "unused" });
    defer tp.deinit();

    var payload = "form data".*;
    var wire = testWire(try up.url(arena.allocator(), "/submit"), .{ .buffered = .{
        .content_type = "text/plain",
        .bytes = &payload,
    } }, .{ .max = 3, .cross_origin = false });
    wire.method = .POST;
    const ex = try tp.transport().open(wire, arena.allocator());
    try t.expectEqual(std.http.Status.ok, ex.status);
    ex.release();
}

test "content-length upload" {
    const H = struct {
        fn handle(req: *std.http.Server.Request, port: u16) anyerror!void {
            _ = port;
            var buf: [256]u8 = undefined;
            const r = try req.readerExpectContinue(&buf);
            var body: [256]u8 = undefined;
            const n = try r.readSliceShort(&body);
            try t.expectEqualStrings("hello world", body[0..n]);
            try req.respond("got it", .{});
        }
    };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const up = try Upstream.start(1, H.handle);
    defer up.stop();

    var tp = try StdTransport.init(t.io, t.allocator, &.{ .base_uri = "unused" });
    defer tp.deinit();

    var payload = "hello world".*;
    var wire = testWire(try up.url(arena.allocator(), "/upload"), .{ .buffered = .{
        .content_type = "text/plain",
        .bytes = &payload,
    } }, .{ .max = 3, .cross_origin = false });
    wire.method = .POST;
    const ex = try tp.transport().open(wire, arena.allocator());
    try t.expectEqual(std.http.Status.ok, ex.status);
    ex.release();
}

test "chunked streaming upload" {
    const H = struct {
        fn handle(req: *std.http.Server.Request, port: u16) anyerror!void {
            _ = port;
            var buf: [256]u8 = undefined;
            const r = try req.readerExpectContinue(&buf);
            var body: [256]u8 = undefined;
            const n = try r.readSliceShort(&body);
            try t.expectEqualStrings("streamed bytes", body[0..n]);
            try req.respond("got it", .{});
        }
    };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const up = try Upstream.start(1, H.handle);
    defer up.stop();

    var tp = try StdTransport.init(t.io, t.allocator, &.{ .base_uri = "unused" });
    defer tp.deinit();

    var fixed = std.Io.Reader.fixed("streamed bytes");
    var wire = testWire(try up.url(arena.allocator(), "/upload"), .{ .stream = .{
        .reader = &fixed,
        .content_type = "application/octet-stream",
        .content_length = null,
    } }, .{ .max = 3, .cross_origin = false });
    wire.method = .POST;
    const ex = try tp.transport().open(wire, arena.allocator());
    try t.expectEqual(std.http.Status.ok, ex.status);
    ex.release();
}

test "a streamed upload answered by 307 stays unrewindable when it is recorded" {
    const recording = @import("recording.zig");
    const RecordingTransport = @import("recording_transport.zig").RecordingTransport;
    const H = struct {
        fn handle(req: *std.http.Server.Request, port: u16) anyerror!void {
            _ = port;
            var buf: [256]u8 = undefined;
            const r = try req.readerExpectContinue(&buf);
            var body: [256]u8 = undefined;
            const n = try r.readSliceShort(&body);
            try t.expectEqualStrings("streamed bytes", body[0..n]);
            try req.respond("", .{
                .status = .temporary_redirect,
                .extra_headers = &.{.{ .name = "location", .value = "/again" }},
            });
        }
    };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const up = try Upstream.start(2, H.handle);
    defer up.stop();
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", arena.allocator());

    var tp = try StdTransport.init(t.io, t.allocator, &.{ .base_uri = "unused" });
    defer tp.deinit();
    const rec = try RecordingTransport.create(t.io, t.allocator, tp.transport(), dir, "up");
    var open = true;
    defer if (open) rec.destroy();

    // Unrecorded, then recorded: the same failure.
    for ([_]Transport{ tp.transport(), rec.transport() }) |via| {
        var fixed = std.Io.Reader.fixed("streamed bytes");
        var wire = testWire(try up.url(arena.allocator(), "/upload"), .{ .stream = .{
            .reader = &fixed,
            .content_type = "application/octet-stream",
        } }, .{ .max = 3, .cross_origin = false });
        wire.method = .POST;
        wire.route = "upload";
        try t.expectError(error.UnrewindableBody, via.open(wire, arena.allocator()));
    }
    rec.destroy();
    open = false;

    // The recording: the bytes that went out, then the `error` answering them.
    var it = tmp.dir.iterate();
    const entry = (try it.next(t.io)) orelse return error.NoRecording;
    var reader = try recording.Reader.init(t.io, arena.allocator(), try std.fs.path.join(arena.allocator(), &.{ dir, entry.name }));
    _ = try recording.readHeader(&reader);
    const req = (try recording.next(&reader, arena.allocator())) orelse return error.NoRequest;
    try t.expectEqualStrings("upload", req.record.request.route);
    try t.expectEqualStrings("streamed bytes", req.record.request.body orelse return error.NoBody);
    const answer = (try recording.next(&reader, arena.allocator())) orelse return error.NoAnswer;
    try t.expect(answer.record == .@"error");
    try t.expectEqual(recording.ErrorKind.other, answer.record.@"error".kind);
    try t.expectEqual(@as(?recording.Entry, null), try recording.next(&reader, arena.allocator()));
}

test "a recorded response streamed into a writer with room for exactly its body still ends" {
    const RecordingTransport = @import("recording_transport.zig").RecordingTransport;
    const H = struct {
        fn handle(req: *std.http.Server.Request, port: u16) anyerror!void {
            _ = port;
            try req.respond("hello", .{});
        }
    };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const up = try Upstream.start(4, H.handle);
    defer up.stop();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);

    var tp = try StdTransport.init(t.io, t.allocator, &.{ .base_uri = "unused" });
    defer tp.deinit();
    const rec = try RecordingTransport.create(t.io, t.allocator, tp.transport(), dir, "up");
    defer rec.destroy();

    // Unrecorded, then recorded: room for exactly the body reaches its end,
    // and one byte less is the writer's failure, both times. Checked once
    // every call was made, so a failure can't leave the upstream waiting.
    const wire = testWire(try up.url(a, "/"), .none, .{ .max = 0, .cross_origin = false });
    const rooms = [_]usize{ 5, 4 };
    var results: [2][rooms.len]std.Io.Reader.StreamRemainingError!usize = undefined;
    var got: [2][rooms.len][]const u8 = undefined;
    for ([_]Transport{ tp.transport(), rec.transport() }, 0..) |via, i| {
        for (rooms, 0..) |room, j| {
            const ex = try via.open(wire, a);
            defer ex.release();
            const backing = try a.alloc(u8, room);
            var sink = std.Io.Writer.fixed(backing);
            results[i][j] = ex.reader.streamRemaining(&sink);
            got[i][j] = sink.buffered();
        }
    }
    for (results, got) |result, bytes| {
        try t.expectEqual(@as(usize, 5), try result[0]);
        try t.expectEqualStrings("hello", bytes[0]);
        try t.expectError(error.WriteFailed, result[1]);
        try t.expectEqualStrings("hell", bytes[1]);
    }
}

test "body on a bodiless method is rejected, not asserted" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const H = struct {
        fn handle(req: *std.http.Server.Request, port: u16) anyerror!void {
            _ = port;
            try req.respond("", .{});
        }
    };
    const up = try Upstream.start(1, H.handle);
    // The client never sends a request; unblock the serve thread manually.
    defer {
        const conn: ?std.Io.net.Stream = blk: {
            const addr = std.Io.net.IpAddress.parse("127.0.0.1", up.port) catch break :blk null;
            break :blk addr.connect(t.io, .{ .mode = .stream }) catch null;
        };
        if (conn) |c| {
            var send_buf: [128]u8 = undefined;
            var w = c.writer(t.io, &send_buf);
            w.interface.writeAll("GET / HTTP/1.1\r\nhost: x\r\n\r\n") catch {};
            w.interface.flush() catch {};
            var recv: [256]u8 = undefined;
            var r = c.reader(t.io, &recv);
            _ = r.interface.readSliceShort(&recv) catch {};
            c.close(t.io);
        }
        up.stop();
    }

    var tp = try StdTransport.init(t.io, t.allocator, &.{ .base_uri = "unused" });
    defer tp.deinit();

    var payload = "nope".*;
    const target = try up.url(arena.allocator(), "/x");
    try t.expectError(
        error.BodyNotAllowedForMethod,
        tp.transport().open(testWire(target, .{ .buffered = .{
            .content_type = "text/plain",
            .bytes = &payload,
        } }, .{ .max = 3, .cross_origin = false }), arena.allocator()),
    );
}

test "TLS pinning wiring: pinned bundle disables the system rescan" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "pinned.pem", .data = "" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const pem_path = path_buf[0..try tmp.dir.realPathFile(t.io, "pinned.pem", &path_buf)];

    var tp = try StdTransport.init(t.io, t.allocator, &.{
        .base_uri = "unused",
        .tls = .{ .ca_bundle_paths = &.{pem_path} },
    });
    defer tp.deinit();

    try t.expect(tp.client.now != null);

    // Default config keeps std behavior (rescan on first HTTPS use).
    var tp2 = try StdTransport.init(t.io, t.allocator, &.{ .base_uri = "unused" });
    defer tp2.deinit();
    try t.expect(tp2.client.now == null);
}

const tls_test = @import("tls_test_server.zig");

/// The tests' Io with a wall clock they set, in Unix seconds.
const TestClock = struct {
    var seconds: std.atomic.Value(i64) = .init(0);
    var vtable: std.Io.VTable = undefined;

    fn start(at: i64) std.Io {
        return startOn(t.io, at);
    }

    /// `io` is a `std.Io.Threaded`, as the tests' is.
    fn startOn(io: std.Io, at: i64) std.Io {
        seconds.store(at, .monotonic);
        vtable = io.vtable.*;
        vtable.now = now;
        return .{ .userdata = io.userdata, .vtable = &vtable };
    }

    fn set(at: i64) void {
        seconds.store(at, .monotonic);
    }

    fn now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
        if (clock != .real) return t.io.vtable.now(userdata, clock);
        return .{ .nanoseconds = @as(i96, seconds.load(.monotonic)) * std.time.ns_per_s };
    }
};

/// A transport that trusts exactly the TLS test server's certificate.
fn initPinned(io: std.Io, max_connections: u16) !StdTransport {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "pinned.pem", .data = tls_test.certificate_pem });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const pem_path = path_buf[0..try tmp.dir.realPathFile(t.io, "pinned.pem", &path_buf)];
    return StdTransport.init(io, t.allocator, &.{
        .base_uri = "unused",
        .keepalive = .{ .max_connections = max_connections },
        .tls = .{ .ca_bundle_paths = &.{pem_path} },
    });
}

/// Opens `https://127.0.0.1:<port>/`; the caller releases the exchange.
fn openTls(tp: *StdTransport, port: u16, a: std.mem.Allocator) !Exchange {
    return openTlsWithin(tp, port, 5_000, a);
}

fn openTlsWithin(tp: *StdTransport, port: u16, timeout_ms: u64, a: std.mem.Allocator) !Exchange {
    const target = try a.print("https://127.0.0.1:{d}/", .{port});
    var wire = testWire(target, .none, .{ .max = 0, .cross_origin = false });
    wire.timeout_ms = timeout_ms;
    return tp.transport().open(wire, a);
}

fn expectOkOverTls(tp: *StdTransport, port: u16, a: std.mem.Allocator) !void {
    const ex = try openTls(tp, port, a);
    defer ex.release();
    try t.expectEqualStrings("ok", try readAllBody(&ex, a));
}

fn expectUntrusted(tp: *StdTransport, port: u16, a: std.mem.Allocator) !void {
    const ex = openTls(tp, port, a) catch |err| return t.expectEqual(error.TlsInitializationFailed, err);
    ex.release();
    return error.CertificateAccepted;
}

test "a certificate issued after the transport started is accepted" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var up: tls_test.Server = undefined;
    try up.start(t.io);
    defer up.stop();

    var tp = try initPinned(TestClock.start(tls_test.before_validity), 4);
    defer tp.deinit();
    try expectUntrusted(&tp, up.port, arena.allocator());
    TestClock.set(tls_test.within_validity);
    try expectOkOverTls(&tp, up.port, arena.allocator());
}

test "a certificate that expired since the transport started is rejected on a new connection only" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var up: tls_test.Server = undefined;
    try up.start(t.io);
    defer up.stop();

    var tp = try initPinned(TestClock.start(tls_test.within_validity), 4);
    defer tp.deinit();
    try expectOkOverTls(&tp, up.port, arena.allocator());
    TestClock.set(tls_test.after_validity);

    // The pooled connection needs no handshake; while it is busy, a second
    // request does.
    const ex = try openTls(&tp, up.port, arena.allocator());
    defer ex.release();
    try expectUntrusted(&tp, up.port, arena.allocator());
    try t.expectEqualStrings("ok", try readAllBody(&ex, arena.allocator()));
    try t.expectEqual(@as(usize, 1), up.handshakes.load(.monotonic));
}

test "without CA files the system certificates are loaded once, and the time still advances" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var up: tls_test.Server = undefined;
    try up.start(t.io);
    defer up.stop();
    const H = struct {
        fn handle(req: *std.http.Server.Request, port: u16) anyerror!void {
            _ = port;
            try req.respond("ok", .{});
        }
    };
    const plain = try Upstream.start(1, H.handle);
    defer plain.stop();

    const io = TestClock.start(tls_test.before_validity);
    var tp = try StdTransport.init(io, t.allocator, &.{ .base_uri = "unused" });
    defer tp.deinit();
    const ex = try tp.transport().open(testWire(try plain.url(arena.allocator(), "/"), .none, .{ .max = 0, .cross_origin = false }), arena.allocator());
    ex.release();
    try t.expect(tp.client.now == null);

    // The system doesn't trust the server; the attempt loads what it trusts.
    try expectUntrusted(&tp, up.port, arena.allocator());
    try t.expect(tp.client.now != null);

    // Trust the server as if the system did: a second load would drop it.
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "extra.pem", .data = tls_test.certificate_pem });
    try tp.client.ca_bundle.addCertsFromFilePath(t.allocator, io, tp.client.now.?, tmp.dir, "extra.pem");
    try expectUntrusted(&tp, up.port, arena.allocator());
    TestClock.set(tls_test.within_validity);
    try expectOkOverTls(&tp, up.port, arena.allocator());
}

test "a handshake that hangs delays neither pooled nor new connections" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var up: tls_test.Server = undefined;
    try up.start(t.io);
    defer up.stop();
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var silent = try addr.listen(t.io, .{ .reuse_address = true });
    defer silent.deinit(t.io);

    var tp = try initPinned(TestClock.start(tls_test.within_validity), 4);
    defer tp.deinit();
    try expectOkOverTls(&tp, up.port, arena.allocator());

    const Hung = struct {
        fn run(transport: *StdTransport, port: u16, result: *?anyerror) void {
            var a = std.heap.ArenaAllocator.init(t.allocator);
            defer a.deinit();
            const ex = openTls(transport, port, a.allocator()) catch |err| {
                result.* = err;
                return;
            };
            ex.release();
        }
    };
    var result: ?anyerror = null;
    const thread = try std.Thread.spawn(.{}, Hung.run, .{ &tp, silent.socket.address.getPort(), &result });
    {
        defer thread.join();
        const conn = try silent.accept(t.io);
        defer conn.close(t.io);
        // The client is in its handshake once its hello arrives.
        var buf: [1]u8 = undefined;
        var reader = conn.reader(t.io, &buf);
        _ = try reader.interface.takeByte();

        // Pooled, then new while the pooled one is busy.
        const ex = try openTls(&tp, up.port, arena.allocator());
        defer ex.release();
        try expectOkOverTls(&tp, up.port, arena.allocator());
        try t.expectEqual(@as(usize, 2), up.handshakes.load(.monotonic));
    }
    try t.expect(result != null);
}

/// An upstream that takes a TLS client's hello and never answers it.
const StalledTls = struct {
    listener: std.Io.net.Server,
    port: u16,

    fn start() !StalledTls {
        const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        const listener = try addr.listen(t.io, .{ .reuse_address = true });
        return .{ .listener = listener, .port = listener.socket.address.getPort() };
    }

    fn stop(self: *StalledTls) void {
        self.listener.deinit(t.io);
    }

    /// Returns once the client is in its handshake: its hello arrived.
    fn accept(self: *StalledTls) !std.Io.net.Stream {
        const conn = try self.listener.accept(t.io);
        errdefer conn.close(t.io);
        var buf: [1]u8 = undefined;
        var reader = conn.reader(t.io, &buf);
        _ = try reader.interface.takeByte();
        return conn;
    }

    /// Fails unless the client closes the connection, or has.
    fn expectClosed(conn: std.Io.net.Stream) !void {
        var closed: std.Io.Event = .unset;
        var reading = try t.io.concurrent(readToEnd, .{ conn, &closed });
        defer reading.cancel(t.io);
        try closed.waitTimeout(t.io, milliseconds(5_000));
    }

    fn readToEnd(conn: std.Io.net.Stream, closed: *std.Io.Event) void {
        var buf: [4096]u8 = undefined;
        var reader = conn.reader(t.io, &buf);
        if (reader.interface.discardRemaining()) |_| {} else |_| {
            if (reader.err.? != error.ConnectionResetByPeer) return;
        }
        closed.set(t.io);
    }
};

fn milliseconds(ms: i64) std.Io.Timeout {
    return .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } };
}

/// For a client that has to send its hello before its time is up. In a debug
/// build on an emulated CPU that alone can take several hundred milliseconds.
const hello_in_time_ms = 2_000;

/// One HTTPS request on a thread of its own, for its failure.
const TlsAttempt = struct {
    result: ?anyerror = null,
    done: std.Io.Event = .unset,

    fn run(self: *TlsAttempt, tp: *StdTransport, port: u16, timeout_ms: u64) void {
        defer self.done.set(t.io);
        var a = std.heap.ArenaAllocator.init(t.allocator);
        defer a.deinit();
        const ex = openTlsWithin(tp, port, timeout_ms, a.allocator()) catch |err| {
            self.result = err;
            return;
        };
        ex.release();
    }
};

test "a handshake that gets no answer fails at the request's timeout and closes its connection" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var up: tls_test.Server = undefined;
    try up.start(t.io);
    defer up.stop();
    var stalled = try StalledTls.start();
    defer stalled.stop();
    var tp = try initPinned(TestClock.start(tls_test.within_validity), 4);
    defer tp.deinit();

    // Silent, then sending a byte of a record now and then: no single read
    // takes as long as the timeout, only the handshake does.
    for ([_]bool{ false, true }) |trickling| {
        var attempt: TlsAttempt = .{};
        const thread = try std.Thread.spawn(.{}, TlsAttempt.run, .{ &attempt, &tp, stalled.port, hello_in_time_ms });
        {
            defer thread.join();
            const conn = try stalled.accept();
            // Ends the attempt if its timeout doesn't.
            defer conn.close(t.io);
            // The start of a handshake record that is never completed. Half a
            // second goes by for every ten bytes.
            const record = [_]u8{ 22, 3, 3, 0x40, 0 } ++ @as([95]u8, @splat(0));
            for (record) |byte| {
                attempt.done.waitTimeout(t.io, milliseconds(50)) catch |err| switch (err) {
                    error.Timeout => {
                        if (!trickling) continue;
                        var writer = conn.writer(t.io, &.{});
                        writer.interface.writeByte(byte) catch {};
                        continue;
                    },
                    error.Canceled => |e| return e,
                };
                break;
            } else return error.StillWaiting;
            try StalledTls.expectClosed(conn);
        }
        try t.expectEqual(error.Timeout, attempt.result.?);
        try t.expect(tp.client.connection_pool.used.first == null);
        try t.expect(tp.client.connection_pool.free.first == null);
    }

    try expectOkOverTls(&tp, up.port, arena.allocator());
}

test "without a timeout a handshake waits until the server gives up" {
    var stalled = try StalledTls.start();
    defer stalled.stop();
    var tp = try initPinned(TestClock.start(tls_test.within_validity), 4);
    defer tp.deinit();

    var attempt: TlsAttempt = .{};
    const thread = try std.Thread.spawn(.{}, TlsAttempt.run, .{ &attempt, &tp, stalled.port, 0 });
    {
        defer thread.join();
        const conn = try stalled.accept();
        defer conn.close(t.io);
        try t.expectError(error.Timeout, attempt.done.waitTimeout(t.io, milliseconds(500)));
    }
    try t.expectEqual(error.TlsInitializationFailed, attempt.result.?);
}

test "a request canceled during its handshake closes the connection" {
    var stalled = try StalledTls.start();
    defer stalled.stop();
    var tp = try initPinned(TestClock.start(tls_test.within_validity), 4);
    defer tp.deinit();

    var attempt: TlsAttempt = .{};
    var requesting = try t.io.concurrent(TlsAttempt.run, .{ &attempt, &tp, stalled.port, 60_000 });
    defer requesting.cancel(t.io);
    const conn = try stalled.accept();
    defer conn.close(t.io);
    requesting.cancel(t.io);
    try t.expectEqual(error.Canceled, attempt.result.?);
    try StalledTls.expectClosed(conn);
}

test "a server that never stops sending can't hold a handshake past the timeout" {
    var stalled = try StalledTls.start();
    defer stalled.stop();
    var tp = try initPinned(TestClock.start(tls_test.within_validity), 4);
    defer tp.deinit();

    // The client skips these records, so there is always more to read.
    const change_cipher_spec: [600][6]u8 = @splat(.{ 20, 3, 3, 0, 1, 1 });
    var attempt: TlsAttempt = .{};
    const thread = try std.Thread.spawn(.{}, TlsAttempt.run, .{ &attempt, &tp, stalled.port, hello_in_time_ms });
    {
        defer thread.join();
        const conn = try stalled.accept();
        defer conn.close(t.io);
        var writer = conn.writer(t.io, &.{});
        const give_up: std.Io.Clock.Timestamp = .fromNow(t.io, milliseconds(5_000).duration);
        while (writer.interface.writeAll(@ptrCast(&change_cipher_spec))) |_| {
            if (give_up.durationFromNow(t.io).raw.nanoseconds <= 0) return error.StillConnected;
        } else |_| {}
    }
    try t.expectEqual(error.Timeout, attempt.result.?);
}

test "a stalled handshake takes nothing from other requests when the Io has few tasks, or none" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var up: tls_test.Server = undefined;
    try up.start(t.io);
    defer up.stop();
    var stalled = try StalledTls.start();
    defer stalled.stop();

    for ([_]std.Io.Limit{ .limited(1), .nothing }, 1..) |concurrent_limit, round| {
        var threaded: std.Io.Threaded = .init(t.allocator, .{ .async_limit = .nothing, .concurrent_limit = concurrent_limit });
        defer threaded.deinit();
        var tp = try initPinned(TestClock.startOn(threaded.io(), tls_test.within_validity), 4);
        defer tp.deinit();
        try expectOkOverTls(&tp, up.port, arena.allocator());

        var attempt: TlsAttempt = .{};
        const thread = try std.Thread.spawn(.{}, TlsAttempt.run, .{ &attempt, &tp, stalled.port, 2_000 });
        {
            defer thread.join();
            const conn = try stalled.accept();
            // Ends the attempt if its timeout doesn't.
            defer conn.close(t.io);

            // Pooled, then new while the pooled one is busy.
            const ex = try openTls(&tp, up.port, arena.allocator());
            defer ex.release();
            try expectOkOverTls(&tp, up.port, arena.allocator());
            try t.expectEqual(2 * round, up.handshakes.load(.monotonic));
            try t.expect(!attempt.done.isSet());

            try attempt.done.waitTimeout(t.io, milliseconds(5_000));
            try StalledTls.expectClosed(conn);
        }
        try t.expectEqual(error.Timeout, attempt.result.?);
    }
}

/// An Io whose next connection the test can clog: fill until the socket takes
/// no more, as when the server has stopped reading. Or, with `last_write`,
/// the socket stays writable and the handshake's last write itself is late.
const Clog = struct {
    const LastWrite = enum {
        /// Waits for `release`, unless canceled.
        held,
        /// Waits for `release` even if canceled, then succeeds.
        held_uncancelable,
        /// Succeeds at once, but a minute goes by meanwhile.
        slow,
    };

    var inner: std.Io.VTable = undefined;
    var vtable: std.Io.VTable = undefined;
    var at_connect: bool = undefined;
    var socket: std.Io.net.Socket.Handle = undefined;
    var closed: std.Io.Event = undefined;
    var last_write: ?LastWrite = undefined;
    var writes: usize = undefined;
    var writing: std.Io.Event = undefined;
    var release: std.Io.Event = undefined;
    var skipped: std.atomic.Value(i64) = undefined;

    /// With `clog_at_connect` not even the client's hello can be sent.
    fn start(io: std.Io, clog_at_connect: bool) std.Io {
        inner = io.vtable.*;
        vtable = inner;
        vtable.netConnectIp = connect;
        vtable.netClose = close;
        vtable.operate = operate;
        vtable.now = skippedNow;
        at_connect = clog_at_connect;
        closed = .unset;
        last_write = null;
        writes = 0;
        writing = .unset;
        release = .unset;
        skipped = .init(0);
        return .{ .userdata = io.userdata, .vtable = &vtable };
    }

    /// Later connections are left alone.
    fn stop() void {
        vtable.netConnectIp = inner.netConnectIp;
        vtable.netClose = inner.netClose;
        vtable.operate = inner.operate;
    }

    fn operate(userdata: ?*anyopaque, operation: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
        if (last_write) |how| if (operation == .net_write) {
            writes += 1;
            // The first is the client's hello.
            if (writes == 2) {
                writing.set(t.io);
                switch (how) {
                    .held => try release.wait(t.io),
                    .held_uncancelable => release.waitUncancelable(t.io),
                    .slow => skipped.store(std.time.ns_per_min, .monotonic),
                }
            }
        };
        return inner.operate(userdata, operation);
    }

    fn skippedNow(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
        var at = inner.now(userdata, clock);
        if (clock == .awake) at.nanoseconds += skipped.load(.monotonic);
        return at;
    }

    fn connect(userdata: ?*anyopaque, address: *const std.Io.net.IpAddress, options: std.Io.net.IpAddress.ConnectOptions) std.Io.net.IpAddress.ConnectError!std.Io.net.Socket {
        const connected = try inner.netConnectIp(userdata, address, options);
        socket = connected.handle;
        // Of a fixed size, or the kernel makes room in a full buffer later on
        // (seen where memory pages are 16 KiB).
        if (builtin.os.tag != .windows)
            std.posix.setsockopt(socket, std.posix.SOL.SOCKET, std.posix.SO.SNDBUF, &std.mem.toBytes(@as(c_int, 32 << 10))) catch return error.Unexpected;
        if (at_connect) fill() catch return error.Unexpected;
        return connected;
    }

    fn close(userdata: ?*anyopaque, sockets: []const std.Io.net.Socket) void {
        inner.netClose(userdata, sockets);
        for (sockets) |s| if (s.handle == socket) closed.set(t.io);
    }

    fn fill() !void {
        const zeroes: [16 << 10]u8 = @splat(0);
        // Where a large write has to wait, a small one may still fit.
        for ([_][]const u8{ &zeroes, zeroes[0..1] }) |bytes| {
            var sent: std.atomic.Value(usize) = .init(0);
            var started: std.Io.Event = .unset;
            var pumping = try t.io.concurrent(pump, .{ bytes, &sent, &started });
            defer pumping.cancel(t.io);
            try started.wait(t.io);
            var before: usize = 0;
            while (true) {
                try t.io.sleep(.fromMilliseconds(100), .awake);
                const now = sent.load(.monotonic);
                if (now == before) break;
                before = now;
            }
        }
    }

    fn pump(bytes: []const u8, sent: *std.atomic.Value(usize), started: *std.Io.Event) void {
        started.set(t.io);
        while (true) {
            const result = t.io.operate(.{ .net_write = .{ .socket_handle = socket, .data = &.{bytes} } }) catch return;
            _ = sent.fetchAdd(result.net_write catch return, .monotonic);
        }
    }
};

test "a handshake whose hello can't be sent fails at the request's timeout and closes its connection" {
    var stalled = try StalledTls.start();
    defer stalled.stop();
    var threaded: std.Io.Threaded = .init(t.allocator, .{ .async_limit = .nothing, .concurrent_limit = .nothing });
    defer threaded.deinit();
    var tp = try initPinned(Clog.start(TestClock.startOn(threaded.io(), tls_test.within_validity), true), 4);
    defer tp.deinit();

    var attempt: TlsAttempt = .{};
    const thread = try std.Thread.spawn(.{}, TlsAttempt.run, .{ &attempt, &tp, stalled.port, 1_500 });
    {
        defer thread.join();
        const conn = try stalled.accept();
        // Ends the attempt if its timeout doesn't.
        defer conn.close(t.io);
        try attempt.done.waitTimeout(t.io, milliseconds(5_000));
        try StalledTls.expectClosed(conn);
    }
    try t.expectEqual(error.Timeout, attempt.result.?);
    try t.expect(tp.client.connection_pool.used.first == null);
    try t.expect(tp.client.connection_pool.free.first == null);
}

test "a handshake whose last message can't be sent fails at the request's timeout and closes its connection" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var up: tls_test.Server = undefined;
    try up.start(t.io);
    defer up.stop();
    var pauses: tls_test.Server.Pauses = .{};
    up.pauses = &pauses;
    var threaded: std.Io.Threaded = .init(t.allocator, .{ .async_limit = .nothing, .concurrent_limit = .nothing });
    defer threaded.deinit();
    var tp = try initPinned(Clog.start(TestClock.startOn(threaded.io(), tls_test.within_validity), false), 4);
    defer tp.deinit();

    var attempt: TlsAttempt = .{};
    const thread = try std.Thread.spawn(.{}, TlsAttempt.run, .{ &attempt, &tp, up.port, 1_500 });
    {
        defer thread.join();
        // Ends the attempt if its timeout doesn't: the server reads zeroes
        // where it expects a record, and hangs up.
        defer pauses.read.set(t.io);
        defer pauses.answer.set(t.io);
        try pauses.hello.waitTimeout(t.io, milliseconds(5_000));
        try Clog.fill();
        try t.expect(!attempt.done.isSet());
        // The client now gets all it waits for; only its Finished is left.
        pauses.answer.set(t.io);
        try attempt.done.waitTimeout(t.io, milliseconds(5_000));
        try t.expect(Clog.closed.isSet());
    }
    try t.expectEqual(error.Timeout, attempt.result.?);
    try t.expect(tp.client.connection_pool.used.first == null);
    try t.expect(tp.client.connection_pool.free.first == null);

    Clog.stop();
    try expectOkOverTls(&tp, up.port, arena.allocator());
}

test "a handshake whose last write ends after the timeout, or never, fails and closes its connection" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var up: tls_test.Server = undefined;
    try up.start(t.io);
    defer up.stop();

    for ([_]Clog.LastWrite{ .held, .held_uncancelable, .slow }) |last_write| {
        var threaded: std.Io.Threaded = .init(t.allocator, .{ .async_limit = .nothing, .concurrent_limit = .nothing });
        defer threaded.deinit();
        var tp = try initPinned(Clog.start(TestClock.startOn(threaded.io(), tls_test.within_validity), false), 4);
        defer tp.deinit();
        Clog.last_write = last_write;

        var attempt: TlsAttempt = .{};
        const timeout_ms: u64 = if (last_write == .slow) 30_000 else 1_000;
        const thread = try std.Thread.spawn(.{}, TlsAttempt.run, .{ &attempt, &tp, up.port, timeout_ms });
        {
            defer thread.join();
            // Ends the attempt if its timeout doesn't.
            defer Clog.release.set(t.io);
            try Clog.writing.waitTimeout(t.io, milliseconds(5_000));
            if (last_write == .held_uncancelable) {
                try t.expectError(error.Timeout, attempt.done.waitTimeout(t.io, milliseconds(1_500)));
                Clog.release.set(t.io);
            }
            try attempt.done.waitTimeout(t.io, milliseconds(5_000));
        }
        try t.expectEqual(error.Timeout, attempt.result.?);
        try t.expect(Clog.closed.isSet());
        try t.expect(tp.client.connection_pool.used.first == null);
        try t.expect(tp.client.connection_pool.free.first == null);

        Clog.stop();
        try expectOkOverTls(&tp, up.port, arena.allocator());
    }
}

/// An Io whose every host has two addresses: one that works, and one that
/// nothing answers at, which gives up only after a while unless canceled.
const DeadAddress = struct {
    const dead: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 192, 0, 2, 1 }, .port = 0 } };

    var inner: std.Io.VTable = undefined;
    var vtable: std.Io.VTable = undefined;
    var dead_first: bool = undefined;
    var alive: bool = undefined;
    var never: std.Io.Event = undefined;
    var canceled: std.atomic.Value(usize) = undefined;
    var gave_up: std.atomic.Value(usize) = undefined;

    fn start(io: std.Io) std.Io {
        inner = io.vtable.*;
        vtable = inner;
        vtable.netLookup = lookup;
        vtable.netConnectIp = connect;
        dead_first = true;
        alive = true;
        never = .unset;
        canceled = .init(0);
        gave_up = .init(0);
        return .{ .userdata = io.userdata, .vtable = &vtable };
    }

    fn lookup(userdata: ?*anyopaque, host: std.Io.net.HostName, results: *std.Io.Queue(std.Io.net.HostName.LookupResult), options: std.Io.net.HostName.LookupOptions) std.Io.net.HostName.LookupError!void {
        _ = userdata;
        _ = host;
        defer results.close(t.io);
        const working: std.Io.net.IpAddress = .{ .ip4 = .loopback(options.port) };
        const both = if (dead_first) [_]std.Io.net.IpAddress{ dead, working } else [_]std.Io.net.IpAddress{ working, dead };
        for (both) |address| {
            if (!alive and !address.eql(&dead)) continue;
            results.putOne(t.io, .{ .address = address }) catch |err| switch (err) {
                error.Closed => unreachable,
                error.Canceled => |e| return e,
            };
        }
    }

    fn connect(userdata: ?*anyopaque, address: *const std.Io.net.IpAddress, options: std.Io.net.IpAddress.ConnectOptions) std.Io.net.IpAddress.ConnectError!std.Io.net.Socket {
        if (!address.eql(&dead)) return inner.netConnectIp(userdata, address, options);
        const give_up: std.Io.Clock.Timestamp = .fromNow(t.io, milliseconds(3_000).duration);
        while (true) never.waitTimeout(t.io, .{ .deadline = give_up }) catch |err| switch (err) {
            error.Canceled => |e| {
                _ = canceled.fetchAdd(1, .monotonic);
                return e;
            },
            // Early, it is a cancelation: see `dialWithin`.
            error.Timeout => if (give_up.durationFromNow(t.io).raw.nanoseconds <= 0) break,
        };
        _ = gave_up.fetchAdd(1, .monotonic);
        return error.NetworkUnreachable;
    }
};

test "an address that doesn't answer holds up neither HTTP nor HTTPS, however few tasks the Io has" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var secure: tls_test.Server = undefined;
    try secure.start(t.io);
    defer secure.stop();
    const H = struct {
        fn handle(req: *std.http.Server.Request, port: u16) anyerror!void {
            _ = port;
            try req.respond("ok", .{});
        }
    };

    for ([_]?std.Io.Limit{ null, .nothing }) |limit| {
        var threaded: std.Io.Threaded = .init(t.allocator, .{ .async_limit = limit, .concurrent_limit = limit orelse .unlimited });
        defer threaded.deinit();
        const io = DeadAddress.start(TestClock.startOn(threaded.io(), tls_test.within_validity));
        // Nothing is pooled, so every request connects.
        var tp = try initPinned(io, 0);
        defer tp.deinit();
        for ([_]bool{ true, false }) |dead_first| for ([_]u64{ 0, 30_000 }) |timeout_ms| {
            DeadAddress.dead_first = dead_first;
            {
                const ex = try openTlsWithin(&tp, secure.port, timeout_ms, a);
                defer ex.release();
                try t.expectEqualStrings("ok", try readAllBody(&ex, a));
            }
            {
                const plain = try Upstream.start(1, H.handle);
                defer plain.stop();
                var wire = testWire(try a.print("http://127.0.0.1:{d}/", .{plain.port}), .none, .{ .max = 0, .cross_origin = false });
                wire.timeout_ms = timeout_ms;
                const ex = try tp.transport().open(wire, a);
                defer ex.release();
                try t.expectEqualStrings("ok", try readAllBody(&ex, a));
            }
        };
        try t.expectEqual(@as(usize, 0), DeadAddress.gave_up.load(.monotonic));
    }
}

test "connecting to a host that doesn't answer fails at the request's timeout, for HTTP too" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var threaded: std.Io.Threaded = .init(t.allocator, .{ .async_limit = .nothing, .concurrent_limit = .nothing });
    defer threaded.deinit();
    const io = DeadAddress.start(TestClock.startOn(threaded.io(), tls_test.within_validity));
    DeadAddress.alive = false;
    var tp = try initPinned(io, 4);
    defer tp.deinit();

    for ([_][]const u8{ "http://unanswered.invalid/", "https://unanswered.invalid/" }, 1..) |url, round| {
        var wire = testWire(url, .none, .{ .max = 0, .cross_origin = false });
        wire.timeout_ms = 200;
        try t.expectError(error.Timeout, tp.transport().open(wire, arena.allocator()));
        try t.expectEqual(round, DeadAddress.canceled.load(.monotonic));
    }
    try t.expectEqual(@as(usize, 0), DeadAddress.gave_up.load(.monotonic));
    try t.expect(tp.client.connection_pool.used.first == null);
}

test "the largest timeout is accepted" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var up: tls_test.Server = undefined;
    try up.start(t.io);
    defer up.stop();
    var tp = try initPinned(TestClock.start(tls_test.within_validity), 4);
    defer tp.deinit();
    const ex = try openTlsWithin(&tp, up.port, std.math.maxInt(u64), arena.allocator());
    ex.release();
}

test "concurrent new TLS connections, the first of which load the system certificates" {
    var up: tls_test.Server = undefined;
    try up.start(t.io);
    defer up.stop();
    // Nothing is pooled, so every request handshakes.
    const io = TestClock.start(tls_test.within_validity);
    var pinned = try initPinned(io, 0);
    defer pinned.deinit();
    var system = try StdTransport.init(io, t.allocator, &.{ .base_uri = "unused" });
    defer system.deinit();

    const Worker = struct {
        fn run(trusting: *StdTransport, untrusting: *StdTransport, port: u16, failed: *std.atomic.Value(usize)) void {
            var a = std.heap.ArenaAllocator.init(t.allocator);
            defer a.deinit();
            for (0..4) |_| {
                expectOkOverTls(trusting, port, a.allocator()) catch {
                    _ = failed.fetchAdd(1, .monotonic);
                };
                expectUntrusted(untrusting, port, a.allocator()) catch {
                    _ = failed.fetchAdd(1, .monotonic);
                };
            }
        }
    };
    var failed: std.atomic.Value(usize) = .init(0);
    var threads: [6]std.Thread = undefined;
    var spawned: usize = 0;
    {
        defer for (threads[0..spawned]) |thread| thread.join();
        for (&threads) |*thread| {
            thread.* = try std.Thread.spawn(.{}, Worker.run, .{ &pinned, &system, up.port, &failed });
            spawned += 1;
        }
    }
    try t.expectEqual(@as(usize, 0), failed.load(.monotonic));
    try t.expectEqual(@as(usize, 24), up.handshakes.load(.monotonic));
}
