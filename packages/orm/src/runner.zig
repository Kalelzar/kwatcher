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

//! Migration runner: applies committed migrations (kalpack-style — sorted,
//! CRC-checked for immutability, transactional) and manages the build-time
//! generated *candidate* migration on top:
//!
//! - A candidate is applied at startup and recorded under the reserved
//!   version `_candidate`, with its down SQL stored in the row.
//! - When the candidate changes or disappears (schema edited, or reverted),
//!   the recorded down SQL tears the old one down before anything else runs.
//! - When the candidate gets committed (`zig build commit-migration`), the
//!   next startup finds an unapplied committed migration with the same CRC
//!   and *promotes* the row instead of tearing down and re-applying — data
//!   written under the candidate survives the commit.
//!
//! The whole sequence runs inside one transaction, which the backend opens
//! and closes (`beginMigration`), with what it needs around it.
//!
//! A database that several applications have tables in has one bookkeeping
//! table for all of them. Each then passes its name as the owner
//! (`applyAs`), which goes in front of its versions, and sees no others.
//!
//! The bookkeeping table is itself an ORM table; the only raw SQL in here
//! is the migrations' own payload.

const std = @import("std");
const metac = @import("meta_compat.zig");
const model = @import("model.zig");
const Generator = @import("generator.zig").Generator;
const QueryOf = @import("query.zig").QueryOf;

const log = std.log.scoped(.kw_orm_migrate);

