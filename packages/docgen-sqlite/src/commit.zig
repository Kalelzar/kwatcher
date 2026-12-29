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

//! kw-sqlite-commit: promote the generated candidate migration to a
//! committed one. Scans the docgen output directory for the candidate pair
//! (`sqlite-migration-*.up.sql` / `.down.sql`) and the schema snapshot
//! (`sqlite-schema-*.zon`), copies the pair into the app's migrations
//! directory as `NNNN.<name>.{up,down}.sql` (NNNN = max existing + 1), and
//! overwrites `<migrations>/schema.zon` with the fresh snapshot — after
//! which the next build diffs to empty and the runner promotes the applied
//! candidate row in place.
//!
//! Usage: kw-sqlite-commit <docs_dir> <migrations_dir> <name> [<driver kind>]
//!
//! The driver kind is `sqlite` if it is left out, or `postgres`.

const std = @import("std");

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("kw-sqlite-commit: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const args = try init.minimal.args.toSlice(a);
    if (args.len != 4 and args.len != 5) fail("usage: kw-sqlite-commit <docs_dir> <migrations_dir> <name> [<driver kind>]", .{});
    const docs_path = args[1];
    const migrations_path = args[2];
    const name = args[3];
    const kind = if (args.len == 5) args[4] else "sqlite";
    const migration_prefix = try a.print("{s}-migration-", .{kind});
    const schema_prefix = try a.print("{s}-schema-", .{kind});

    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') {
            fail("migration name '{s}' may only contain [A-Za-z0-9_-]", .{name});
        }
    }

    var docs = std.Io.Dir.cwd().openDir(io, docs_path, .{ .iterate = true }) catch
        fail("cannot open docs directory '{s}' — run the build first", .{docs_path});
    defer docs.close(io);

    // Find the candidate pair and the snapshot. Exactly one candidate
    // (one driver of the kind with pending changes) is supported for now.
    var up_name: ?[]const u8 = null;
    var snapshot_name: ?[]const u8 = null;
    var it = docs.iterate();
    while (try it.next(io)) |f| {
        if (f.kind != .file) continue;
        if (std.mem.startsWith(u8, f.name, migration_prefix) and std.mem.endsWith(u8, f.name, ".up.sql")) {
            if (up_name != null) fail("multiple candidate migrations in '{s}'; commit them one driver at a time", .{docs_path});
            up_name = try a.dupe(u8, f.name);
        } else if (std.mem.startsWith(u8, f.name, schema_prefix) and std.mem.endsWith(u8, f.name, ".zon")) {
            if (snapshot_name != null) fail("multiple schema snapshots in '{s}'; cannot pick one", .{docs_path});
            snapshot_name = try a.dupe(u8, f.name);
        }
    }
    const up_file = up_name orelse
        fail("no candidate migration found in '{s}' — either the schema matches the committed snapshot or the build hasn't run", .{docs_path});
    const snapshot_file = snapshot_name orelse
        fail("no schema snapshot found in '{s}'", .{docs_path});
    const down_file = try a.print("{s}.down.sql", .{up_file[0 .. up_file.len - ".up.sql".len]});

    const up = try docs.readFileAlloc(io, up_file, a, .limited(1024 * 1024));
    const down = docs.readFileAlloc(io, down_file, a, .limited(1024 * 1024)) catch
        fail("candidate '{s}' has no matching down file '{s}'", .{ up_file, down_file });
    const snapshot = try docs.readFileAlloc(io, snapshot_file, a, .limited(1024 * 1024));

    std.Io.Dir.cwd().createDirPath(io, migrations_path) catch
        fail("cannot create migrations directory '{s}'", .{migrations_path});
    var migrations = try std.Io.Dir.cwd().openDir(io, migrations_path, .{ .iterate = true });
    defer migrations.close(io);

    var max: u32 = 0;
    var mit = migrations.iterate();
    while (try mit.next(io)) |f| {
        if (f.kind != .file or !std.mem.endsWith(u8, f.name, ".up.sql")) continue;
        const dot = std.mem.findScalar(u8, f.name, '.') orelse continue;
        const n = std.fmt.parseInt(u32, f.name[0..dot], 10) catch continue;
        if (n > max) max = n;
    }

    const up_out = try a.print("{d:0>4}.{s}.up.sql", .{ max + 1, name });
    const down_out = try a.print("{d:0>4}.{s}.down.sql", .{ max + 1, name });

    try migrations.writeFile(io, .{ .sub_path = up_out, .data = up });
    try migrations.writeFile(io, .{ .sub_path = down_out, .data = down });
    try migrations.writeFile(io, .{ .sub_path = "schema.zon", .data = snapshot });

    std.debug.print(
        "kw-sqlite-commit: committed '{s}' + '{s}' and updated '{s}/schema.zon'.\n",
        .{ up_out, down_out, migrations_path },
    );
}
