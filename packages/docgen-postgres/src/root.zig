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

//! kw-docgen--postgres: the schema, its snapshot and the candidate migration of a
//! Postgres driver as files, as kw-docgen--sqlite writes them. The two drivers
//! publish the same declarations (kw-sql), so this is its code.
//!
//! There is no page for the introspection UI yet, hence no `emitRuntime`.

const std = @import("std");

pub const docgen = @import("kw-docgen--sqlite").docgen;

const Fake = struct {
    pub const kind = .postgres;
    pub const key = .main;
    pub const tables: []const type = &.{struct {}};
    pub const schema_sql = "CREATE TABLE x();";
    pub const schema = .{ .version = 1 };
    pub const migration_source: ?type = struct {};
    pub const candidate_up = "UP";
    pub const candidate_down = "DOWN";
};

test "the files carry the driver's kind, which kw-sqlite-commit looks for" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try docgen(Fake, io, tmp.dir, std.testing.allocator, undefined, "app", "1.0.0");
    inline for (.{
        .{ "postgres-schema-app-main-1.0.0.sql", "CREATE TABLE x();" },
        .{ "postgres-schema-app-main-1.0.0.zon", ".{ .version = 1 }\n" },
        .{ "postgres-migration-app-main-1.0.0.up.sql", "UP" },
        .{ "postgres-migration-app-main-1.0.0.down.sql", "DOWN" },
    }) |f| {
        const text = try tmp.dir.readFileAlloc(io, f[0], std.testing.allocator, .limited(1000));
        defer std.testing.allocator.free(text);
        try std.testing.expectEqualStrings(f[1], text);
    }
}
