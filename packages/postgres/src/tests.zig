//! Those that need a server run against `KW_POSTGRES_TEST`, as in
//! kw-orm-postgres, each in a database of its own: the pool's connections
//! can't be told to use a schema.

const std = @import("std");
const testing = std.testing;
const core = @import("kw-core");
const postgres = @import("driver.zig");

const orm = postgres.orm;
const Db = postgres.Db;
const MPMCQueue = core.queue.StaticStrict;

const Routes = struct {
    pub const T = orm.Table(.t, struct { id: orm.PK(u64), n: i64 });

    pub fn insert(ctx: struct { i64 }, db: *Db) !void {
        try orm.Query.insertInto(T).values(.{ .n = ctx[0] }).exec(db);
    }

    pub fn count(db: *Db) !i64 {
        return db.scalarInt("SELECT count(*) FROM t");
    }

    /// Forgets its transaction.
    pub fn careless(ctx: struct { i64 }, db: *Db) !void {
        try db.begin();
        try orm.Query.insertInto(T).values(.{ .n = ctx[0] }).exec(db);
    }

    pub fn slow(db: *Db) !i64 {
        return db.scalarInt("SELECT 7 FROM pg_sleep(0.5)");
    }
};

const Consumer = struct {
    pub const T = orm.External(.t, struct { n: i64 });
    pub fn sum(db: *Db) !i64 {
        return db.scalarInt("SELECT coalesce(sum(n), 0)::bigint FROM t");
    }
};

const Mistaken = struct {
    pub const T = orm.External(.t, struct { n: []const u8 });
    pub fn sum(_: *Db) void {}
};

fn Setup(comptime name: []const u8, comptime Container: type) type {
    const Built = postgres.Driver.new(.postgres).config("driver.postgres").listen(false).jobs(0).routes(postgres.From(Container)).build();
    return struct {
        const Driver = Built;
        const Registry = core.driver.Drivers.new().client(.{ .name = name }).registerHandler(Driver);
        const ET = Registry.EventList();
        const EV = Registry.EventValues();
        const Internal = Registry.Handlers(ET, EV)[0];
        const Handler = Registry.Handlers(ET, EV)[1];
        const Event = core.event.Event(ET, EV);
    };
}

const Owner = Setup("owner", Routes);

var persistent = core.mem.PersistentAllocator.init(std.testing.io, std.heap.page_allocator);
fn tagged() core.mem.TaggedAllocator {
    return persistent.suballocator("test") catch unreachable;
}

/// A database that is there for one test.
const Database = struct {
    admin: []const u8,
    url: []const u8,
    name: []const u8,

    fn init(comptime name: []const u8) !Database {
        const gpa = testing.allocator;
        const admin = testing.environ.getAlloc(gpa, "KW_POSTGRES_TEST") catch return error.SkipZigTest;
        errdefer gpa.free(admin);
        const base = admin[0 .. std.mem.findScalarLast(u8, admin, '/').? + 1];
        const res: Database = .{ .admin = admin, .url = try gpa.print("{s}{s}", .{ base, name }), .name = name };
        errdefer gpa.free(res.url);
        try res.sql("DROP DATABASE IF EXISTS " ++ name ++ " WITH (FORCE)");
        try res.sql("CREATE DATABASE " ++ name);
        return res;
    }

    fn sql(self: Database, text: []const u8) !void {
        const pool = try orm.pg.Pool.initUri(testing.io, testing.allocator, try std.Uri.parse(self.admin), .{ .size = 1 });
        defer pool.deinit();
        _ = try pool.exec(text, .{});
    }

    fn deinit(self: Database) void {
        var buf: [100]u8 = undefined;
        self.sql(std.fmt.bufPrint(&buf, "DROP DATABASE IF EXISTS {s} WITH (FORCE)", .{self.name}) catch unreachable) catch {};
        testing.allocator.free(self.admin);
        testing.allocator.free(self.url);
    }
};

