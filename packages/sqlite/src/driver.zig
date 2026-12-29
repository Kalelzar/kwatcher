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

//! kw-sqlite — the sqlite database driver: kw-sql on `kw-orm-sqlite`.
//!
//! `.config("driver.sqlite")` names the config path holding the database file
//! location. The driver opens ONE connection at init — the vendored sqlite3 is
//! compiled THREADSAFE=1 (serialized), so sharing it across the server's
//! consumer workers is safe; long-running route transactions will serialize all
//! sqlite routes, and none may open one that other routes' statements could
//! land in.

const std = @import("std");
const metac = @import("kw-core").meta;
const PersistentAllocator = @import("kw-core").mem.PersistentAllocator;
const TaggedAllocator = @import("kw-core").mem.TaggedAllocator;

const dep = @import("kw-core").deps;
const server = @import("kw-core");
const Event = @import("kw-core").event.Event;
const EventProperties = @import("kw-core").event.Properties;

const meta = @import("kw-core").meta;
const shared = @import("kw-core").shared;
const MPMCQueue = @import("kw-core").queue.StaticStrict;

const kw_sql = @import("kw-sql");

/// The ORM this driver fronts. The full surface (Table/PK/FK, the query
/// builder, the IR) lives there; only the connection type is lifted out
/// because every route signature names it.
pub const orm = @import("kw-orm-sqlite");
pub const Db = orm.Db;

pub const kind = .sqlite;

pub const Config = struct {
    /// Database file path (":memory:" allowed).
    path: []const u8 = "kwatcher.db",
};

const Backend = struct {
    pub const kind = .sqlite;
    pub const orm = @import("kw-orm-sqlite");
    pub const Config = @import("driver.zig").Config;
    pub const rawQuery = rawQueryAs;

    /// The one connection, which everybody uses at once.
    pub const Connection = struct {
        db: Db,

        pub fn init(io: std.Io, conf: *Backend.Config, allocator: std.mem.Allocator, plan: Sql.Plan) !Connection {
            const path_z = try allocator.dupeSentinel(u8, conf.path, 0);
            defer allocator.free(path_z);
            var db = try Db.open(path_z);
            errdefer db.close();
            // The file is the application's own, so its migrations carry no name.
            var own = plan;
            own.owner = "";
            try own.apply(io, &db, allocator);
            return .{ .db = db };
        }

        pub fn deinit(self: *Connection) void {
            self.db.close();
        }

        pub const Lease = struct {
            conn: *Connection,

            pub fn db(self: *Lease) *Db {
                return &self.conn.db;
            }

            pub fn release(_: *Lease) void {}
        };

        pub fn lease(self: *Connection) !Lease {
            return .{ .conn = self };
        }
    };
};

const Sql = kw_sql.SqlDriver(Backend);
pub const CallCtx = Sql.CallCtx;
pub const Driver = Sql.Driver;
pub const TableCarrier = Sql.TableCarrier;
pub const MigrationSource = Sql.MigrationSource;
pub const Migrations = Sql.Migrations;
pub const DriverBuilder = Sql.DriverBuilder;
pub const From = Sql.From;
pub const CapabilityType = Sql.CapabilityType;
pub const Capability = Sql.Capability;
pub const Meta = Sql.Meta;
pub const RouteBase = Sql.RouteBase;
pub const RouteParser = Sql.RouteParser;
pub const QueryResult = Sql.QueryResult;
pub const RunResult = Sql.RunResult;
pub const DbShim = Sql.DbShim;
pub const DbBridge = Sql.DbBridge;
pub const BridgeShimCtx = Sql.BridgeShimCtx;
pub const defaultFor = Sql.defaultFor;

const isTableCarrier = Sql.isTableCarrier;
const convertArg = Sql.convertArg;

pub fn rawQuery(db: *Db, sql: []const u8, arena: std.mem.Allocator) !QueryResult {
    return rawQueryAs(QueryResult, Sql.max_console_rows, db, sql, arena);
}

