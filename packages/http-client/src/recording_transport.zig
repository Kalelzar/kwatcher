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
//! - Recording does not change the call. Bodies are copied as they pass
//!   (`Tee`): a streamed request body still goes to the transport as a
//!   stream (so a 307/308 still fails `UnrewindableBody`), and the route's
//!   handler reads the response body from the transport as it would
//!   unrecorded. The `response` record is written when the exchange is
//!   released, after the rest of the body is read (the transport would drain
//!   it then anyway).
//! - A streamed request body is recorded as the bytes the transport read
//!   from it, so its `request` record follows the call. Other requests are
//!   recorded before the call.
//! - A response whose body could not be read whole is answered by an `error`
//!   record (kind `.of(error.ReadFailed)`), even when the route handled its
//!   status without the body.
//! - Recording is best-effort: a record that cannot be captured or written
//!   is logged and the call goes on as it would unrecorded. After a failed
//!   write to the file (which may leave a torn record), nothing more is
//!   recorded.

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

    /// `upload` is the copy of a streamed body (`wire.body == .stream`).
    fn recordRequest(self: *RecordingTransport, scratch: std.mem.Allocator, id: []const u8, wire: Wire, upload: ?*const Tee) void {
        var headers: std.ArrayList(recording.Header) = .fromOwnedSlice(
            recording.fromWire(scratch, wire.headers) catch |e| return self.drop(.request, e),
        );
        const Body = struct { content_type: []const u8, bytes: []const u8 };
        const body: ?Body = switch (wire.body) {
            .none => null,
            .buffered => |b| .{ .content_type = b.content_type, .bytes = b.bytes },
            .stream => |s| blk: {
                const copy = upload.?;
                if (copy.lost) return self.drop(.request, error.OutOfMemory);
                break :blk .{ .content_type = s.content_type, .bytes = copy.copy.items };
            },
        };
        if (body) |b| {
            // The transport sends the body's content type itself.
            for (headers.items) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, "content-type")) break;
            } else headers.append(scratch, .{ .name = "content-type", .value = b.content_type }) catch |e| return self.drop(.request, e);
        }
        self.record(id, .{ .request = .{
            .method = wire.method,
            .url = wire.url,
            .headers = headers.items,
            .body = if (body) |b| b.bytes else null,
            .route = wire.route,
        } });
    }

    /// The `response` record, or the `error` one when the body could not be
    /// read whole.
    fn recordAnswer(self: *RecordingTransport, held: *const Held) void {
        const body = &held.tee;
        const whole = if (body.done) |end| end == error.EndOfStream else false;
        if (!whole) return self.record(&held.id, .{ .@"error" = .{
            .span = held.span,
            .kind = .of(body.done orelse error.ReadFailed),
        } });
        if (body.lost) return self.drop(.response, error.OutOfMemory);
        var scratch: std.heap.ArenaAllocator = .init(self.allocator);
        defer scratch.deinit();
        self.record(&held.id, .{ .response = .{
            .span = held.span,
            .status = held.inner.status,
            .headers = recording.fromWire(scratch.allocator(), held.inner.headers) catch |e| return self.drop(.response, e),
            .body = body.copy.items,
        } });
    }

    fn fail(self: *RecordingTransport, err: anyerror) void {
        self.broken = true;
        log.err("recording '{s}': write failed ({t}); recording stopped", .{ self.path, err });
    }

    /// One recorded response: the route reads the body through `tee`, and
    /// `release` records it before releasing the inner exchange.
    const Held = struct {
        owner: *RecordingTransport,
        inner: Exchange,
        id: IdBytes,
        span: u64,
        buffer: []u8,
        tee: Tee,

        fn release(ctx: *anyopaque) void {
            const held: *Held = @ptrCast(@alignCast(ctx));
            const owner = held.owner;
            // The rest of the body, for the record. A failure is recorded.
            _ = held.tee.reader.discardRemaining() catch {};
            owner.recordAnswer(held);
            held.inner.release();
            held.tee.deinit();
            owner.allocator.free(held.buffer);
            owner.allocator.destroy(held);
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

        // Header lists, fingerprints and the copy of a streamed body.
        var scratch: std.heap.ArenaAllocator = .init(self.allocator);
        defer scratch.deinit();

        // A streamed body goes on as a stream, copied as the transport reads it.
        var sent = wire;
        var upload: ?Tee = null;
        switch (wire.body) {
            .stream => |s| {
                const buffer = scratch.allocator().alloc(u8, Tee.bufferLen(s.reader)) catch |e| {
                    self.drop(.request, e);
                    return self.inner.open(wire, allocator);
                };
                upload = Tee.init(s.reader, scratch.allocator(), buffer);
                sent.body = .{ .stream = .{
                    .reader = &upload.?.reader,
                    .content_type = s.content_type,
                    .content_length = s.content_length,
                } };
            },
            else => self.recordRequest(scratch.allocator(), &id, wire, null),
        }

        const ex = self.inner.open(sent, allocator) catch |err| {
            if (upload) |*copy| self.recordRequest(scratch.allocator(), &id, wire, copy);
            self.record(&id, .{ .@"error" = .{ .span = span, .kind = .of(err) } });
            return err;
        };
        if (upload) |*copy| self.recordRequest(scratch.allocator(), &id, wire, copy);

        // The route reads the response through a copy; if there is no room
        // for one, the response goes to the route unrecorded.
        const held = self.allocator.create(Held) catch |e| {
            self.drop(.response, e);
            return ex;
        };
        const buffer = self.allocator.alloc(u8, Tee.bufferLen(ex.reader)) catch |e| {
            self.allocator.destroy(held);
            self.drop(.response, e);
            return ex;
        };
        held.* = .{
            .owner = self,
            .inner = ex,
            .id = id,
            .span = span,
            .buffer = buffer,
            .tee = undefined,
        };
        held.tee = Tee.init(ex.reader, self.allocator, buffer);
        return .{
            .status = ex.status,
            .headers = ex.headers,
            .reader = &held.tee.reader,
            .ctx = held,
            .release_fn = Held.release,
        };
    }
};

