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

const std = @import("std");
const metac = @import("kw-orm").meta;
const pg = @import("pg");
const types = @import("types.zig");

/// One connection to a Postgres database, not owned: it comes from a pool or a
/// test. It can have one open select at a time. Reading a second one, or any
/// other statement, before the first is at its end or closed is
/// `error.ConnectionBusy`.
pub const Db = struct {
    conn: *pg.Conn,

    /// One statement without parameters, no results expected.
    pub fn exec(self: *Db, sql_text: []const u8) !void {
        _ = try self.conn.exec(sql_text, .{});
    }

    /// Any number of statements (rendered migrations). The server takes them
    /// apart, so a function body with semicolons in it is no problem. Outside
    /// a transaction they are one of their own.
    pub fn execAll(self: *Db, sql_text: []const u8) !void {
        if (std.mem.trim(u8, sql_text, &std.ascii.whitespace).len == 0) return;
        _ = try self.conn.exec(sql_text, .{});
    }

    /// First column of the first row as an integer (COUNT(*)-style checks).
    pub fn scalarInt(self: *Db, sql_text: []const u8) !i64 {
        var row = (try self.conn.row(sql_text, .{})) orelse return error.NoRows;
        defer row.deinit() catch {};
        return readColumn(i64, row.row, 0, undefined);
    }

    /// What Postgres says about the last failure.
    pub fn lastError(self: *Db) []const u8 {
        const e = self.conn.err orelse return "(no message from the server)";
        return e.message;
    }

    /// The route has its connection to itself, so what it does between `begin`
    /// and `commit` is one transaction.
    ///
    ///     try db.begin();
    ///     errdefer db.rollback();
    ///     ...
    ///     try db.commit();
    pub fn begin(self: *Db) !void {
        try self.conn.begin();
    }

    pub fn commit(self: *Db) !void {
        try self.conn.commit();
    }

    /// A connection on which this fails isn't used again: the pool closes it.
    pub fn rollback(self: *Db) void {
        self.conn.rollback() catch {};
    }
};

/// An open select.
pub const Stmt = struct {
    result: *pg.Result,

    pub fn deinit(self: Stmt) void {
        // What wasn't read is still on its way. If this fails, the pool sees
        // the connection's state and closes it.
        self.result.drain() catch {};
        self.result.deinit();
    }
};

/// What a value goes to pg.zig as. Integers go as i64 and are fitted to the
/// parameter's type there; `u64` goes by its bits, as Postgres has no
/// unsigned type.
fn Wire(comptime T: type) type {
    return switch (T) {
        types.Uuid => [16]u8,
        types.Timestamp => i64,
        types.Json => []const u8,
        else => switch (@typeInfo(T)) {
            .int, .comptime_int => i64,
            .float, .comptime_float => f64,
            .bool => bool,
            .optional => |o| ?Wire(o.child),
            .null => ?i64,
            .@"enum", .enum_literal => []const u8,
            .pointer => []const u8,
            else => @compileError("No Postgres parameter from " ++ @typeName(T)),
        },
    };
}

fn wire(value: anytype) Wire(@TypeOf(value)) {
    const T = @TypeOf(value);
    return switch (T) {
        types.Uuid => value.bytes,
        types.Timestamp => value.us,
        types.Json => value.text,
        u64 => @bitCast(value),
        else => switch (@typeInfo(T)) {
            .optional => if (value) |v| wire(v) else null,
            .@"enum", .enum_literal => @tagName(value),
            else => value,
        },
    };
}

fn WireArgs(comptime Args: type) type {
    comptime var ts: []const type = &.{};
    for (metac.fields(Args)) |f| ts = ts ++ &[_]type{Wire(f.type)};
    return @Tuple(ts);
}

fn wireArgs(args: anytype) WireArgs(@TypeOf(args)) {
    var res: WireArgs(@TypeOf(args)) = undefined;
    inline for (0..args.len) |i| res[i] = wire(args[i]);
    return res;
}