/// Executes one SQL statement against the given connection and renders the
/// full result as arena-owned strings. Only the FIRST statement of `sql`
/// runs — sqlite's prepare discards everything after the first ';'. SQL-level
/// failures come back in `.err`; error returns are allocation failures only.
fn rawQueryAs(comptime Result: type, comptime max_rows: usize, db: *Db, sql: []const u8, arena: std.mem.Allocator) !Result {
    var stmt = db.conn.prepare(sql) catch {
        return .{ .err = try arena.dupe(u8, std.mem.span(db.conn.lastError())) };
    };
    defer stmt.deinit();

    var columns: []const []const u8 = &.{};
    var rows: std.ArrayList([]const []const u8) = .empty;
    var truncated = false;
    while (true) {
        const has_row = stmt.step() catch {
            return .{
                .columns = columns,
                .rows = rows.items,
                .err = try arena.dupe(u8, std.mem.span(db.conn.lastError())),
            };
        };
        if (!has_row) break;
        if (columns.len == 0) {
            // zqlite's columnCount wraps sqlite3_data_count, which is only
            // valid while the statement sits on a row — read the header here,
            // not after prepare.
            const ncols: usize = @intCast(@max(0, stmt.columnCount()));
            const cols = try arena.alloc([]const u8, ncols);
            for (cols, 0..) |*col, i| col.* = try arena.dupe(u8, std.mem.span(stmt.columnName(i)));
            columns = cols;
        }
        if (rows.items.len >= max_rows) {
            truncated = true;
            break;
        }
        const cells = try arena.alloc([]const u8, columns.len);
        for (cells, 0..) |*cell, i| cell.* = switch (stmt.columnType(i)) {
            .null => "NULL",
            .int => try arena.print("{d}", .{stmt.int(i)}),
            .float => try arena.print("{d}", .{stmt.float(i)}),
            // Text is only valid until the next step: copy now.
            .text => try arena.dupe(u8, stmt.text(i)),
            .blob => try arena.print("<blob {d} B>", .{stmt.columnBytes(i)}),
            .unknown => "?",
        };
        try rows.append(arena, cells);
    }

    return .{
        .columns = columns,
        .rows = rows.items,
        .truncated = truncated,
        // A row-returning statement that yielded zero rows lands here too
        // (no row, so no header was readable) — gate the affected count on
        // the statement's first keyword so an empty SELECT doesn't report a
        // stale connection-global change count.
        .affected = if (rows.items.len == 0 and !returnsRows(sql))
            @as(i64, @intCast(db.conn.changes()))
        else
            null,
    };
}

/// Whether the statement's first keyword marks it row-returning. Only used to
/// suppress the misleading affected-count on empty result sets; DML with a
/// RETURNING clause is handled naturally by its rows.
fn returnsRows(sql: []const u8) bool {
    const t = std.mem.trimStart(u8, sql, " \t\r\n(");
    inline for (.{ "SELECT", "WITH", "VALUES", "PRAGMA", "EXPLAIN" }) |kw| {
        if (std.ascii.startsWithIgnoreCase(t, kw)) return true;
    }
    return false;
}

comptime {
    const Drv = Driver
        .new(.sqlite)
        .config("driver.sqlite")
        .listen(false)
        .jobs(0)
        .routes(&.{})
        .build();

    @import("kw-core").driver.AssertDriver(Drv, .sqlite);
}

// Test fixtures — shared by the comptime instantiation block and the runtime
// tests below.
const TestRoutes = struct {
    pub const T = orm.Table(.t, struct {
        // Also exercises the table-level constraint flowing through the
        // driver's schema/candidate pipeline.
        pub const constraints = .{
            .unique = .{.{ .id, .n }},
        };
        id: orm.PK(u64),
        n: i64,
    });

    /// Must be skipped by From: pub type, but not a table.
    pub const NotATable = struct { x: u8 };

    pub fn simple(db: *Db) void {
        _ = db;
    }

    pub fn insert(ctx: struct { i64 }, db: *Db) !void {
        try db.conn.exec("INSERT INTO t (n) VALUES (?1)", .{ctx[0]});
    }

    pub fn withDI(ctx: struct { i64 }, db: *Db, dependency: i64) void {
        _ = ctx;
        _ = db;
        _ = dependency;
    }

    pub fn count(db: *Db) !i64 {
        return db.scalarInt("SELECT COUNT(*) FROM t");
    }

    /// Composite call-context element: reachable from the shim via JSON text.
    pub fn insertRecord(ctx: struct { struct { n: i64 } }, db: *Db) !void {
        try db.conn.exec("INSERT INTO t (n) VALUES (?1)", .{ctx[0].n});
    }
};

const TestDriver = Driver
    .new(.sqlite)
    .config("driver.sqlite")
    .listen(false)
    .jobs(0)
    .routes(From(TestRoutes))
    .build();

