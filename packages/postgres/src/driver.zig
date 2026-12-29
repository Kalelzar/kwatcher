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

//! kw-postgres: the Postgres driver, kw-sql on `kw-orm-postgres`.
//!
//! Every route call has a connection of the pool to itself, so routes run side
//! by side and may open transactions (`db.begin()`). The next statement of a
//! route has to wait for the select before it to be read or closed.
//!
//! **Connecting.** The connection string is a secret, and an application that
//! gets its secrets from kw-secret doesn't have it when it starts. So `url` in
//! the config is optional. Without it the driver starts unconnected, every
//! route fails with `error.NotConnected`, and the application hands the string
//! in when it comes:
//!
//! ```zig
//! const db = try inj.require(Scheduler(.postgres));
//! try db.connection().connect(url);
//! ```
//!
//! That runs the migrations, too. If it fails, nothing has changed, and it can
//! be tried again. Called with a new string later, it replaces the pool; routes
//! that are running finish on the old one.
//!
//! **Whose tables.** One application owns a table: it declares it with
//! `orm.Table` and migrates it. All others declare what they use of it with
//! `orm.External`, and connecting fails if that isn't there. Several owners can
//! share a database, because each has its migrations under its client name.

const std = @import("std");
const core = @import("kw-core");
const kw_sql = @import("kw-sql");

const log = std.log.scoped(.postgres);

pub const orm = @import("kw-orm-postgres");
pub const Db = orm.Db;
const pg = orm.pg;

pub const kind = .postgres;

pub const Config = struct {
    /// `postgresql://user:password@host:port/database`, special characters
    /// percent-encoded. Null if the application calls `connect`.
    url: ?[]const u8 = null,
    /// The most connections there are at once. More routes than that wait.
    pool_size: u16 = 5,
    /// For how long, and how long connecting may take.
    timeout_ms: u32 = 5000,
};

/// The pool, once there is one.
pub const Connection = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    conf: *Config,
    plan: Sql.Plan,
    mutex: std.Io.Mutex = .init,
    current: ?*Shared = null,

    /// A pool and who still uses it. Its field in `Connection` is one user.
    const Shared = struct {
        pool: *pg.Pool,
        users: std.atomic.Value(usize) = .init(1),

        fn drop(self: *Shared, allocator: std.mem.Allocator) void {
            if (self.users.fetchSub(1, .acq_rel) != 1) return;
            self.pool.deinit();
            allocator.destroy(self);
        }
    };

    pub fn init(io: std.Io, conf: *Config, allocator: std.mem.Allocator, plan: Sql.Plan) !Connection {
        var self: Connection = .{ .io = io, .allocator = allocator, .conf = conf, .plan = plan };
        if (conf.url) |url| try self.connect(url);
        return self;
    }

    pub fn deinit(self: *Connection) void {
        if (self.current) |shared| shared.drop(self.allocator);
        self.current = null;
    }

    pub fn connected(self: *Connection) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.current != null;
    }

    /// Opens a pool, migrates what the application owns, checks what it
    /// doesn't, and only then lets the routes have it.
    pub fn connect(self: *Connection, url: []const u8) !void {
        // Neither the string nor a part of it goes into a log.
        const uri = std.Uri.parse(std.mem.trim(u8, url, &std.ascii.whitespace)) catch return error.InvalidConnectionString;
        const shared = try self.allocator.create(Shared);
        errdefer self.allocator.destroy(shared);
        shared.* = .{ .pool = try pg.Pool.initUri(self.io, self.allocator, uri, .{
            .size = self.conf.pool_size,
            .timeout = self.conf.timeout_ms,
            .connect_on_init_count = 1,
            .auth = .{ .application_name = self.plan.owner },
        }) };
        errdefer shared.pool.deinit();
        {
            const conn = try shared.pool.acquire();
            defer shared.pool.release(conn);
            var db: Db = .{ .conn = conn };
            try self.plan.apply(self.io, &db, self.allocator);
        }

        const old = old: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            defer self.current = shared;
            break :old self.current;
        };
        if (old) |o| o.drop(self.allocator);
        log.info("Connected as '{s}'.", .{self.plan.owner});
    }

    pub const Lease = struct {
        parent: *Connection,
        shared: *Shared,
        conn: Db,

        pub fn db(self: *Lease) *Db {
            return &self.conn;
        }

        /// A connection with something still open, a transaction for example,
        /// is closed by the pool instead of going back.
        pub fn release(self: *Lease) void {
            self.shared.pool.release(self.conn.conn);
            self.shared.drop(self.parent.allocator);
        }
    };

    pub fn lease(self: *Connection) !Lease {
        const shared = shared: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const shared = self.current orelse return error.NotConnected;
            _ = shared.users.fetchAdd(1, .monotonic);
            break :shared shared;
        };
        errdefer shared.drop(self.allocator);
        return .{ .parent = self, .shared = shared, .conn = .{ .conn = try shared.pool.acquire() } };
    }
};

