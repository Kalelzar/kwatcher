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

//! A `Transport` that records each exchange it passes on to another one as
//! KWRC v4 (`recording.zig`): a `request` record before the call, then the
//! `response` or `error` record answering it. `defaultFor` puts one in front
//! of a mount's `StdTransport` when the mount's config sets `recording_dir`.
//!
//! - Routes declared `norecord` (`!` after the verb) pass straight through.
//! - A secret header (`Header.secret`) is recorded as its fingerprint
//!   (`recording.fromWire`).
//! - The records hold whole bodies, so a recorded exchange buffers them: a
//!   streamed request body is read before the call and sent with a length
//!   (so it is also re-sent on a 307/308 redirect), and the response body is
//!   read before the route's handler sees it. A failure reading the response
//!   body is the exchange's failure: the route's `failed` handler runs.
//! - Recording is best-effort: a record that cannot be written is logged and
//!   the call goes on. After a failed write to the file (which may leave a
//!   torn record), nothing more is recorded.

const std = @import("std");
const core = @import("kw-core");
const CorrelationID = core.correlation.CorrelationID;
const transport_mod = @import("transport.zig");
const recording = @import("recording.zig");

const Transport = transport_mod.Transport;
const Wire = transport_mod.Wire;
const Exchange = transport_mod.Exchange;

const log = std.log.scoped(.http_client);

/// A correlation id's bytes, as wide as core's `CorrelationID` encodes them.
const IdBytes = @typeInfo(@TypeOf(CorrelationID.toBytes)).@"fn".return_type.?;