// Ref all decls
comptime {
    const core = @import("kw-core");

    const Rts = From(TestRoutes);

    // Find a real route: table carriers share the slice.
    const R1 = blk: {
        for (Rts) |R| {
            if (!isTableCarrier(R)) break :blk R;
        }
        unreachable;
    };
    R1.requires(.name);
    if (R1.satisfies(.nothing)) @compileError("BUG: Incorrect constraint return");
    const R2 = R1.mod(.{ .name = "new" });
    if (!std.mem.eql(u8, R2.query(.name), "new")) @compileError("BUG: Wrong name - " ++ R2.query(.name));

    const Ds = core.driver.Drivers.new().client(.{ .name = "test" }).registerHandler(TestDriver);

    const ET = Ds.EventList();
    const EV = Ds.EventValues();
    const E = Event(ET, EV);

    _ = Ds.Handlers(ET, EV)[1];
    const Sch = Ds.SchedulerMap();
    _ = Sch(.sqlite);

    _ = E;
}

const TestRegistry = @import("kw-core").driver.Drivers.new().client(.{ .name = "test" }).registerHandler(TestDriver);
const TestET = TestRegistry.EventList();
const TestEV = TestRegistry.EventValues();
const TestHandler = TestRegistry.Handlers(TestET, TestEV)[1];
const TestEvent = Event(TestET, TestEV);

const EmptyEmbedded = struct {
    pub const Migration = struct { version: []const u8, up: []const u8, down: []const u8 };
    pub const all = [_]Migration{};
};

const TestMigDriver = Driver
    .new(.sqlite)
    .config("driver.sqlite")
    .listen(false)
    .jobs(0)
    .routes(From(TestRoutes) ++ Migrations(.{ .tables = &.{} }, EmptyEmbedded))
    .build();

const TestMigRegistry = @import("kw-core").driver.Drivers.new().client(.{ .name = "test" }).registerHandler(TestMigDriver);
const TestMigHandler = TestMigRegistry.Handlers(TestMigRegistry.EventList(), TestMigRegistry.EventValues())[1];

test "MigrationSource carrier is partitioned out and publishes decls" {
    const Built = TestMigDriver(100);
    // The carrier is invisible to routing: same routes/tables as TestDriver.
    try std.testing.expectEqual(1, Built.tables.len);
    try std.testing.expectEqual(5, metac.enumFields(Built.RouteKeys).len);
    try std.testing.expect(Built.migration_source != null);
    try std.testing.expectEqual(0, Built.committed_migrations.len);
    // Empty snapshot -> the candidate is the full schema create.
    try std.testing.expect(std.mem.find(u8, Built.candidate_up, "CREATE TABLE IF NOT EXISTS t(") != null);
    try std.testing.expect(std.mem.find(u8, Built.candidate_down, "DROP TABLE t") != null);
    // The table-level constraint made it into the candidate DDL.
    try std.testing.expect(std.mem.find(u8, Built.candidate_up, ",UNIQUE(id,n)") != null);
    // The legacy driver publishes no source and an equivalent candidate.
    try std.testing.expect(TestDriver(100).migration_source == null);
}

const ManyTables = struct {
    pub const A = orm.Table(.a, struct { id: orm.PK(u64), a: []const u8, b: ?[]const u8, c: i64, d: ?i64, e: bool });
    pub const B = orm.Table(.b, struct { id: orm.PK(u64), up: orm.FK(A, u64), other: orm.FK(A, u64), a: []const u8, b: ?[]const u8, c: i64, d: ?i64, e: bool });
    pub const C = orm.Table(.c, struct { id: orm.PK(u64), up: orm.FK(B, u64), other: orm.FK(A, u64), a: []const u8, b: ?[]const u8, c: i64, d: ?i64, e: bool });
    pub const D = orm.Table(.d, struct { id: orm.PK(u64), up: orm.FK(C, u64), other: orm.FK(A, u64), a: []const u8, b: ?[]const u8, c: i64, d: ?i64, e: bool });
    pub const E = orm.Table(.e, struct { id: orm.PK(u64), up: orm.FK(D, u64), other: orm.FK(A, u64), a: []const u8, b: ?[]const u8, c: i64, d: ?i64, e: bool });
    pub const F = orm.Table(.f, struct { id: orm.PK(u64), up: orm.FK(E, u64), other: orm.FK(A, u64), a: []const u8, b: ?[]const u8, c: i64, d: ?i64, e: bool });
    pub const G = orm.Table(.g, struct { id: orm.PK(u64), up: orm.FK(F, u64), other: orm.FK(A, u64), a: []const u8, b: ?[]const u8, c: i64, d: ?i64, e: bool });
    pub const H = orm.Table(.h, struct { id: orm.PK(u64), up: orm.FK(G, u64), other: orm.FK(A, u64), a: []const u8, b: ?[]const u8, c: i64, d: ?i64, e: bool });
    pub const I = orm.Table(.i, struct { id: orm.PK(u64), up: orm.FK(H, u64), other: orm.FK(A, u64), a: []const u8, b: ?[]const u8, c: i64, d: ?i64, e: bool });
    pub const J = orm.Table(.j, struct { id: orm.PK(u64), up: orm.FK(I, u64), other: orm.FK(A, u64), a: []const u8, b: ?[]const u8, c: i64, d: ?i64, e: bool });
    pub const K = orm.Table(.k, struct { id: orm.PK(u64), up: orm.FK(J, u64), other: orm.FK(A, u64), a: []const u8, b: ?[]const u8, c: i64, d: ?i64, e: bool });
    pub const L = orm.Table(.l, struct { id: orm.PK(u64), up: orm.FK(K, u64), other: orm.FK(A, u64), a: []const u8, b: ?[]const u8, c: i64, d: ?i64, e: bool });
    pub const M = orm.Table(.m, struct { id: orm.PK(u64), up: orm.FK(L, u64), other: orm.FK(A, u64), a: []const u8, b: ?[]const u8, c: i64, d: ?i64, e: bool });
    pub const N = orm.Table(.n, struct { id: orm.PK(u64), up: orm.FK(M, u64), other: orm.FK(A, u64), a: []const u8, b: ?[]const u8, c: i64, d: ?i64, e: bool });
    pub const O = orm.Table(.o, struct { id: orm.PK(u64), up: orm.FK(N, u64), other: orm.FK(A, u64), a: []const u8, b: ?[]const u8, c: i64, d: ?i64, e: bool });
    pub const P = orm.Table(.p, struct { id: orm.PK(u64), up: orm.FK(O, u64), other: orm.FK(A, u64), a: []const u8, b: ?[]const u8, c: i64, d: ?i64, e: bool });
};

