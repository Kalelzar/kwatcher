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

//! App tests of the test-client build (KWSPEC design §5.3, §5.4): a whole
//! kwatcher server with a cron mount, both built with `-Dtest-client`. The
//! test thread is the harness: it fires jobs with the runtime's control
//! channel (`inject`) and reads what cron announces on the mount's fds.

const std = @import("std");
const cron = @import("kw-cron");
const core = @import("kw-core");
const kwatcher = @import("kwatcher");

const dep = core.deps;
const control = kwatcher.control;
const tc = core.test_client;
const CorrelationID = core.correlation.CorrelationID;
const testing = std.testing;

comptime {
    if (!cron.harness.test_client or !control.enabled) @compileError("the app tests are of the test-client build");
}

/// What the routes saw, for the test thread.
const Seen = struct {
    mutex: std.Io.Mutex = .init,
    ticks: usize = 0,
    tick: CorrelationID = .unset,
    fired: CorrelationID = .unset,
    every: usize = 0,
    blocked: std.Io.Event = .unset,
    release: std.Io.Event = .unset,

    fn note(self: *Seen, comptime field: []const u8, id: CorrelationID) void {
        self.mutex.lockUncancelable(testing.io);
        defer self.mutex.unlock(testing.io);
        @field(self, field) = id;
        if (comptime std.mem.eql(u8, field, "tick")) self.ticks += 1;
    }

    fn read(self: *Seen, comptime field: []const u8) @FieldType(Seen, field) {
        self.mutex.lockUncancelable(testing.io);
        defer self.mutex.unlock(testing.io);
        return @field(self, field);
    }

    /// Waits up to 5 s for `field` to be set (a count: to reach `n`).
    fn waitFor(self: *Seen, comptime field: []const u8, n: usize) !void {
        for (0..500) |_| {
            const value = self.read(field);
            const done = if (@TypeOf(value) == usize) value >= n else !value.isUnset();
            if (done) return;
            try testing.io.sleep(.fromMilliseconds(10), .awake);
        }
        return error.Timeout;
    }
};

var seen: Seen = .{};

fn propsOf(inj: *dep.DepCtx) !core.event.Properties {
    return inj.require(core.event.Properties);
}

/// Every route but `every` would fire daily at noon: in these
/// tests, only when the harness fires them.
const Routes = struct {
    pub fn @"tick 0 0 12 * * *"(inj: *dep.DepCtx) !void {
        seen.note("tick", (try propsOf(inj)).correlation_id);
    }

    /// Due every second in production; the test-client build never fires it
    /// by itself.
    pub fn @"every * * * * * *"() void {
        seen.mutex.lockUncancelable(testing.io);
        defer seen.mutex.unlock(testing.io);
        seen.every += 1;
    }

    /// Schedules `fired` in 30 s, on this event's trace.
    pub fn @"plan 0 0 12 * * *"(inj: *dep.DepCtx) !void {
        const sch = try inj.require(App.Scheduler(.cron));
        _ = try sch.after(30, .{
            .event_type = .cron_trigger_job,
            .event_data = .{ .cron = .{ .trigger_job = .{ .route = .fired } } },
            .properties = .{ .correlation_id = (try propsOf(inj)).correlation_id },
        });
    }

    pub fn @"fired 0 0 12 * * *"(inj: *dep.DepCtx) !void {
        seen.note("fired", (try propsOf(inj)).correlation_id);
    }

    /// Schedules `fired` in 60 s and cancels it.
    pub fn @"plan_cancel 0 0 12 * * *"(inj: *dep.DepCtx) !void {
        const sch = try inj.require(App.Scheduler(.cron));
        const id = try sch.after(60, .{
            .event_type = .cron_trigger_job,
            .event_data = .{ .cron = .{ .trigger_job = .{ .route = .fired } } },
            .properties = .{ .correlation_id = (try propsOf(inj)).correlation_id },
        });
        if (sch.cancel(id) == null) return error.NotScheduled;
    }

    /// Holds the (only) consumer until the test releases it.
    pub fn @"block 0 0 12 * * *"() !void {
        seen.blocked.set(testing.io);
        try seen.release.wait(testing.io);
    }

    pub fn @"quit 0 0 12 * * *"(inj: *dep.DepCtx) !void {
        const shim = try inj.require(core.scheduler.InternalSchedulerShim);
        try shim.shutdown(.{ .inj = inj });
    }
};

