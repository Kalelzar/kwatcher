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

//! cron in a KWSPEC test-client build (`-Dtest-client`; design §5.3, §9.3).
//! This is the only file that reads the build option; `Timers` is the swap:
//!
//! - production (`Clock`): the driver's own loop fires the jobs when they
//!   are due, and nothing is announced;
//! - test client (`Harness`): cron never fires by itself, a harness fires
//!   jobs through the runtime's control channel (`inject`), and each
//!   dynamic job (`after`, `once`) is announced to it as it is scheduled
//!   and cancelled, as a KWRC v4 recording on the mount's fds.
//!
//! ## The fds
//!
//! `KW_TEST_CLIENT_<KEY>=<read>,<write>` (kw-core `KWRC.md`, "Test
//! clients"): cron writes its recording to `<write>`. The harness sends
//! nothing to cron, so `<read>` is never read; cron owns and closes both. A
//! test-client build whose cron mount has no such variable fails to start
//! (`error.TestClientFdsMissing`).
//!
//! ## The records (driver `cron`, `Ops`)
//!
//! - `scheduled`: job id `str` (`inject` fires it as `fire:ID`), route `str`
//!   (the cron route the job triggers when its event is this mount's
//!   `trigger_job`, otherwise the event's type), delay `i64?` (seconds:
//!   `after`; null for `once`), deadline `i64` (Unix seconds, wall clock:
//!   when it would fire).
//! - `cancelled`: job id `str`: the job was cancelled (or detached) before
//!   it fired. A job fired by `inject` is not cancelled; it is gone.
//!
//! Each record carries the correlation id of the job's event when the app
//! set one, else of a new trace rooted at the mount's dynamic jobs; a
//! job's `cancelled` carries the id its `scheduled` did.
//!
//! ## What `inject` fires (`Target`)
//!
//! The control channel's `inject cron EVENT` names a job by kind and name:
//! `tick:NAME` fires the route job NAME (the design's `cron:tick`),
//! `fire:ID` the dynamic job ID (`cron:fire`). Route names and dynamic ids
//! are separate namespaces (an `after` id may equal a route's name), so a
//! bare name fires nothing.

const std = @import("std");
const core = @import("kw-core");
const tc = core.test_client;
const CorrelationID = core.correlation.CorrelationID;
const File = std.Io.File;

const log = std.log.scoped(.cron);

/// Whether this is a test-client build.
pub const test_client = @import("build_config").test_client;

/// The KWRC v4 ops of cron (design §9.3), in a recording whose header names
/// the driver `cron`. SUT to harness only.
pub const Ops = enum(u16) {
    unknown = 0,
    scheduled = 1,
    cancelled = 2,
};

pub const driver_name = "cron";

pub const Recorder = core.recorder.Recorder(Ops);

/// This build's timers. Both have `fires_itself`, `init`, `deinit`,
/// `scheduled` and `cancelled`.
pub const Timers = if (test_client) Harness else Clock;

/// A dynamic job, as announced.
pub const Job = struct {
    id: []const u8,
    route: []const u8,
    /// `after`'s delay, in seconds; null for `once`.
    delay: ?i64,
    /// When it would fire: Unix seconds, wall clock.
    deadline: i64,
};

/// The job an `inject` EVENT names (module doc, "What `inject` fires").
pub const Target = union(enum) {
    /// A route job, by its name.
    tick: []const u8,
    /// A dynamic job, by the id its `scheduled` record carried.
    fire: []const u8,

    /// Null when `event` has neither prefix.
    pub fn parse(event: []const u8) ?Target {
        if (std.mem.startsWith(u8, event, "tick:")) return .{ .tick = event["tick:".len..] };
        if (std.mem.startsWith(u8, event, "fire:")) return .{ .fire = event["fire:".len..] };
        return null;
    }
};