const ManyTablesDriver = Driver.new(.sqlite).config("driver.sqlite").listen(false).jobs(0).routes(From(ManyTables)).build();

test "a schema of many linked tables fits the comptime quota" {
    const Built = ManyTablesDriver(100);
    try std.testing.expectEqual(16, Built.tables.len);
    try std.testing.expectEqual(16, Built.schema.tables.len);
    try std.testing.expectEqual(16, std.mem.count(u8, Built.schema_sql, "CREATE TABLE"));
    try std.testing.expectEqual(16, std.mem.count(u8, Built.candidate_up, "CREATE TABLE"));
}

test "init with a MigrationSource runs the runner instead of auto-migrate" {
    var conf: Config = .{ .path = ":memory:" };
    var h = try TestMigHandler.init(std.testing.io, &conf, testTagged());
    defer h.deinit(std.testing.allocator);

    // The candidate (full create) was applied and recorded.
    try h.conn.db.exec("INSERT INTO t (n) VALUES (5)");
    try std.testing.expectEqual(@as(i64, 1), try h.conn.db.scalarInt("SELECT COUNT(*) FROM _db_migrations WHERE version = '_candidate'"));
    try std.testing.expectEqual(@as(i64, 1), try h.conn.db.scalarInt("SELECT COUNT(*) FROM t"));
}

test "From partitions tables from routes" {
    const Built = TestDriver(100);
    try std.testing.expectEqual(1, Built.tables.len);
    try std.testing.expect(Built.tables[0] == TestRoutes.T);
    // simple, insert, withDI, count, insertRecord — NotATable produced nothing.
    try std.testing.expectEqual(5, metac.enumFields(Built.RouteKeys).len);
}

const InternalTestHandler = TestRegistry.Handlers(TestET, TestEV)[0];

var test_persistent = server.mem.PersistentAllocator.init(std.testing.io, std.heap.page_allocator);
fn testTagged() TaggedAllocator {
    return test_persistent.suballocator("test") catch unreachable;
}

/// Minimal injector context for the immediate paths: props (stamping),
/// allocator + internal scheduler shim (the `.record` relay), and UserInfo
/// so stampOp's user probe doesn't log a missing-dependency error.
const ImmediateTestCtx = struct {
    props: EventProperties = .{},
    io: std.Io = std.testing.io,
    persistent: server.mem.PersistentAllocator = .init(std.testing.io, std.testing.allocator),
    user: server.schema.UserInfo = .{
        .hostname = "test",
        .username = "test",
        .id = "test",
        .allocator = std.testing.allocator,
    },
    shim: server.scheduler.InternalSchedulerShim,

    pub fn routeAllocator(self: *@This()) !TaggedAllocator {
        return self.persistent.suballocator("test:route");
    }
};