const App = struct {
    pub const drivers = core.DriverRegistry.new()
        .client(.{ .name = "cron-test" })
        .registerHandler(cron.Driver.new(.cron).listen(true).jobs(1).routes(cron.From(Routes)).build());
    pub const Scheduler = drivers.SchedulerMap();

    /// What every scope sees: the allocator owner, the server config (KWEV
    /// to a temporary directory) and a fixed user, so no new trace root
    /// looks up the host's.
    const Statics = struct {
        persistent: *core.mem.PersistentAllocator,
        config: kwatcher.server.Config,
        user: core.schema.UserInfo,
    };

    const Scoped = struct {
        properties: core.event.Properties = .{},
    };
};

/// The harness: the control channel, and the reading end of cron's fds.
const Harness = struct {
    control: control.Harness,
    /// cron writes `[1]`, the harness reads `[0]`.
    announcements: [2]std.Io.File,
    /// cron's never-read input: `[0]` is cron's, the harness holds `[1]`.
    silence: [2]std.Io.File,
    stream: tc.FrameStream,
    header_read: bool = false,
    /// What `listen` read and the test hasn't taken yet, and whether it ended.
    mutex: std.Io.Mutex = .init,
    heard: std.ArrayList(cron.harness.Announcement) = .empty,
    ended: bool = false,
    reader: ?std.Io.Future(anyerror!void) = null,

    fn init(self: *Harness) !void {
        try self.control.init(testing.io, testing.allocator);
        self.announcements = try tc.testPipe();
        self.silence = try tc.testPipe();
        self.stream.init(testing.io, self.announcements[0]);
        self.header_read = false;
        self.mutex = .init;
        self.heard = .empty;
        self.ended = false;
        self.reader = try testing.io.concurrent(listen, .{self});
    }

    fn deinit(self: *Harness) void {
        // cron closed its end with the server: the reader is done, or (when
        // the server never started) still reading, and canceled here.
        if (self.reader) |*r| r.cancel(testing.io) catch |err| switch (err) {
            error.Canceled => {},
            else => std.log.err("announcements: {t}", .{err}),
        };
        for (self.heard.items) |a| a.deinit(testing.allocator);
        self.heard.deinit(testing.allocator);
        self.control.deinit();
        self.announcements[0].close(testing.io);
        self.silence[1].close(testing.io);
    }

    fn environ(self: *Harness, map: *std.process.Environ.Map) !void {
        var buf: [64]u8 = undefined;
        try map.put(tc.control_env, try self.control.fdsValue(&buf));
        try map.put("KW_TEST_CLIENT_CRON", try tc.fdsValue(&buf, self.silence[0], self.announcements[1]));
    }

    /// Reads the next record cron wrote, waiting up to 5 s for it: a record
    /// that never comes fails the test instead of hanging it.
    fn announcement(self: *Harness) !cron.harness.Announcement {
        for (0..500) |_| {
            {
                self.mutex.lockUncancelable(testing.io);
                defer self.mutex.unlock(testing.io);
                if (self.heard.items.len > 0) return self.heard.orderedRemove(0);
                if (self.ended) return error.EndOfStream;
            }
            try testing.io.sleep(.fromMilliseconds(10), .awake);
        }
        return error.Timeout;
    }

    /// The reader: every record cron writes, until the fds close.
    fn listen(self: *Harness) anyerror!void {
        defer {
            self.mutex.lockUncancelable(testing.io);
            self.ended = true;
            self.mutex.unlock(testing.io);
        }
        while (true) {
            const next = cron.harness.readAnnouncement(&self.stream, &self.header_read, testing.allocator) catch |err| switch (err) {
                error.EndOfStream => return,
                else => |e| return e,
            };
            self.mutex.lockUncancelable(testing.io);
            defer self.mutex.unlock(testing.io);
            self.heard.append(testing.allocator, next) catch |err| {
                next.deinit(testing.allocator);
                return err;
            };
        }
    }

    /// Fires the route job `name` (`tick:NAME`).
    fn tick(self: *Harness, name: []const u8, id: CorrelationID) !control.Outcome {
        return self.inject("tick:", name, id);
    }

    /// Fires the dynamic job `job`, by the id its `scheduled` carried
    /// (`fire:ID`).
    fn fire(self: *Harness, job: []const u8, id: CorrelationID) !control.Outcome {
        return self.inject("fire:", job, id);
    }

    fn inject(self: *Harness, comptime kind: []const u8, name: []const u8, id: CorrelationID) !control.Outcome {
        var buf: [256]u8 = undefined;
        return self.control.inject("cron", try std.fmt.bufPrint(&buf, kind ++ "{s}", .{name}), id);
    }
};