/// Production: the driver's own loop fires jobs; nothing is announced.
pub const Clock = struct {
    pub const fires_itself = true;

    pub fn init(io: std.Io, allocator: std.mem.Allocator, environ: *const std.process.Environ.Map, key: []const u8) !Clock {
        _ = io;
        _ = allocator;
        _ = environ;
        _ = key;
        return .{};
    }
    pub fn deinit(self: *Clock) void {
        _ = self;
    }
    pub fn scheduled(self: *Clock, correlation: CorrelationID, job: Job) void {
        _ = self;
        _ = correlation;
        _ = job;
    }
    pub fn cancelled(self: *Clock, correlation: CorrelationID, id: []const u8) void {
        _ = self;
        _ = correlation;
        _ = id;
    }
};

/// Test client: no firing by itself; dynamic jobs are announced to the
/// harness. Callers serialize `scheduled`/`cancelled` (the driver's mutex).
pub const Harness = struct {
    pub const fires_itself = false;

    link: *Link,

    const Link = struct {
        io: std.Io,
        allocator: std.mem.Allocator,
        input: File,
        output: File,
        buffer: [4096]u8,
        writer: File.Writer,
        recorder: Recorder,
    };

    /// Takes the fds `KW_TEST_CLIENT_<KEY>` names and writes the
    /// recording's header. `allocator` must outlive the mount.
    pub fn init(io: std.Io, allocator: std.mem.Allocator, environ: *const std.process.Environ.Map, key: []const u8) !Harness {
        var buf: [128]u8 = undefined;
        const name = try tc.envName(&buf, key);
        const files = tc.fromEnviron(environ, name) catch |e| {
            log.warn("test client: cron mount '{s}' has no harness fds: {s}=<read>,<write> ({t})", .{ key, name, e });
            return e;
        };
        return open(io, allocator, files[0], files[1]);
    }

    /// Takes over `input` (never read) and `output`: they are closed by
    /// `deinit`, or here when this fails.
    pub fn open(io: std.Io, allocator: std.mem.Allocator, input: File, output: File) !Harness {
        errdefer {
            input.close(io);
            output.close(io);
        }
        const link = try allocator.create(Link);
        errdefer allocator.destroy(link);
        link.* = .{
            .io = io,
            .allocator = allocator,
            .input = input,
            .output = output,
            .buffer = undefined,
            .writer = undefined,
            .recorder = undefined,
        };
        link.writer = output.writerStreaming(io, &link.buffer);
        link.recorder = try Recorder.init(io, allocator, &link.writer.interface, driver_name);
        errdefer link.recorder.deinit();
        try link.writer.interface.flush();
        return .{ .link = link };
    }

    pub fn deinit(self: *Harness) void {
        const link = self.link;
        link.input.close(link.io);
        link.output.close(link.io);
        link.recorder.deinit();
        link.allocator.destroy(link);
    }

    pub fn scheduled(self: *Harness, correlation: CorrelationID, job: Job) void {
        self.write(correlation, .scheduled, job.id, job) catch |e|
            log.err("test client: announcing job '{s}' to the harness failed: {t}", .{ job.id, e });
    }

    pub fn cancelled(self: *Harness, correlation: CorrelationID, id: []const u8) void {
        self.write(correlation, .cancelled, id, null) catch |e|
            log.err("test client: announcing the cancellation of job '{s}' to the harness failed: {t}", .{ id, e });
    }

    fn write(self: *Harness, correlation: CorrelationID, op: Ops, id: []const u8, job: ?Job) !void {
        const link = self.link;
        const bytes = correlation.toBytes();
        try link.recorder.begin(op, &bytes);
        try link.recorder.str(id);
        if (job) |j| {
            try link.recorder.str(j.route);
            try link.recorder.intOpt(i64, j.delay);
            try link.recorder.int(i64, j.deadline);
        }
        try link.recorder.end();
        try link.writer.interface.flush();
    }
};

// ---------------------------------------------------------------------------
// The harness's side, for tests.

/// A record cron wrote, as the harness reads it; its slices borrow `frame`.
pub const Announcement = struct {
    frame: []u8,
    op: Ops,
    correlation: CorrelationID,
    id: []const u8,
    /// `scheduled` only.
    job: ?Job,

    pub fn deinit(self: *const Announcement, allocator: std.mem.Allocator) void {
        allocator.free(self.frame);
    }
};

