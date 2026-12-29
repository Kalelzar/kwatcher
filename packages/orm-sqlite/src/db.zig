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
const zqlite = @import("zsqlite");
const memory = @import("memory.zig");

/// A connection to a sqlite database. Thin owner over `zqlite.Conn` that pins
/// down the couple of behaviours the ORM relies on: foreign keys enforced per
/// connection, and `u64` round-tripped by bit pattern (see `bindValue` /
/// `readColumn`).
pub const Db = struct {
    conn: zqlite.Conn,

    pub fn open(path: [:0]const u8) !Db {
        memory.install();
        const flags = zqlite.OpenFlags.Create |
            zqlite.OpenFlags.ReadWrite |
            zqlite.OpenFlags.EXResCode;
        var conn = zqlite.open(path.ptr, flags) catch return error.OpenFailed;
        errdefer conn.close();
        // FKs are a per-connection opt-in in sqlite; without this the
        // REFERENCES clauses we generate are decorative.
        try conn.execNoArgs("PRAGMA foreign_keys = ON");

        // The default rollback journal costs three fsyncs plus a journal
        // create/unlink per commit, and on ext4 every one of those drags an
        // fs-wide jbd2 log commit that stalls unrelated threads. WAL turns a
        // commit into an append. Stored in the DB header, so this is a no-op
        // once the file has been converted.
        try conn.execNoArgs("PRAGMA journal_mode = WAL");
        // Only meaningful under WAL, and only safe there: a torn WAL tail is
        // discarded on recovery, so a power cut can lose recent commits but
        // cannot corrupt the file. Unlike journal_mode this is per-connection
        // and resets to FULL on every open, so it has to live here.
        try conn.execNoArgs("PRAGMA synchronous = NORMAL");

        // WAL silently falls back (network fs, no shm, read-only dir) and
        // reports the mode it actually got; failing loudly beats quietly
        // paying for the rollback journal we thought we'd turned off.
        // ":memory:" and temp databases legitimately report "memory" — they
        // have no journal to speak of — so those are not a fallback.
        if (try conn.row("PRAGMA journal_mode", .{})) |r| {
            defer r.deinit();
            const mode = r.text(0);
            const ok = std.ascii.eqlIgnoreCase(mode, "wal") or
                std.ascii.eqlIgnoreCase(mode, "memory");
            if (!ok) return error.WalUnavailable;
        } else return error.WalUnavailable;

        return .{ .conn = conn };
    }

    pub fn close(self: *Db) void {
        self.conn.close();
    }

    /// What sqlite says about the last failure.
    pub fn lastError(self: *Db) [*:0]const u8 {
        return self.conn.lastError();
    }

    /// One statement, no results expected (DDL, INSERT, PRAGMA).
    pub fn exec(self: *Db, sql_text: []const u8) !void {
        try self.conn.exec(sql_text, .{});
    }

    /// Multiple ';'-separated statements (rendered migrations).
    pub fn execAll(self: *Db, sql_text: []const u8) !void {
        var iter = std.mem.splitScalar(u8, sql_text, ';');
        while (iter.next()) |stmt| {
            const trimmed = std.mem.trim(u8, stmt, &std.ascii.whitespace);
            if (trimmed.len == 0) continue;
            try self.exec(trimmed);
        }
    }

    /// First column of the first row as an integer (COUNT(*)-style checks).
    pub fn scalarInt(self: *Db, sql_text: []const u8) !i64 {
        var row = (try self.conn.row(sql_text, .{})) orelse return error.NoRows;
        defer row.deinit();
        return row.int(0);
    }
};

/// A lazily-prepared, kept-open statement. Query stages hold one of these and
/// step it row by row.
pub const Stmt = zqlite.Stmt;

/// Binds `value` at 0-based parameter `idx`. `u64` is bit-cast to `i64` so the
/// high bit round-trips through sqlite's signed integer storage (sqlite has no
/// unsigned type); everything else defers to zqlite's binder.
fn bindValue(stmt: Stmt, idx: usize, value: anytype) !void {
    const T = @TypeOf(value);
    switch (T) {
        u64 => try stmt.bindValue(@as(i64, @bitCast(value)), idx),
        else => switch (@typeInfo(T)) {
            .optional => if (value) |v| try bindValue(stmt, idx, v) else try stmt.bindValue(null, idx),
            else => try stmt.bindValue(value, idx),
        },
    }
}

