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

//! Build-time wiring for an app's migrations (kalpack's
//! `embedMigrations` in spirit, adapted to the candidate workflow):
//!
//!  - `"<driver>--snapshot"`: zon module with the committed schema IR
//!    (`<dir>/schema.zon`), or an empty schema when the file doesn't exist
//!    yet (first run: the whole schema becomes the candidate).
//!  - `"<driver>--migrations"`: generated source embedding every committed
//!    `NNNN.<name>.up.sql` / `.down.sql` pair, sorted by filename.
//!
//! `<driver>` is the driver package, `kw-sqlite` or `kw-postgres`, whose own
//! `build_migrations.wire` fills it in. Call that on every copy of the app module (the installed target AND the
//! host docgen entrypoint) so both graphs stay identical.

const std = @import("std");

pub fn wire(b: *std.Build, app: *std.Build.Module, driver: []const u8, migrations_dir: []const u8) void {
    const wf = b.addWriteFiles();

    const snapshot: std.Build.LazyPath = blk: {
        const rel = b.pathJoin(&.{ migrations_dir, "schema.zon" });
        if (b.root.access(b.graph.io, rel, .{})) |_| {
            break :blk b.path(rel);
        } else |_| {
            break :blk wf.add("schema.zon", ".{ .version = 1, .tables = .{} }\n");
        }
    };
    app.addAnonymousImport(b.fmt("{s}--snapshot", .{driver}), .{ .root_source_file = snapshot });

    app.addAnonymousImport(b.fmt("{s}--migrations", .{driver}), .{
        .root_source_file = wf.add("migrations.zig", generateEmbedded(b, migrations_dir)),
    });
}

fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
    return std.mem.order(u8, lhs, rhs) == .lt;
}

fn generateEmbedded(b: *std.Build, migrations_dir: []const u8) []const u8 {
    const a = b.allocator;
    var src = std.ArrayList(u8).empty;
    src.appendSlice(a,
        \\pub const Migration = struct {
        \\    version: []const u8,
        \\    up: []const u8,
        \\    down: []const u8,
        \\};
        \\pub const all = [_]Migration{
        \\
    ) catch @panic("OOM");

    var names = std.ArrayList([]const u8).empty;
    // The configure phase is cached: declare the scan so adding or removing a
    // migration file re-runs this configuration.
    b.dependOnDirectoryContents(b.path(migrations_dir));
    collect: {
        const io = b.graph.io;
        var dir = b.root.openDir(io, migrations_dir, .{ .iterate = true }) catch break :collect;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch @panic("failed to iterate the migrations directory")) |f| {
            if (f.kind == .file and std.mem.endsWith(u8, f.name, ".up.sql")) {
                names.append(a, a.dupe(u8, f.name) catch @panic("OOM")) catch @panic("OOM");
            }
        }
    }
    std.sort.heap([]const u8, names.items, {}, lessThan);

    for (names.items) |name| {
        const base = name[0 .. name.len - ".up.sql".len];
        const up = readMigration(b, migrations_dir, name);
        const down = readMigration(b, migrations_dir, b.fmt("{s}.down.sql", .{base}));
        src.appendSlice(a, "    .{ .version = \"") catch @panic("OOM");
        appendEscaped(b, &src, base);
        src.appendSlice(a, "\", .up = \"") catch @panic("OOM");
        appendEscaped(b, &src, up);
        src.appendSlice(a, "\", .down = \"") catch @panic("OOM");
        appendEscaped(b, &src, down);
        src.appendSlice(a, "\" },\n") catch @panic("OOM");
    }

    src.appendSlice(a, "};\n") catch @panic("OOM");
    return src.items;
}

fn readMigration(b: *std.Build, migrations_dir: []const u8, name: []const u8) []const u8 {
    const rel = b.pathJoin(&.{ migrations_dir, name });
    return b.root.root_dir.handle.readFileAlloc(b.graph.io, b.root.joinString(b.allocator, rel) catch @panic("OOM"), b.allocator, .limited(1024 * 1024)) catch
        @panic(b.fmt("failed to read migration file '{s}' (every .up.sql needs a matching .down.sql)", .{rel}));
}

fn appendEscaped(b: *std.Build, src: *std.ArrayList(u8), s: []const u8) void {
    const a = b.allocator;
    for (s) |c| {
        switch (c) {
            '\\' => src.appendSlice(a, "\\\\") catch @panic("OOM"),
            '"' => src.appendSlice(a, "\\\"") catch @panic("OOM"),
            '\n' => src.appendSlice(a, "\\n") catch @panic("OOM"),
            '\r' => src.appendSlice(a, "\\r") catch @panic("OOM"),
            '\t' => src.appendSlice(a, "\\t") catch @panic("OOM"),
            else => if (std.ascii.isPrint(c))
                src.append(a, c) catch @panic("OOM")
            else
                src.appendSlice(a, b.fmt("\\x{x:0>2}", .{c})) catch @panic("OOM"),
        }
    }
}