/// Reads through to `in`, keeping a copy of every byte that passes. Its
/// reader hands out what `in` would, when `in` would.
const Tee = struct {
    in: *std.Io.Reader,
    gpa: std.mem.Allocator,
    copy: std.ArrayList(u8) = .empty,
    /// The copy could not grow: it is incomplete (and freed).
    lost: bool = false,
    /// How `in` ended: end of stream or a failure. `in` is not read again
    /// after either (a finished HTTP body reader must not be touched again;
    /// see `std_transport.zig`'s `Holder.release`).
    done: ?std.Io.Reader.Error = null,
    reader: std.Io.Reader,

    /// At least `in`'s own buffer, so a consumer can peek as far as it could
    /// unrecorded.
    fn bufferLen(in: *const std.Io.Reader) usize {
        return @max(in.buffer.len, 4096);
    }

    fn init(in: *std.Io.Reader, gpa: std.mem.Allocator, buffer: []u8) Tee {
        return .{ .in = in, .gpa = gpa, .reader = .{
            .vtable = &.{ .stream = stream },
            .buffer = buffer,
            .seek = 0,
            .end = 0,
        } };
    }

    fn deinit(self: *Tee) void {
        self.copy.deinit(self.gpa);
    }

    /// Fills this reader's own buffer, never `w`: `Reader.stream` hands the
    /// buffered bytes to `w` itself, and only when there are some. Making
    /// room in `w` first could fail (a full fixed writer) where `in` has in
    /// fact ended. Bytes `in` already holds are taken without reading more,
    /// as `in.stream` would hand them out.
    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        _ = w;
        const self: *Tee = @alignCast(@fieldParentPtr("reader", r));
        if (self.done) |end| return end;
        if (limit == .nothing) return 0;
        if (r.seek == r.end) {
            r.seek = 0;
            r.end = 0;
        }
        const room = limit.slice(r.buffer[r.end..]);
        const held = self.in.buffered();
        const n = if (held.len > 0) taken: {
            const k = @min(held.len, room.len);
            @memcpy(room[0..k], held[0..k]);
            self.in.toss(k);
            break :taken k;
        } else read: {
            var vec: [1][]u8 = .{room};
            break :read self.in.readVec(&vec) catch |end| {
                self.done = end;
                return end;
            };
        };
        self.keep(room[0..n]);
        r.end += n;
        return 0;
    }

    fn keep(self: *Tee, bytes: []const u8) void {
        if (self.lost) return;
        self.copy.appendSlice(self.gpa, bytes) catch {
            self.lost = true;
            self.copy.clearAndFree(self.gpa);
        };
    }
};