test "init migrates the collected tables and callImmediate hits the db" {
    var conf: Config = .{ .path = ":memory:" };
    var h = try TestHandler.init(std.testing.io, &conf, testTagged());
    defer h.deinit(std.testing.allocator);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ibuf: [8]TestEvent = undefined;
    var iocc: [8]MPMCQueue(TestEvent).Occupancy = undefined;
    var iq = MPMCQueue(TestEvent).init(&ibuf, &iocc);
    var internal = InternalTestHandler.init(std.testing.io);
    internal.bind(&iq);
    var bridge = server.scheduler.SchedulerBridge(@TypeOf(internal.scheduler())){ .real = internal.scheduler() };
    var ctx = ImmediateTestCtx{ .shim = bridge.toShim() };
    defer ctx.persistent.deinit();
    var hub_owner = server.mem.PersistentAllocator.init(std.testing.io, arena);
    var hub = dep.DependencyContainer(struct {}).newBlank(std.testing.io, TestRegistry, try hub_owner.suballocator("test")).static(.all, &ctx);
    var inj = try hub.compile(.sqlite, .scoped, arena);
    try hub.prepare(&inj, .sqlite, .scoped, arena);
    try hub.actualize(.sqlite, .scoped, &inj);

    try h.scheduler().callImmediate(.insert, .{42}, &inj);
    try h.scheduler().callImmediate(.insert, .{7}, &inj);
    // A result-returning route hands its value back through callImmediate.
    try std.testing.expectEqual(@as(i64, 2), try h.scheduler().callImmediate(.count, .{}, &inj));

    // Each immediate call relayed a `.record` wrapping the queued-shape
    // `.call` event, stamped as a fresh root of ITS route.
    inline for (.{ "insert", "insert", "count" }) |id| {
        const w = try iq.pop(std.testing.io);
        try std.testing.expectEqual(@field(TestET, "record"), w.event_type);
        const payload = w.event_data.internal.record;
        const carried: *TestEvent = @ptrCast(@alignCast(payload.ptr));
        defer payload.allocator.destroy(carried);
        try std.testing.expectEqual(@field(TestET, "sqlite_call"), carried.event_type);
        const op = comptime server.correlation.CorrelationID.opHash("test", "sqlite", id);
        try std.testing.expectEqual(op, carried.properties.correlation_id.root_op_id);
        try std.testing.expectEqual(@as(u24, 0), carried.properties.correlation_id.parent_span_id);
    }
    try std.testing.expect(iq.empty());
    // The caller's own correlation is untouched by the immediate hops.
    try std.testing.expect(ctx.props.correlation_id.isUnset());

    var q = orm.Query
        .from(.t, TestRoutes.T)
        .select(.{ .t = .{ .n = .n } })
        .orderby(.n, .asc);
    defer q.deinit(std.testing.allocator);
    const r1 = (try q.next(&h.conn.db, std.testing.allocator)).?;
    try std.testing.expectEqual(@as(i64, 7), r1.n);
    const r2 = (try q.next(&h.conn.db, std.testing.allocator)).?;
    try std.testing.expectEqual(@as(i64, 42), r2.n);
    try std.testing.expect((try q.next(&h.conn.db, std.testing.allocator)) == null);
}

const RedactedTestRoutes = struct {
    pub const T = TestRoutes.T;

    pub fn login(ctx: struct { []const u8, server.Redacted([]const u8) }, db: *Db) !void {
        try db.conn.exec("INSERT INTO t (n) VALUES (?1)", .{@as(i64, @intCast(ctx[1].value.len))});
    }
};

const RedactedTestDriver = Driver
    .new(.sqlite)
    .config("driver.sqlite")
    .listen(false)
    .jobs(0)
    .routes(From(RedactedTestRoutes))
    .build();

const RedactedTestRegistry = @import("kw-core").driver.Drivers.new().client(.{ .name = "test" }).registerHandler(RedactedTestDriver);
const RedactedTestET = RedactedTestRegistry.EventList();
const RedactedTestEV = RedactedTestRegistry.EventValues();
const RedactedTestInternal = RedactedTestRegistry.Handlers(RedactedTestET, RedactedTestEV)[0];
const RedactedTestHandler = RedactedTestRegistry.Handlers(RedactedTestET, RedactedTestEV)[1];
const RedactedTestEvent = Event(RedactedTestET, RedactedTestEV);

const redacted_marker = "MARKER-DO-NOT-RECORD-7f3a";