const Backend = struct {
    pub const kind = .postgres;
    pub const orm = @import("kw-orm-postgres");
    pub const Config = @import("driver.zig").Config;
    pub const Connection = @import("driver.zig").Connection;
    pub const rawQuery = rawQueryAs;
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

/// One statement for the console, every cell as text. Its failures come back in
/// `.err`.
pub fn rawQuery(db: *Db, sql: []const u8, arena: std.mem.Allocator) !QueryResult {
    return rawQueryAs(QueryResult, Sql.max_console_rows, db, sql, arena);
}

fn rawQueryAs(comptime Result: type, comptime max_rows: usize, db: *Db, sql: []const u8, arena: std.mem.Allocator) !Result {
    return rawRows(Result, max_rows, db, sql, arena) catch |e| switch (e) {
        error.OutOfMemory => |oom| oom,
        error.PG => .{ .err = try arena.dupe(u8, db.lastError()) },
        else => .{ .err = @errorName(e) },
    };
}

fn rawRows(comptime Result: type, comptime max_rows: usize, db: *Db, sql: []const u8, arena: std.mem.Allocator) !Result {
    // Says what comes back, and refuses more than one statement.
    const desc = try db.conn.describe(arena, sql);
    if (desc.columns.len == 0) return .{ .affected = try db.conn.exec(sql, .{}) };
    const columns = try arena.alloc([]const u8, desc.columns.len);
    for (columns, desc.columns) |*name, c| name.* = c.name;

    const result = try db.conn.query(sql, .{});
    defer result.deinit();
    defer result.drain() catch {};
    var rows: std.ArrayList([]const []const u8) = .empty;
    while (try result.next()) |row| {
        if (rows.items.len >= max_rows) return .{ .columns = columns, .rows = rows.items, .truncated = true };
        const cells = try arena.alloc([]const u8, columns.len);
        for (cells, 0..) |*cell, i| cell.* = try cellText(row, i, arena);
        try rows.append(arena, cells);
    }
    return .{ .columns = columns, .rows = rows.items };
}

fn cellText(row: pg.Row, i: usize, arena: std.mem.Allocator) ![]const u8 {
    if (row.values[i].is_null) return "NULL";
    const t = pg.types;
    return switch (row.oids[i]) {
        t.Bool.oid.decimal => if (try row.get(bool, i)) "true" else "false",
        t.Int16.oid.decimal => arena.print("{d}", .{try row.get(i16, i)}),
        t.Int32.oid.decimal => arena.print("{d}", .{try row.get(i32, i)}),
        t.Int64.oid.decimal => arena.print("{d}", .{try row.get(i64, i)}),
        t.Float32.oid.decimal => arena.print("{d}", .{try row.get(f32, i)}),
        t.Float64.oid.decimal, t.Numeric.oid.decimal => arena.print("{d}", .{try row.get(f64, i)}),
        t.Timestamp.oid.decimal, t.TimestampTz.oid.decimal => timeText(try row.get(i64, i), arena),
        t.UUID.oid.decimal => blk: {
            const bytes = try row.get([]const u8, i);
            if (bytes.len != 16) break :blk error.ColumnTypeMismatch;
            const id: orm.Uuid = .{ .bytes = bytes[0..16].* };
            break :blk arena.dupe(u8, &id.toString());
        },
        else => blk: {
            const text = try row.get([]const u8, i);
            if (std.unicode.utf8ValidateSlice(text)) break :blk arena.dupe(u8, text);
            break :blk arena.print("<{d} B>", .{text.len});
        },
    };
}

fn timeText(us: i64, arena: std.mem.Allocator) ![]const u8 {
    if (us < 0) return arena.print("{d} us", .{us});
    const seconds: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@divFloor(us, std.time.us_per_s)) };
    const day = seconds.getEpochDay().calculateYearDay();
    const month = day.calculateMonthDay();
    const time = seconds.getDaySeconds();
    return arena.print("{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}.{d:0>6}Z", .{
        day.year,
        month.month.numeric(),
        month.day_index + 1,
        time.getHoursIntoDay(),
        time.getMinutesIntoHour(),
        time.getSecondsIntoMinute(),
        @as(u64, @intCast(@mod(us, std.time.us_per_s))),
    });
}

comptime {
    const Drv = Driver.new(.postgres).config("driver.postgres").listen(false).jobs(0).routes(&.{}).build();
    core.driver.AssertDriver(Drv, .postgres);
}

test {
    _ = @import("tests.zig");
}