/// Reads column `idx` as `T`. Text is duped with `allocator` (caller-owned).
fn readColumn(comptime T: type, row: pg.Row, idx: usize, allocator: std.mem.Allocator) !T {
    return switch (T) {
        types.Uuid => blk: {
            const bytes = try row.get([]const u8, idx);
            if (bytes.len != 16) return error.ColumnTypeMismatch;
            break :blk .{ .bytes = bytes[0..16].* };
        },
        types.Timestamp => .{ .us = try row.get(i64, idx) },
        types.Json => .{ .text = try allocator.dupe(u8, try row.get([]const u8, idx)) },
        []const u8, []u8 => try allocator.dupe(u8, try row.get([]const u8, idx)),
        bool => try row.get(bool, idx),
        else => switch (@typeInfo(T)) {
            .int => blk: {
                const wide: i64 = switch (row.oids[idx]) {
                    pg.types.Int16.oid.decimal => try row.get(i16, idx),
                    pg.types.Int32.oid.decimal => try row.get(i32, idx),
                    else => try row.get(i64, idx),
                };
                if (T == u64) break :blk @bitCast(wide);
                break :blk std.math.cast(T, wide) orelse error.IntegerOverflow;
            },
            .float => switch (row.oids[idx]) {
                pg.types.Float32.oid.decimal => @floatCast(try row.get(f32, idx)),
                else => @floatCast(try row.get(f64, idx)),
            },
            .optional => |o| if (row.values[idx].is_null) null else try readColumn(o.child, row, idx, allocator),
            else => @compileError("Unsupported column type: " ++ @typeName(T)),
        },
    };
}

fn readRow(comptime RowT: type, row: pg.Row, allocator: std.mem.Allocator) !RowT {
    const fields = comptime metac.fields(RowT);
    if (row.values.len != fields.len) return error.ColumnCountMismatch;
    var res: RowT = undefined;
    inline for (fields, 0..) |f, i| {
        // A null in a field that has no place for it.
        if (@typeInfo(f.type) != .optional and row.values[i].is_null) return error.UnexpectedNull;
        @field(res, f.name) = try readColumn(f.type, row, i, allocator);
    }
    return res;
}

/// One-shot DML statement (INSERT/UPDATE/DELETE).
pub fn execDml(db: *Db, sql_text: []const u8, args: anytype) !void {
    _ = try db.conn.exec(sql_text, wireArgs(args));
}

/// One-shot DML with a RETURNING clause: its first row, or null if it has none
/// (a conflict was skipped). Text is duped with `allocator`; a failure halfway
/// through a row leaks what was duped before it, as execNext does.
pub fn execDmlReturning(
    comptime RowT: type,
    sql_text: []const u8,
    args: anytype,
    db: *Db,
    allocator: std.mem.Allocator,
) !?RowT {
    const result = try db.conn.query(sql_text, wireArgs(args));
    defer result.deinit();
    errdefer result.drain() catch {};
    const row = (try result.next()) orelse return null;
    const res = try readRow(RowT, row, allocator);
    // The statement isn't done before its end, and may still fail.
    try result.drain();
    return res;
}

/// Shared body of every stage's next(): sends the query on the first call, then
/// reads one row for each.
pub fn execNext(
    comptime RowT: type,
    sql_text: []const u8,
    stmt_slot: *?Stmt,
    args: anytype,
    db: *Db,
    allocator: std.mem.Allocator,
) !?RowT {
    if (stmt_slot.* == null) {
        // Not in one: the slot would be set before the query fails, and what
        // is closed then isn't there.
        const result = try db.conn.query(sql_text, wireArgs(args));
        stmt_slot.* = .{ .result = result };
    }
    const row = (try stmt_slot.*.?.result.next()) orelse return null;
    return try readRow(RowT, row, allocator);
}