test "callImmediate: a Redacted route argument reaches the record as {len,blake3}, not content" {
    var conf: Config = .{ .path = ":memory:" };
    var h = try RedactedTestHandler.init(std.testing.io, &conf, testTagged());
    defer h.deinit(std.testing.allocator);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ibuf: [4]RedactedTestEvent = undefined;
    var iocc: [4]MPMCQueue(RedactedTestEvent).Occupancy = undefined;
    var iq = MPMCQueue(RedactedTestEvent).init(&ibuf, &iocc);
    var internal = RedactedTestInternal.init(std.testing.io);
    internal.bind(&iq);
    var bridge = server.scheduler.SchedulerBridge(@TypeOf(internal.scheduler())){ .real = internal.scheduler() };
    var ctx = ImmediateTestCtx{ .shim = bridge.toShim() };
    defer ctx.persistent.deinit();
    var hub_owner = server.mem.PersistentAllocator.init(std.testing.io, arena);
    var hub = dep.DependencyContainer(struct {}).newBlank(std.testing.io, RedactedTestRegistry, try hub_owner.suballocator("test")).static(.all, &ctx);
    var inj = try hub.compile(.sqlite, .scoped, arena);
    try hub.prepare(&inj, .sqlite, .scoped, arena);
    try hub.actualize(.sqlite, .scoped, &inj);

    try h.scheduler().callImmediate(.login, .{ "alice", .init(redacted_marker) }, &inj);
    try std.testing.expectEqual(@as(i64, redacted_marker.len), try h.conn.db.scalarInt("SELECT n FROM t"));
    const w = try iq.pop(std.testing.io);
    try std.testing.expectEqual(@field(RedactedTestET, "record"), w.event_type);
    const payload = w.event_data.internal.record;
    const carried: *RedactedTestEvent = @ptrCast(@alignCast(payload.ptr));
    defer payload.allocator.destroy(carried);
    try std.testing.expectEqual(@field(RedactedTestET, "sqlite_call"), carried.event_type);
    try std.testing.expect(iq.empty());
    const call_payload = @field(carried.event_data, "sqlite").call;
    try std.testing.expect(server.redact.containsRedacted(@TypeOf(call_payload)));
    var buf: [512]u8 = undefined;
    var wr = std.Io.Writer.fixed(&buf);
    try server.redact.serialize(call_payload, .{ .whitespace = false, .emit_default_optional_fields = false }, &wr);
    const data = wr.buffered();

    var digest: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(redacted_marker, &digest, .{});
    var expected_buf: [256]u8 = undefined;
    const expected = try std.fmt.bufPrint(
        &expected_buf,
        ".{{.login=.{{\"alice\",.{{.len={d},.blake3=\"{s}\"}}}}}}",
        .{ redacted_marker.len, &std.fmt.bytesToHex(digest, .lower) },
    );
    try std.testing.expectEqualStrings(expected, data);
    try std.testing.expect(std.mem.find(u8, data, redacted_marker) == null);
    try std.testing.expect(std.mem.find(u8, data, "\"alice\"") != null);

    const op = comptime server.correlation.CorrelationID.opHash("test", "sqlite", "login");
    try std.testing.expectEqual(op, carried.properties.correlation_id.root_op_id);
}

test "callImmediate: the record keeps its own copy of the arguments" {
    var conf: Config = .{ .path = ":memory:" };
    var h = try RedactedTestHandler.init(std.testing.io, &conf, testTagged());
    defer h.deinit(std.testing.allocator);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ibuf: [4]RedactedTestEvent = undefined;
    var iocc: [4]MPMCQueue(RedactedTestEvent).Occupancy = undefined;
    var iq = MPMCQueue(RedactedTestEvent).init(&ibuf, &iocc);
    var internal = RedactedTestInternal.init(std.testing.io);
    internal.bind(&iq);
    var bridge = server.scheduler.SchedulerBridge(@TypeOf(internal.scheduler())){ .real = internal.scheduler() };
    var ctx = ImmediateTestCtx{ .shim = bridge.toShim() };
    defer ctx.persistent.deinit();
    var hub_owner = server.mem.PersistentAllocator.init(std.testing.io, arena);
    var hub = dep.DependencyContainer(struct {}).newBlank(std.testing.io, RedactedTestRegistry, try hub_owner.suballocator("test")).static(.all, &ctx);
    var inj = try hub.compile(.sqlite, .scoped, arena);
    try hub.prepare(&inj, .sqlite, .scoped, arena);
    try hub.actualize(.sqlite, .scoped, &inj);

    // What a request's arena becomes once the request is over, which can be
    // before the recorder gets to the record.
    var name = "alice".*;
    try h.scheduler().callImmediate(.login, .{ &name, .init(redacted_marker) }, &inj);
    @memset(&name, 'x');

    const w = try iq.pop(std.testing.io);
    const payload = w.event_data.internal.record;
    const carried: *RedactedTestEvent = @ptrCast(@alignCast(payload.ptr));
    defer payload.allocator.destroy(carried);
    try std.testing.expectEqualStrings("alice", @field(carried.event_data, "sqlite").call.login[0]);

    // A route that fails is recorded as well.
    try h.conn.db.exec("DROP TABLE t");
    var other = "bob".*;
    const failed = h.scheduler().callImmediate(.login, .{ &other, .init(redacted_marker) }, &inj);
    try std.testing.expect(std.meta.isError(failed));
    @memset(&other, 'x');
    const w2 = try iq.pop(std.testing.io);
    const payload2 = w2.event_data.internal.record;
    const carried2: *RedactedTestEvent = @ptrCast(@alignCast(payload2.ptr));
    defer payload2.allocator.destroy(carried2);
    try std.testing.expectEqualStrings("bob", @field(carried2.event_data, "sqlite").call.login[0]);
    try std.testing.expect(carried2.properties.err != null);
    try std.testing.expect(carried2.properties.timing.durationUs() != null);
    // Neither call queued, and the caller's own event is none the wiser.
    try std.testing.expectEqual(null, carried2.properties.timing.waitUs());
    try std.testing.expectEqual(null, carried.properties.err);
    try std.testing.expectEqual(null, ctx.props.err);
    try std.testing.expectEqual(null, ctx.props.timing.picked_up);
}