/// What `callImmediate` needs around it.
const ImmediateCtx = struct {
    props: core.event.Properties = .{},
    io: std.Io = std.testing.io,
    persistent: core.mem.PersistentAllocator = .init(std.testing.io, std.testing.allocator),
    user: core.schema.UserInfo = .{ .hostname = "test", .username = "test", .id = "test", .allocator = std.testing.allocator },
    shim: core.scheduler.InternalSchedulerShim,

    pub fn routeAllocator(self: *@This()) !core.mem.TaggedAllocator {
        return self.persistent.suballocator("test:route");
    }
};

test "without a connection string: starts, and routes say so" {
    var conf: postgres.Config = .{};
    var h = try Owner.Handler.init(testing.io, &conf, tagged());
    defer h.deinit(testing.allocator);
    try testing.expect(!h.conn.connected());
    try testing.expectError(error.NotConnected, h.conn.lease());
    try testing.expectError(error.InvalidConnectionString, h.conn.connect("not a url"));
    try testing.expect(!h.conn.connected());
}

test "routes, records and the console" {
    const base: Database = try .init("kw_test_routes");
    defer base.deinit();
    var conf: postgres.Config = .{ .url = base.url };
    var h = try Owner.Handler.init(testing.io, &conf, tagged());
    defer h.deinit(testing.allocator);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ibuf: [32]Owner.Event = undefined;
    var iocc: [32]MPMCQueue(Owner.Event).Occupancy = undefined;
    var iq = MPMCQueue(Owner.Event).init(&ibuf, &iocc);
    var internal = Owner.Internal.init(testing.io);
    internal.bind(&iq);
    var ibridge = core.scheduler.SchedulerBridge(@TypeOf(internal.scheduler())){ .real = internal.scheduler() };
    var ctx: ImmediateCtx = .{ .shim = ibridge.toShim() };
    defer ctx.persistent.deinit();
    var hub_owner = core.mem.PersistentAllocator.init(testing.io, arena);
    var hub = core.deps.DependencyContainer(struct {}).newBlank(testing.io, Owner.Registry, try hub_owner.suballocator("test")).static(.all, &ctx);
    var inj = try hub.compile(.postgres, .scoped, arena);
    try hub.prepare(&inj, .postgres, .scoped, arena);
    try hub.actualize(.postgres, .scoped, &inj);
    defer while (iq.tryPop(testing.io, std.time.ns_per_ms)) |w| {
        const payload = w.event_data.internal.record;
        payload.allocator.destroy(@as(*Owner.Event, @ptrCast(@alignCast(payload.ptr))));
    };

    const s = h.scheduler();
    try s.callImmediate(.insert, .{42}, &inj);
    try testing.expectEqual(1, try s.callImmediate(.count, .{}, &inj));
    const w = try iq.pop(testing.io);
    const payload = w.event_data.internal.record;
    const carried: *Owner.Event = @ptrCast(@alignCast(payload.ptr));
    defer payload.allocator.destroy(carried);
    try testing.expectEqual(
        comptime core.correlation.CorrelationID.opHash("owner", "postgres", "insert"),
        carried.properties.correlation_id.root_op_id,
    );

    // What a route leaves open doesn't reach the next one, however often.
    for (0..conf.pool_size + 2) |_| try s.callImmediate(.careless, .{1}, &inj);
    try testing.expectEqual(1, try s.callImmediate(.count, .{}, &inj));

    var bridge = postgres.DbBridge(@TypeOf(s)){ .real = s };
    const shim = bridge.toShim();
    try testing.expectEqualStrings("1", (try shim.runNamed("count", &.{}, &inj, arena)).output);
    const cells = try shim.query(
        \\SELECT 1::int2 AS a, 'x' AS b, NULL::int AS c, true AS d, 0.5::float8 AS e, 'epoch'::timestamptz AS f,
        \\  '0190163d-8694-739b-aea5-966c26f8ad91'::uuid AS g, '{"a":1}'::jsonb AS h, 12.5::numeric AS i
    , arena);
    try testing.expectEqual(null, cells.err);
    try testing.expectEqualStrings("b", cells.columns[1]);
    for ([_][]const u8{ "1", "x", "NULL", "true", "0.5", "1970-01-01 00:00:00.000000Z", "0190163d-8694-739b-aea5-966c26f8ad91", "{\"a\": 1}", "12.5" }, cells.rows[0]) |want, got| {
        try testing.expectEqualStrings(want, got);
    }
    try testing.expectEqual(1, (try shim.query("UPDATE t SET n = 5", arena)).affected);
    const long = try shim.query("SELECT generate_series(1, 2000)", arena);
    try testing.expect(long.truncated and long.rows.len == 500);
    try testing.expect(std.mem.find(u8, (try shim.query("SELEC 1", arena)).err.?, "syntax error") != null);
    try testing.expect((try shim.query("DELETE FROM t; DROP TABLE t", arena)).err != null);
    try testing.expectEqual(1, try s.callImmediate(.count, .{}, &inj));
}