/// Runs the app with `play` (the harness's part) on the test thread, until
/// the app shuts down.
fn run(h: *Harness, kwev_dir: []const u8, play: anytype) !void {
    const io = testing.io;
    const a = testing.allocator;
    var persistent = core.mem.PersistentAllocator.init(io, a);
    defer persistent.deinit();
    const root = try persistent.suballocator("test");
    const di = try root.suballocator("di");
    var statics: App.Statics = .{
        .persistent = &persistent,
        .config = .{ .kwev = .{ .base_dir = kwev_dir } },
        .user = .{ .hostname = "host", .username = "user", .id = "user@host", .allocator = a },
    };
    var environ = std.process.Environ.Map.init(a);
    defer environ.deinit();
    try h.environ(&environ);
    var deps = dep.DependencyContainer(struct {}).new(io, App.drivers, di)
        .static(.all, &statics)
        .scoped(.all, App.Scoped);
    var server = kwatcher.server.Server(@TypeOf(deps), App.drivers).init(io, &environ, root, deps, 1) catch |err| {
        deps.deinit(di);
        return err;
    };
    defer server.deinit();
    const S = @TypeOf(server);
    const Runner = struct {
        fn start(s: *S) anyerror!void {
            try s.start();
        }
    };
    var task = try io.concurrent(Runner.start, .{&server});
    const played = play.play(h);
    // A failed play may not have stopped the app: stop it here.
    if (played) |_| {} else |_| {
        seen.release.set(io);
        server.stop();
    }
    const served = task.await(io);
    try played;
    try served;
}

fn quit(h: *Harness) !void {
    const id = CorrelationID.newSyntheticRoot(testing.io, 0, CorrelationID.hash("harness:quit"));
    // The queue may still be draining: retry a full one.
    for (0..500) |_| {
        switch (try h.tick("quit", id)) {
            .ok => return,
            .backpressure => try testing.io.sleep(.fromMilliseconds(10), .awake),
            else => |o| {
                std.log.err("quit: {t}", .{o});
                return error.QuitRefused;
            },
        }
    }
    return error.Timeout;
}

