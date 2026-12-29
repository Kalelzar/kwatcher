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

//! What sqlite does its own way, for kw-orm (`Orm(Backend)`).

const std = @import("std");
const kw_orm = @import("kw-orm");
const dbm = @import("db.zig");

const ir = kw_orm.Ir(@This());
const generator = kw_orm.Generator(@This());
const migration = kw_orm.Migration(@This());

pub const Db = dbm.Db;
pub const Stmt = dbm.Stmt;
pub const execDml = dbm.execDml;
pub const execDmlReturning = dbm.execDmlReturning;
pub const execNext = dbm.execNext;

pub const Affinity = enum { integer, real, text };

pub fn affinityOf(comptime T: type) ?Affinity {
    return switch (T) {
        []const u8, []u8 => .text,
        i8, i16, i32, i64, u8, u16, u32, u64 => .integer,
        f32, f64 => .real,
        bool => .integer,
        else => null,
    };
}

pub fn columnTypeSql(comptime col: ir.ColumnIr) []const u8 {
    return switch (col.affinity) {
        .integer => "INTEGER",
        .real => "REAL",
        .text => "TEXT",
    };
}

/// Names go in as they are. The checksum of an applied candidate migration
/// is over its text, so this can't change without tearing candidates down.
pub fn ident(comptime name: []const u8) []const u8 {
    return name;
}

pub fn finish(comptime sql: []const u8) []const u8 {
    return sql;
}

pub const insert_ignore = .{ .prefix = "INSERT OR IGNORE INTO ", .suffix = "" };

// sqlite's ALTER TABLE is tiny: ADD COLUMN (no PK, NOT NULL needs a default,
// no NOT NULL FK) and DROP COLUMN (not PK, not FK-constrained). Everything
// else goes through the rebuild recipe (shadow table, copy, drop, rename).

/// Backfill value for a NOT NULL column that has no source data.
fn zeroDefault(comptime a: ir.Affinity) []const u8 {
    return switch (a) {
        .integer => "0",
        .real => "0.0",
        .text => "''",
    };
}

pub fn renderAddColumn(comptime table: []const u8, comptime col: ir.ColumnIr) []const u8 {
    comptime var res: []const u8 = "ALTER TABLE " ++ table ++ " ADD COLUMN " ++ generator.renderColumn(col);
    // sqlite backfills existing rows from the default; NOT NULL without
    // one is rejected outright.
    if (!col.nullable) res = res ++ " DEFAULT " ++ zeroDefault(col.affinity);
    return res ++ ";\n";
}

/// The general table-change recipe: shadow table in the target shape, copy
/// the column intersection over, swap. Columns missing a source get NULL
/// (nullable) or a zero default; NOT NULL targets fed from nullable sources
/// go through COALESCE so the copy can't violate the constraint.
///
/// When the target shape adds a composite UNIQUE that existing rows violate,
/// the copy fails at runtime and the runner's transaction rolls back —
/// deliberate: dedupe manually before migrating (an OR IGNORE copy here
/// would silently drop rows).
pub fn renderRebuild(comptime from: ir.TableIr, comptime to: ir.TableIr) []const u8 {
    comptime var res: []const u8 = "CREATE TABLE _mig_" ++ to.name ++ "(";
    for (to.columns, 0..) |col, i| {
        if (i != 0) res = res ++ ",";
        res = res ++ generator.renderColumn(col);
    }
    res = res ++ generator.renderUniqueClauses(to);
    res = res ++ ");\nINSERT INTO _mig_" ++ to.name ++ " (";
    for (to.columns, 0..) |col, i| {
        if (i != 0) res = res ++ ",";
        res = res ++ col.name;
    }
    res = res ++ ") SELECT ";
    for (to.columns, 0..) |col, i| {
        if (i != 0) res = res ++ ",";
        if (migration.findColumn(from, col.name)) |src| {
            if (!col.nullable and src.nullable) {
                res = res ++ "COALESCE(" ++ col.name ++ "," ++ zeroDefault(col.affinity) ++ ")";
            } else {
                res = res ++ col.name;
            }
        } else if (col.nullable) {
            res = res ++ "NULL";
        } else {
            res = res ++ zeroDefault(col.affinity);
        }
    }
    res = res ++ " FROM " ++ from.name ++ ";\n";
    res = res ++ "DROP TABLE " ++ from.name ++ ";\n";
    res = res ++ "ALTER TABLE _mig_" ++ to.name ++ " RENAME TO " ++ to.name ++ ";\n";
    // They went with the old table.
    return res ++ generator.renderIndexes(to);
}

pub const rebuild_recreates_indexes = true;

/// Foreign keys are off around a migration: rebuild recipes contain DROP
/// TABLE. The pragma is a no-op inside a transaction, so it goes outside.
pub fn beginMigration(db: *Db) !void {
    try db.exec("PRAGMA foreign_keys = OFF");
    errdefer enableForeignKeys(db);
    try db.conn.transaction();
}

pub fn commitMigration(db: *Db) !void {
    try db.conn.commit();
    enableForeignKeys(db);
}

pub fn rollbackMigration(db: *Db) void {
    db.conn.rollback();
    enableForeignKeys(db);
}

fn enableForeignKeys(db: *Db) void {
    db.exec("PRAGMA foreign_keys = ON") catch
        std.log.scoped(.kw_orm_migrate).err("Failed to re-enable foreign keys after migrating.", .{});
}

/// Whether the database has the table with these columns. Their types aren't
/// compared: sqlite stores what it is given.
pub fn checkTable(comptime t: ir.TableIr, db: *Db, _: std.mem.Allocator) !void {
    const sql = comptime blk: {
        var res: []const u8 = "SELECT ";
        for (t.columns, 0..) |c, i| res = res ++ (if (i != 0) "," else "") ++ t.name ++ "." ++ c.name;
        break :blk res ++ " FROM " ++ t.name;
    };
    const stmt = db.conn.prepare(sql) catch {
        std.log.scoped(.kw_orm_sqlite).warn("The table '{s}' isn't as declared: {s}", .{ t.name, db.lastError() });
        return error.ExternalTableMismatch;
    };
    stmt.deinit();
}