/// Reads cron's recording off `stream`: the header first (`header_read`
/// tracks it), then the next record.
pub fn readAnnouncement(stream: *tc.FrameStream, header_read: *bool, allocator: std.mem.Allocator) !Announcement {
    if (!header_read.*) {
        try stream.header(driver_name);
        header_read.* = true;
    }
    while (true) {
        const frame = try stream.next(allocator) orelse return error.EndOfStream;
        errdefer allocator.free(frame);
        var r = tc.frameReader(Ops, frame, allocator);
        const record = try r.next() orelse {
            allocator.free(frame);
            continue;
        };
        const Bytes = @typeInfo(@TypeOf(CorrelationID.toBytes)).@"fn".return_type.?;
        if (record.correlation.len != @sizeOf(Bytes)) return error.UnexpectedCorrelationWidth;
        const id = try r.str();
        const job: ?Job = switch (record.op) {
            .scheduled => .{ .id = id, .route = try r.str(), .delay = try r.intOpt(i64), .deadline = try r.int(i64) },
            .cancelled => null,
            .unknown => return error.InvalidRecording,
        };
        return .{
            .frame = frame,
            .op = record.op,
            .correlation = CorrelationID.fromBytes(record.correlation[0..@sizeOf(Bytes)].*),
            .id = id,
            .job = job,
        };
    }
}

const testing = std.testing;

test "the harness timers announce scheduled and cancelled jobs as a KWRC v4 recording of cron" {
    if (!test_client) return error.SkipZigTest;
    const io = testing.io;
    const from_sut = try tc.testPipe();
    defer from_sut[0].close(io);
    const to_sut = try tc.testPipe();
    defer to_sut[1].close(io);

    var timers = try Harness.open(io, testing.allocator, to_sut[0], from_sut[1]);
    const id = CorrelationID.newSyntheticRoot(io, 0, CorrelationID.hash("harness"));
    timers.scheduled(id, .{ .id = "job_after_0", .route = "fired", .delay = 30, .deadline = 1030 });
    timers.scheduled(id, .{ .id = "job_once_1", .route = "cron_trigger_job", .delay = null, .deadline = 2000 });
    timers.cancelled(id, "job_after_0");
    timers.deinit();

    var stream: tc.FrameStream = undefined;
    stream.init(io, from_sut[0]);
    var header_read = false;
    const a = try readAnnouncement(&stream, &header_read, testing.allocator);
    defer a.deinit(testing.allocator);
    try testing.expectEqual(Ops.scheduled, a.op);
    try testing.expectEqual(id, a.correlation);
    try testing.expectEqualStrings("job_after_0", a.id);
    try testing.expectEqualStrings("fired", a.job.?.route);
    try testing.expectEqual(@as(?i64, 30), a.job.?.delay);
    try testing.expectEqual(@as(i64, 1030), a.job.?.deadline);
    const b = try readAnnouncement(&stream, &header_read, testing.allocator);
    defer b.deinit(testing.allocator);
    try testing.expectEqual(@as(?i64, null), b.job.?.delay);
    try testing.expectEqual(@as(i64, 2000), b.job.?.deadline);
    const c = try readAnnouncement(&stream, &header_read, testing.allocator);
    defer c.deinit(testing.allocator);
    try testing.expectEqual(Ops.cancelled, c.op);
    try testing.expectEqualStrings("job_after_0", c.id);
    try testing.expectEqual(@as(?Job, null), c.job);
    try testing.expectError(error.EndOfStream, readAnnouncement(&stream, &header_read, testing.allocator));
}

test "the timers of this build: a test-client cron mount needs its fds" {
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    if (!test_client) {
        try testing.expect(Timers.fires_itself);
        var t = try Timers.init(testing.io, testing.allocator, &environ, "cron");
        t.deinit();
        return;
    }
    try testing.expect(!Timers.fires_itself);
    try testing.expectError(error.TestClientFdsMissing, Timers.init(testing.io, testing.allocator, &environ, "cron"));
    try environ.put("KW_TEST_CLIENT_CRON", "1");
    try testing.expectError(error.InvalidTestClientFds, Timers.init(testing.io, testing.allocator, &environ, "cron"));
}