fn slowly(conn: *postgres.Connection, res: *anyerror!i64) void {
    res.* = blk: {
        var lease = conn.lease() catch |e| break :blk e;
        defer lease.release();
        break :blk Routes.slow(lease.db());
    };
}

test "connecting later, and again while a route runs" {
    const base: Database = try .init("kw_test_later");
    defer base.deinit();
    var conf: postgres.Config = .{ .pool_size = 2 };
    var h = try Owner.Handler.init(testing.io, &conf, tagged());
    defer h.deinit(testing.allocator);
    try h.conn.connect(base.url);
    {
        var lease = try h.conn.lease();
        defer lease.release();
        try Routes.insert(.{1}, lease.db());
    }
    var res: anyerror!i64 = error.NotRun;
    const t = try std.Thread.spawn(.{}, slowly, .{ &h.conn, &res });
    try testing.io.sleep(.fromMilliseconds(100), .awake);
    try h.conn.connect(base.url);
    t.join();
    try testing.expectEqual(7, try res);
    var lease = try h.conn.lease();
    defer lease.release();
    try testing.expectEqual(1, try Routes.count(lease.db()));
}

test "a table of another application" {
    const base: Database = try .init("kw_test_external");
    defer base.deinit();
    var conf: postgres.Config = .{};
    const C = Setup("consumer", Consumer);
    var consumer = try C.Handler.init(testing.io, &conf, tagged());
    defer consumer.deinit(testing.allocator);
    // Before its owner was there.
    try testing.expectError(error.ExternalTableMismatch, consumer.conn.connect(base.url));

    var owner = try Owner.Handler.init(testing.io, &conf, tagged());
    defer owner.deinit(testing.allocator);
    try owner.conn.connect(base.url);
    {
        var lease = try owner.conn.lease();
        defer lease.release();
        try Routes.insert(.{20}, lease.db());
        try Routes.insert(.{22}, lease.db());
    }
    try consumer.conn.connect(base.url);
    var lease = try consumer.conn.lease();
    defer lease.release();
    try testing.expectEqual(42, try Consumer.sum(lease.db()));
    // A database without the table: what works stays.
    try testing.expectError(error.ExternalTableMismatch, consumer.conn.connect(base.admin));
    var again = try consumer.conn.lease();
    defer again.release();
    try testing.expectEqual(42, try Consumer.sum(again.db()));

    var mistaken = try Setup("mistaken", Mistaken).Handler.init(testing.io, &conf, tagged());
    defer mistaken.deinit(testing.allocator);
    try testing.expectError(error.ExternalTableMismatch, mistaken.conn.connect(base.url));

    // It isn't in what the consumer would create or migrate.
    const Built = C.Driver(100);
    try testing.expectEqualStrings("", Built.schema_sql);
    try testing.expectEqualStrings("", Built.candidate_up);
}