/// The migration runner for the backend `B`.
pub fn Runner(comptime B: type) type {
    return struct {
        const generator = Generator(B);
        const Query = QueryOf(B).Query;
        const Db = B.Db;

        pub const Committed = struct {
            version: []const u8,
            up: []const u8,
        };

        pub const Candidate = struct {
            up: []const u8,
            down: []const u8,
        };

        /// Reserved version key for the applied-candidate bookkeeping row.
        pub const candidate_version = "_candidate";

        pub const DbMigrations = model.Table(._db_migrations, struct {
            version: model.PK([]const u8),
            applied_at: i64,
            crc: u32,
            down_sql: ?[]const u8,
        });

        const AppliedCandidate = struct {
            crc: u32,
            down: []const u8,
        };

        fn sqlErr(e: anyerror, comptime fmt: []const u8, db: *Db) anyerror {
            log.err(fmt, .{db.lastError()});
            return e;
        }

        /// For a database of the application's own.
        pub fn apply(io: std.Io, db: *Db, committed: []const Committed, candidate: ?Candidate, allocator: std.mem.Allocator) !void {
            return applyAs(io, db, "", committed, candidate, allocator);
        }

        /// The version as the bookkeeping has it.
        fn key(a: std.mem.Allocator, owner: []const u8, version: []const u8) ![]const u8 {
            return if (owner.len == 0) version else a.print("{s}/{s}", .{ owner, version });
        }

        /// The version behind `key`, null if it is another owner's.
        fn versionOf(owner: []const u8, stored: []const u8) ?[]const u8 {
            if (owner.len == 0) return stored;
            if (stored.len <= owner.len or stored[owner.len] != '/' or !std.mem.startsWith(u8, stored, owner)) return null;
            return stored[owner.len + 1 ..];
        }

        pub fn applyAs(io: std.Io, db: *Db, owner: []const u8, committed: []const Committed, candidate: ?Candidate, allocator: std.mem.Allocator) !void {
            // Before the first look at the bookkeeping, so that two instances
            // starting together don't both find a migration missing.
            B.beginMigration(db) catch |e| return sqlErr(e, "Failed to begin the migration transaction: {s}", db);
            errdefer B.rollbackMigration(db);

            db.exec(comptime generator.TableGen(DbMigrations)) catch |e|
                return sqlErr(e, "Failed to create the migration table: {s}", db);

            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const candidate_key = try key(a, owner, candidate_version);

            var applied = std.StringHashMap(u32).init(a);
            var cand_row: ?AppliedCandidate = null;
            {
                var q = Query
                    .from(.m, DbMigrations)
                    .select(.{ .m = .{ .version = .version, .crc = .crc, .down_sql = .down_sql } });
                defer q.deinit(a);
                while (q.next(db, a) catch |e| return sqlErr(e, "Failed to query applied migrations: {s}", db)) |row| {
                    const version = versionOf(owner, row.version) orelse continue;
                    if (std.mem.eql(u8, version, candidate_version)) {
                        cand_row = .{ .crc = row.crc, .down = row.down_sql orelse "" };
                    } else {
                        try applied.put(version, row.crc);
                    }
                }
            }

            const cand_crc: ?u32 = if (candidate) |cnd|
                (if (cnd.up.len != 0) std.hash.Crc32.hash(cnd.up) else null)
            else
                null;

            // 1. Reconcile the previously applied candidate, if any.
            if (cand_row) |cr| {
                const promoted: ?[]const u8 = blk: {
                    for (committed) |m| {
                        if (applied.contains(m.version)) continue;
                        if (std.hash.Crc32.hash(m.up) == cr.crc) break :blk m.version;
                    }
                    break :blk null;
                };
                if (promoted) |version| {
                    // The candidate was committed as `version`: adopt the row
                    // without running any SQL, so its data survives the commit.
                    log.info("Promoting the applied candidate migration to '{s}'.", .{version});
                    Query.update(DbMigrations)
                        .set(.{ .version = try key(a, owner, version), .down_sql = null })
                        .where(.version, .equals, candidate_key)
                        .exec(db) catch |e| return sqlErr(e, "Failed to promote the candidate migration: {s}", db);
                    try applied.put(version, cr.crc);
                    cand_row = null;
                } else if (cand_crc != null and cand_crc.? == cr.crc) {
                    // Still the current candidate: leave it in place.
                } else {
                    log.info("Tearing down the superseded candidate migration.", .{});
                    db.execAll(cr.down) catch |e| return sqlErr(e, "Failed to tear down the candidate migration: {s}", db);
                    Query.delete(DbMigrations)
                        .where(.version, .equals, candidate_key)
                        .exec(db) catch |e| return sqlErr(e, "Failed to delete the candidate migration row: {s}", db);
                    cand_row = null;
                }
            }

            // 2. Committed migrations, in order.
            for (committed) |m| {
                const crc = std.hash.Crc32.hash(m.up);
                if (applied.get(m.version)) |existing| {
                    if (existing != crc) {
                        // warn, not err: the returned error is the signal, and the
                        // default test runner fails any test that logs an error.
                        log.warn(
                            "Migration '{s}' was previously applied with a different checksum (expected {d}, found {d}). Committed migrations are immutable.",
                            .{ m.version, existing, crc },
                        );
                        return error.CrcMismatch;
                    }
                    continue;
                }
                log.info("Applying migration '{s}'.", .{m.version});
                db.execAll(m.up) catch |e| return sqlErr(e, "Failed to apply the migration: {s}", db);
                Query.insertInto(DbMigrations).values(.{
                    .version = try key(a, owner, m.version),
                    .applied_at = std.Io.Clock.real.now(io).toSeconds(),
                    .crc = crc,
                    .down_sql = null,
                }).exec(db) catch |e| return sqlErr(e, "Failed to record the migration: {s}", db);
            }

            // 3. Bring up the current candidate.
            if (cand_crc) |crc| {
                const still_applied = cand_row != null and cand_row.?.crc == crc;
                if (!still_applied) {
                    const cnd = candidate.?;
                    log.info("Applying the candidate migration (make it permanent with `zig build commit-migration`).", .{});
                    db.execAll(cnd.up) catch |e| return sqlErr(e, "Failed to apply the candidate migration: {s}", db);
                    Query.insertInto(DbMigrations).values(.{
                        .version = candidate_key,
                        .applied_at = std.Io.Clock.real.now(io).toSeconds(),
                        .crc = crc,
                        .down_sql = cnd.down,
                    }).exec(db) catch |e| return sqlErr(e, "Failed to record the candidate migration: {s}", db);
                }
            }

            B.commitMigration(db) catch |e| return sqlErr(e, "Failed to commit the migration transaction: {s}", db);
        }
    };
}
