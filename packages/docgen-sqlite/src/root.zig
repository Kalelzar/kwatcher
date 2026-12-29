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
const metac = @import("meta_compat.zig");
const docindex = @import("kw-docindex");

/// Write a database driver's schema as build-time artifacts, named after its
/// kind (kw-docgen--postgres uses this, too): the rendered
/// DDL (`.sql`) and the serializable schema IR snapshot (`.zon`). The `.sql`
/// is the embeddable "create everything" script; the `.zon` is the diffing
/// input for migration generation (compare a committed snapshot against the
/// freshly generated one).
///
/// The table data comes off the driver type itself (`Driver.schema` /
/// `Driver.schema_sql`, published by kw-sql). This backend deliberately
/// does NOT import kw-orm-sqlite: a second module instance in the generator
/// graph would not be marker-identity-compatible with the app's table types.
pub fn docgen(
    comptime Driver: type,
    io: std.Io,
    out_dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    doc_index: *const docindex.DocIndex,
    name: []const u8,
    version: []const u8,
) !void {
    _ = doc_index;

    if (Driver.tables.len == 0) {
        std.log.info("docgen-sqlite: driver '{s}' declares no tables; skipping.", .{
            @tagName(Driver.key),
        });
        return;
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const sql_name = try a.print("{s}-schema-{s}-{s}-{s}.sql", .{
        @tagName(Driver.kind),
        name,
        @tagName(Driver.key),
        version,
    });
    std.log.info("docgen-sqlite: writing schema DDL to '{s}'.", .{sql_name});
    {
        var file = try out_dir.createFile(io, sql_name, .{});
        defer file.close(io);
        var buf: [4096]u8 = undefined;
        var writer = file.writer(io, &buf);
        const wi = &writer.interface;
        try wi.writeAll(Driver.schema_sql);
        try wi.flush();
    }

    const zon_name = try a.print("{s}-schema-{s}-{s}-{s}.zon", .{
        @tagName(Driver.kind),
        name,
        @tagName(Driver.key),
        version,
    });
    std.log.info("docgen-sqlite: writing schema IR snapshot to '{s}'.", .{zon_name});
    {
        var file = try out_dir.createFile(io, zon_name, .{});
        defer file.close(io);
        var buf: [4096]u8 = undefined;
        var writer = file.writer(io, &buf);
        const wi = &writer.interface;
        try std.zon.stringify.serialize(Driver.schema, .{}, wi);
        try wi.writeByte('\n');
        try wi.flush();
    }

    // Candidate migration: only meaningful when the app wired a
    // MigrationSource (otherwise the driver auto-migrates and the diff
    // against an empty snapshot is just noise).
    if (comptime Driver.migration_source == null) return;
    if (Driver.candidate_up.len == 0) {
        std.log.info("docgen-sqlite: schema matches the committed snapshot; no candidate migration.", .{});
        return;
    }
    inline for (.{ .{ "up", Driver.candidate_up }, .{ "down", Driver.candidate_down } }) |pair| {
        const file_name = try a.print("{s}-migration-{s}-{s}-{s}.{s}.sql", .{
            @tagName(Driver.kind),
            name,
            @tagName(Driver.key),
            version,
            pair[0],
        });
        var file = try out_dir.createFile(io, file_name, .{});
        defer file.close(io);
        var buf: [4096]u8 = undefined;
        var writer = file.writer(io, &buf);
        const wi = &writer.interface;
        try wi.writeAll(pair[1]);
        try wi.flush();
    }
    std.log.info(
        "docgen-sqlite: candidate migration pending for driver '{s}' — make it permanent with `zig build commit-migration -Dmigration-name=<name>`.",
        .{@tagName(Driver.key)},
    );
}

pub const emitRuntime = @import("runtime.zig").emitRuntime;

comptime {
    metac.refAllDeclsRecursive(@This());
}