pub const RecordingTransport = struct {
    io: std.Io,
    /// Thread-safe: request pool workers and sync invokes share the transport.
    allocator: std.mem.Allocator,
    inner: Transport,
    /// The recording's file.
    path: []const u8,
    file: std.Io.File,
    file_writer: std.Io.File.Writer,
    buffer: [4096]u8,
    recorder: recording.Recorder,
    /// Guards the recorder, the writer and `broken`.
    mutex: std.Io.Mutex = .init,
    /// A write to the file failed: nothing more is recorded.
    broken: bool = false,

    /// Creates `<dir>/<mount>_<unix seconds>_<nonce>.kwrc` (and `dir`) and
    /// writes the recording's header.
    pub fn create(io: std.Io, allocator: std.mem.Allocator, inner: Transport, dir: []const u8, mount: []const u8) !*RecordingTransport {
        try std.Io.Dir.cwd().createDirPath(io, dir);
        var nonce: u64 = undefined;
        io.random(std.mem.asBytes(&nonce));
        const path = try allocator.print("{s}/{s}_{d}_{x:0>16}.kwrc", .{
            dir, mount, std.Io.Clock.real.now(io).toSeconds(), nonce,
        });
        errdefer allocator.free(path);

        const self = try allocator.create(RecordingTransport);
        errdefer allocator.destroy(self);
        self.* = .{
            .io = io,
            .allocator = allocator,
            .inner = inner,
            .path = path,
            .file = try std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true }),
            .file_writer = undefined,
            .buffer = undefined,
            .recorder = undefined,
        };
        errdefer self.file.close(io);
        self.file_writer = self.file.writerStreaming(io, &self.buffer);
        self.recorder = try recording.Recorder.init(io, allocator, &self.file_writer.interface, recording.driver_name);
        errdefer self.recorder.deinit();
        try self.file_writer.interface.flush();
        return self;
    }

    /// Closes the recording. Every record was flushed when written.
    pub fn destroy(self: *RecordingTransport) void {
        self.file.close(self.io);
        self.recorder.deinit();
        self.allocator.free(self.path);
        self.allocator.destroy(self);
    }

    pub fn transport(self: *RecordingTransport) Transport {
        return .{ .ptr = self, .vtable = &.{ .open = open } };
    }

    /// Writes one record and flushes it to the file.
    fn record(self: *RecordingTransport, correlation: []const u8, rec: recording.Record) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.broken) return;
        recording.write(&self.recorder, correlation, rec) catch |e| switch (e) {
            error.WriteFailed => return self.fail(e),
            // Encoding failed: nothing of the record reached the file.
            else => return self.drop(std.meta.activeTag(rec), e),
        };
        self.file_writer.interface.flush() catch |e| self.fail(e);
    }

    fn drop(self: *RecordingTransport, rec: std.meta.Tag(recording.Record), err: anyerror) void {
        log.warn("recording '{s}': {s} record dropped: {t}", .{ self.path, @tagName(rec), err });
    }

    fn recordRequest(self: *RecordingTransport, scratch: std.mem.Allocator, id: []const u8, wire: Wire, sent: Wire) void {
        var headers: std.ArrayList(recording.Header) = .fromOwnedSlice(
            recording.fromWire(scratch, wire.headers) catch |e| return self.drop(.request, e),
        );
        const body: ?[]const u8 = switch (sent.body) {
            .none => null,
            .buffered => |b| blk: {
                // The transport sends the body's content type itself.
                for (headers.items) |h| {
                    if (std.ascii.eqlIgnoreCase(h.name, "content-type")) break;
                } else headers.append(scratch, .{ .name = "content-type", .value = b.content_type }) catch |e| return self.drop(.request, e);
                break :blk b.bytes;
            },
            .stream => unreachable, // drained by `open`
        };
        self.record(id, .{ .request = .{
            .method = wire.method,
            .url = wire.url,
            .headers = headers.items,
            .body = body,
            .route = wire.route,
        } });
    }

    fn recordResponse(self: *RecordingTransport, scratch: std.mem.Allocator, id: []const u8, span: u64, ex: Exchange, body: []const u8) void {
        self.record(id, .{ .response = .{
            .span = span,
            .status = ex.status,
            .headers = recording.fromWire(scratch, ex.headers) catch |e| return self.drop(.response, e),
            .body = body,
        } });
    }

    fn fail(self: *RecordingTransport, err: anyerror) void {
        self.broken = true;
        log.err("recording '{s}': write failed ({t}); recording stopped", .{ self.path, err });
    }

    /// The response body, read whole; the inner exchange is released by then.
    const Held = struct {
        owner: *RecordingTransport,
        body: []u8,
        reader: std.Io.Reader,

        fn release(ctx: *anyopaque) void {
            const held: *Held = @ptrCast(@alignCast(ctx));
            const allocator = held.owner.allocator;
            allocator.free(held.body);
            allocator.destroy(held);
        }
    };

    fn open(ptr: *anyopaque, wire: Wire, allocator: std.mem.Allocator) anyerror!Exchange {
        const self: *RecordingTransport = @ptrCast(@alignCast(ptr));
        if (wire.norecord) return self.inner.open(wire, allocator);

        // The id of the event behind the call; a call made outside any
        // event gets a new trace rooted at the route.
        const cause = if (wire.correlation.isUnset())
            CorrelationID.newRoot(self.io, 0, CorrelationID.hash(wire.route))
        else
            wire.correlation;
        const id: IdBytes = cause.toBytes();
        const span: u64 = cause.span_id;

        // Header lists and fingerprints; the bodies are kept apart.
        var scratch: std.heap.ArenaAllocator = .init(self.allocator);
        defer scratch.deinit();

        var sent = wire;
        var drained: ?[]u8 = null;
        defer if (drained) |bytes| self.allocator.free(bytes);
        if (wire.body == .stream) {
            const stream = wire.body.stream;
            const bytes = stream.reader.allocRemaining(self.allocator, .unlimited) catch return error.StreamBodyFailed;
            drained = bytes;
            sent.body = .{ .buffered = .{ .content_type = stream.content_type, .bytes = bytes } };
        }

        self.recordRequest(scratch.allocator(), &id, wire, sent);

        const ex = self.inner.open(sent, allocator) catch |err| {
            self.record(&id, .{ .@"error" = .{ .span = span, .kind = .of(err) } });
            return err;
        };
        const held = held: {
            errdefer ex.release();
            const held = try self.allocator.create(Held);
            errdefer self.allocator.destroy(held);
            const response_body = ex.reader.allocRemaining(self.allocator, .unlimited) catch |err| {
                self.record(&id, .{ .@"error" = .{ .span = span, .kind = .of(err) } });
                return err;
            };
            held.* = .{ .owner = self, .body = response_body, .reader = .fixed(response_body) };
            break :held held;
        };
        // All read: the connection can go back to the pool now. The headers
        // live in `allocator`, so they outlive it.
        ex.release();

        self.recordResponse(scratch.allocator(), &id, span, ex, held.body);
        return .{
            .status = ex.status,
            .headers = ex.headers,
            .reader = &held.reader,
            .ctx = held,
            .release_fn = Held.release,
        };
    }
};