test "test client: inject fires a route job with the harness's correlation id; cron never fires by itself; a dynamic job is announced and fired by its id" {
    const io = testing.io;
    seen = .{};
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const kwev_dir = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(kwev_dir);
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    const Play = struct {
        fn play(h_: *Harness) !void {
            const tick_id = CorrelationID.newSyntheticRoot(io, 0, CorrelationID.hash("harness:tick"));
            try testing.expectEqual(control.Outcome.ok, try h_.tick("tick", tick_id));
            try seen.waitFor("tick", 1);
            // The route ran on the harness's trace, its synthetic flag kept;
            // the route's own span hops from the harness's.
            const ran = seen.read("tick");
            try testing.expect(ran.sameTrace(tick_id));
            try testing.expect(ran.isSynthetic());
            try testing.expectEqual(tick_id.span_id, ran.parent_span_id);

            try testing.expectEqual(control.Outcome.@"unknown-event", try h_.tick("nope", tick_id));
            // A bare name names no job: `tick:` or `fire:` says which kind.
            try testing.expectEqual(control.Outcome.@"unknown-event", try h_.control.inject("cron", "tick", tick_id));
            try testing.expectEqual(control.Outcome.@"unknown-event", try h_.control.inject("signal", "tick", tick_id));

            // The app schedules `fired` in 30 s: the harness hears of it.
            const plan_id = CorrelationID.newSyntheticRoot(io, 0, CorrelationID.hash("harness:plan"));
            const before = std.Io.Clock.real.now(io).toSeconds();
            try testing.expectEqual(control.Outcome.ok, try h_.tick("plan", plan_id));
            const scheduled = try h_.announcement();
            defer scheduled.deinit(testing.allocator);
            const after = std.Io.Clock.real.now(io).toSeconds();
            try testing.expectEqual(cron.harness.Ops.scheduled, scheduled.op);
            try testing.expect(scheduled.correlation.sameTrace(plan_id));
            try testing.expectEqualStrings("fired", scheduled.job.?.route);
            try testing.expectEqual(@as(?i64, 30), scheduled.job.?.delay);
            try testing.expect(scheduled.job.?.deadline >= before + 30 and scheduled.job.?.deadline <= after + 30);

            // Nothing fires by itself, not even a job due every second.
            try io.sleep(.fromMilliseconds(1500), .awake);
            try testing.expectEqual(@as(usize, 0), seen.read("every"));
            try testing.expect(seen.read("fired").isUnset());

            // Firing it by its id runs it at once, on the harness's trace.
            const fire_id = CorrelationID.newSyntheticRoot(io, 0, CorrelationID.hash("harness:fire"));
            try testing.expectEqual(control.Outcome.ok, try h_.fire(scheduled.id, fire_id));
            try seen.waitFor("fired", 0);
            try testing.expect(seen.read("fired").sameTrace(fire_id));
            try testing.expect(seen.read("fired").isSynthetic());
            // It fired: it is gone.
            try testing.expectEqual(control.Outcome.@"unknown-event", try h_.fire(scheduled.id, fire_id));

            // A dynamic job cancelled before it fires: `scheduled`, then
            // `cancelled`, both on the scheduling event's trace.
            const cancel_id = CorrelationID.newSyntheticRoot(io, 0, CorrelationID.hash("harness:cancel"));
            try testing.expectEqual(control.Outcome.ok, try h_.tick("plan_cancel", cancel_id));
            const planned = try h_.announcement();
            defer planned.deinit(testing.allocator);
            try testing.expectEqual(cron.harness.Ops.scheduled, planned.op);
            try testing.expectEqual(@as(?i64, 60), planned.job.?.delay);
            const cancelled = try h_.announcement();
            defer cancelled.deinit(testing.allocator);
            try testing.expectEqual(cron.harness.Ops.cancelled, cancelled.op);
            try testing.expectEqualStrings(planned.id, cancelled.id);
            try testing.expect(cancelled.correlation.sameTrace(cancel_id));
            try testing.expectEqual(control.Outcome.@"unknown-event", try h_.fire(planned.id, cancel_id));

            try quit(h_);
        }
    };
    try run(&h, kwev_dir, Play);
    // The app is gone: its announcements end.
    try testing.expectError(error.EndOfStream, h.announcement());
}

test "test client: a full queue answers the harness backpressure, never a panic" {
    const io = testing.io;
    seen = .{};
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const kwev_dir = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(kwev_dir);
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    const Play = struct {
        fn play(h_: *Harness) !void {
            defer seen.release.set(io);
            const id = CorrelationID.newSyntheticRoot(io, 0, CorrelationID.hash("harness"));
            // The only consumer is held: nothing leaves the queue.
            try testing.expectEqual(control.Outcome.ok, try h_.tick("block", id));
            try seen.blocked.wait(io);
            var queued: usize = 0;
            const full = for (0..4096) |_| {
                switch (try h_.tick("tick", id)) {
                    .ok => queued += 1,
                    .backpressure => break true,
                    else => |o| {
                        std.log.err("tick: {t}", .{o});
                        return error.UnexpectedOutcome;
                    },
                }
            } else false;
            try testing.expect(full);
            // The server's queue holds 1024 events.
            try testing.expectEqual(@as(usize, 1024), queued);

            // Released, the consumer works through every queued tick.
            seen.release.set(io);
            try seen.waitFor("ticks", queued);
            try testing.expectEqual(control.Outcome.ok, try h_.tick("tick", id));
            try seen.waitFor("ticks", queued + 1);
            try quit(h_);
        }
    };
    try run(&h, kwev_dir, Play);
}