test "callLater builds the event without queueing" {
    var conf: Config = .{ .path = ":memory:" };
    var h = try TestHandler.init(std.testing.io, &conf, testTagged());
    defer h.deinit(std.testing.allocator);

    const ev = try h.scheduler().callLater(.{ .insert = .{1} }, .{});
    try std.testing.expectEqual(@field(TestET, "sqlite_call"), ev.event_type);
    const data = @field(ev.event_data, "sqlite");
    try std.testing.expectEqual(@as(i64, 1), data.call.insert[0]);
}

test "rawQuery renders SELECT rows, DML affected count, and errors" {
    var conf: Config = .{ .path = ":memory:" };
    var h = try TestHandler.init(std.testing.io, &conf, testTagged());
    defer h.deinit(std.testing.allocator);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try h.conn.db.exec("INSERT INTO t (n) VALUES (5)");
    try h.conn.db.exec("INSERT INTO t (n) VALUES (7)");

    const sel = try rawQuery(&h.conn.db, "SELECT n FROM t ORDER BY n", arena);
    try std.testing.expect(sel.err == null);
    try std.testing.expectEqual(1, sel.columns.len);
    try std.testing.expectEqualStrings("n", sel.columns[0]);
    try std.testing.expectEqual(2, sel.rows.len);
    try std.testing.expectEqualStrings("5", sel.rows[0][0]);
    try std.testing.expectEqualStrings("7", sel.rows[1][0]);
    try std.testing.expect(sel.affected == null);

    const dml = try rawQuery(&h.conn.db, "DELETE FROM t WHERE n = 5", arena);
    try std.testing.expect(dml.err == null);
    try std.testing.expectEqual(0, dml.columns.len);
    try std.testing.expectEqual(@as(?i64, 1), dml.affected);

    // Empty result set: no header is readable, but it must not report a
    // stale affected count either.
    const empty = try rawQuery(&h.conn.db, "SELECT n FROM t WHERE n = 999", arena);
    try std.testing.expect(empty.err == null);
    try std.testing.expectEqual(0, empty.rows.len);
    try std.testing.expect(empty.affected == null);

    const bad = try rawQuery(&h.conn.db, "SELEC 1", arena);
    try std.testing.expect(bad.err != null);
}