/// Reads column `idx` as `T`. Text is duped with `allocator` (caller-owned);
/// `u64` is recovered from sqlite's signed integer by bit pattern.
fn readColumn(comptime T: type, stmt: Stmt, idx: usize, allocator: std.mem.Allocator) !T {
    return switch (T) {
        u64 => @as(u64, @bitCast(stmt.int(idx))),
        i64 => stmt.int(idx),
        i8, i16, i32, u8, u16, u32 => @intCast(stmt.int(idx)),
        bool => stmt.boolean(idx),
        f32 => @floatCast(stmt.float(idx)),
        f64 => stmt.float(idx),
        []const u8, []u8 => try allocator.dupe(u8, stmt.text(idx)),
        else => switch (@typeInfo(T)) {
            .optional => |o| blk: {
                if (stmt.columnType(idx) == .null) break :blk null;
                break :blk try readColumn(o.child, stmt, idx, allocator);
            },
            else => @compileError("Unsupported column type: " ++ @typeName(T)),
        },
    };
}

/// One-shot DML statement (INSERT/UPDATE/DELETE) with our binding
/// conventions (`u64` bit-cast, optionals -> NULL). Prepared, bound,
/// stepped once, finalized.
pub fn execDml(db: *Db, sql_text: []const u8, args: anytype) !void {
    var stmt = db.conn.prepare(sql_text) catch return error.PrepareFailed;
    defer stmt.deinit();
    inline for (args, 0..) |arg, i| try bindValue(stmt, i, arg);
    _ = try stmt.step();
}

/// Frees the allocator-owned text fields of a materialized row (error-path
/// cleanup for execDmlReturning).
fn freeRowText(comptime RowT: type, row: RowT, allocator: std.mem.Allocator) void {
    inline for (metac.fields(RowT)) |f| {
        switch (f.type) {
            []const u8, []u8 => allocator.free(@field(row, f.name)),
            else => switch (@typeInfo(f.type)) {
                .optional => |o| switch (o.child) {
                    []const u8, []u8 => {
                        if (@field(row, f.name)) |s| allocator.free(s);
                    },
                    else => {},
                },
                else => {},
            },
        }
    }
}

/// One-shot DML with a RETURNING clause. Stepping discipline: step once for
/// the row and materialize it immediately (further stepping invalidates the
/// row's text columns), then drive the statement to completion and finalize
/// with deinitErr — sqlite defers some constraint/commit errors to the later
/// steps and to finalize, so swallowing them would fake durability. Null when
/// no row was produced (OR IGNORE skipped the write). Text is duped with
/// `allocator` (caller-owned); an alloc failure mid-row leaks the earlier
/// duped fields — same accepted behavior as execNext.
pub fn execDmlReturning(
    comptime RowT: type,
    sql_text: []const u8,
    args: anytype,
    db: *Db,
    allocator: std.mem.Allocator,
) !?RowT {
    var stmt = db.conn.prepare(sql_text) catch return error.PrepareFailed;
    var finalized = false;
    errdefer if (!finalized) stmt.deinit();
    inline for (args, 0..) |a, i| try bindValue(stmt, i, a);

    var result: ?RowT = null;
    errdefer if (result) |r| freeRowText(RowT, r, allocator);
    if (try stmt.step()) {
        var row: RowT = undefined;
        inline for (metac.fields(RowT), 0..) |f, i| {
            @field(row, f.name) = try readColumn(f.type, stmt, i, allocator);
        }
        result = row;
        // Single-row DML: the next step is DONE, but stepping there is what
        // surfaces deferred constraint failures.
        try stmt.stepToCompletion();
    }
    finalized = true;
    try stmt.deinitErr();
    return result;
}

/// Shared body of every stage's next(): lazily prepare + bind on first call,
/// then step and materialize one Row (text duped with `allocator`,
/// caller-owned).
pub fn execNext(
    comptime RowT: type,
    sql_text: []const u8,
    stmt_slot: *?Stmt,
    args: anytype,
    db: *Db,
    allocator: std.mem.Allocator,
) !?RowT {
    if (stmt_slot.* == null) {
        var stmt = db.conn.prepare(sql_text) catch return error.PrepareFailed;
        errdefer stmt.deinit();
        inline for (args, 0..) |a, i| try bindValue(stmt, i, a);
        stmt_slot.* = stmt;
    }
    const stmt = stmt_slot.*.?;
    if (try stmt.step()) {
        var row: RowT = undefined;
        inline for (metac.fields(RowT), 0..) |f, i| {
            @field(row, f.name) = try readColumn(f.type, stmt, i, allocator);
        }
        return row;
    }
    return null;
}