test "DbShim runs named routes with string args and arbitrary SQL" {
    var conf: Config = .{ .path = ":memory:" };
    var h = try TestHandler.init(std.testing.io, &conf, testTagged());
    defer h.deinit(std.testing.allocator);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The immediate path underneath stamps + relays records, so it needs a
    // real (if minimal) injector.
    var ibuf: [8]TestEvent = undefined;
    var iocc: [8]MPMCQueue(TestEvent).Occupancy = undefined;
    var iq = MPMCQueue(TestEvent).init(&ibuf, &iocc);
    var internal = InternalTestHandler.init(std.testing.io);
    internal.bind(&iq);
    var ibridge = server.scheduler.SchedulerBridge(@TypeOf(internal.scheduler())){ .real = internal.scheduler() };
    var ctx = ImmediateTestCtx{ .shim = ibridge.toShim() };
    defer ctx.persistent.deinit();
    var hub_owner = server.mem.PersistentAllocator.init(std.testing.io, arena);
    var hub = dep.DependencyContainer(struct {}).newBlank(std.testing.io, TestRegistry, try hub_owner.suballocator("test")).static(.all, &ctx);
    var inj = try hub.compile(.sqlite, .scoped, arena);
    try hub.prepare(&inj, .sqlite, .scoped, arena);
    try hub.actualize(.sqlite, .scoped, &inj);

    var bridge = DbBridge(@TypeOf(h.scheduler())){ .real = h.scheduler() };
    const shim = bridge.toShim();
    // Successful runs relay `.record`s onto the internal queue; free them.
    defer while (iq.tryPop(std.testing.io, std.time.ns_per_ms)) |w| {
        const payload = w.event_data.internal.record;
        payload.allocator.destroy(@as(*TestEvent, @ptrCast(@alignCast(payload.ptr))));
    };

    // insert takes (i64) — one converted string arg, void result.
    const ins = try shim.runNamed("insert", &.{"42"}, &inj, arena);
    try std.testing.expect(ins.err == null);
    try std.testing.expectEqualStrings("", ins.output);

    // count takes no args and returns i64 — JSON output flows back.
    const cnt = try shim.runNamed("count", &.{}, &inj, arena);
    try std.testing.expect(cnt.err == null);
    try std.testing.expectEqualStrings("1", cnt.output);

    // A composite (struct) element arrives as JSON text.
    const rec = try shim.runNamed("insertRecord", &.{"{\"n\": 7}"}, &inj, arena);
    try std.testing.expect(rec.err == null);
    const cnt2 = try shim.runNamed("count", &.{}, &inj, arena);
    try std.testing.expectEqualStrings("2", cnt2.output);

    // Arg-count mismatch and failed conversion surface as error strings.
    const wrong = try shim.runNamed("insert", &.{}, &inj, arena);
    try std.testing.expect(wrong.err != null);
    const badconv = try shim.runNamed("insert", &.{"pear"}, &inj, arena);
    try std.testing.expect(badconv.err != null);

    // An unknown route is a hard error, not a rendered result.
    try std.testing.expectError(error.UnknownRoute, shim.runNamed("nope", &.{}, &inj, arena));

    const sel = try shim.query("SELECT COUNT(*) AS c FROM t", arena);
    try std.testing.expect(sel.err == null);
    try std.testing.expectEqualStrings("c", sel.columns[0]);
    try std.testing.expectEqualStrings("2", sel.rows[0][0]);
}

test "convertArg parses enums and JSON composites" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const E = enum { alpha, beta };
    try std.testing.expectEqual(E.beta, try convertArg(E, "beta", arena));
    try std.testing.expectError(error.InvalidArgument, convertArg(E, "gamma", arena));

    const S = struct { n: i64, s: []const u8 };
    const v = try convertArg(S, "{\"n\": 4, \"s\": \"x\"}", arena);
    try std.testing.expectEqual(@as(i64, 4), v.n);
    try std.testing.expectEqualStrings("x", v.s);
    try std.testing.expectError(error.InvalidArgument, convertArg(S, "notjson", arena));

    const arr = try convertArg([]const i64, "[1, 2, 3]", arena);
    try std.testing.expectEqual(@as(i64, 2), arr[1]);
}

test "routes expose meta.raw across renames" {
    const Rts = comptime From(TestRoutes);
    const R1 = comptime blk: {
        for (Rts) |R| {
            if (!isTableCarrier(R)) break :blk R;
        }
        unreachable;
    };
    try std.testing.expectEqualStrings(R1.id, R1.meta.raw);
    const R2 = R1.mod(.{ .name = "renamed" });
    try std.testing.expectEqualStrings("renamed", R2.id);
    // The doc-index key survives the rename.
    try std.testing.expectEqualStrings(R1.id, R2.meta.raw);
}

test "call pushes onto the bound queue" {
    var conf: Config = .{ .path = ":memory:" };
    var h = try TestHandler.init(std.testing.io, &conf, testTagged());
    defer h.deinit(std.testing.allocator);

    var buf: [4]TestEvent = undefined;
    var occ: [4]MPMCQueue(TestEvent).Occupancy = undefined;
    var q = MPMCQueue(TestEvent).init(&buf, &occ);
    h.bind(&q);

    try h.scheduler().call(.{ .insert = .{9} }, .{});
    const popped = q.tryPop(std.testing.io, std.time.ns_per_ms).?;
    try std.testing.expectEqual(@field(TestET, "sqlite_call"), popped.event_type);
    const data = @field(popped.event_data, "sqlite");
    try std.testing.expectEqual(@as(i64, 9), data.call.insert[0]);
}
