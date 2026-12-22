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

//! `zettel-compile [--command FILE] DFL ZIG PACKAGE-DIR [ARG...]`: run a DFL
//! package's project compiler (`dfl` with Zettel's extension linked in) on
//! ARG...
//!
//! build.zig runs this in place of Zettel's removed Zig build API
//! (`schemaModule`, `addLockSteps`; zettel docs/migration-notes.md, "The lock
//! steps"). It asks `DFL compiler --zig ZIG`, run in PACKAGE-DIR (a directory
//! with a `package.dfl` that depends on `zettel`), for the command of the
//! package's project compiler, one argument a line, then runs that command
//! with ARG... appended in this process's own directory, so that relative
//! paths among ARG... mean what the caller meant. The compiler's output is
//! shown only when it fails: a schema compile that succeeds prints infos
//! (std's narrowed returns) that are noise in a `zig build`.
//!
//! With no ARG it checks pkgdfl.lock against every package file `dfl
//! compiler` resolves, failing when they disagree, and writes the project
//! compiler's command, whose path changes with Zettel's extension sources,
//! to `--command`'s FILE. build.zig does that on every build, which Zig's
//! cache cannot do for files it does not know of. A FILE that holds the
//! command already is left alone: Zig's cache takes an input written again
//! as changed, whatever is in it.
//!
//! Exit status: the compiler's; 1 when dfl or the compiler cannot be run.

const std = @import("std");

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    var args = (try init.minimal.args.toSlice(arena))[1..];
    var command_file: ?[]const u8 = null;
    if (args.len >= 2 and std.mem.eql(u8, args[0], "--command")) {
        command_file = args[1];
        args = args[2..];
    }
    if (args.len < 3) {
        std.debug.print("usage: zettel-compile [--command FILE] DFL ZIG PACKAGE-DIR [ARG...]\n", .{});
        return 1;
    }
    const dfl = args[0];
    const zig = args[1];
    const package_dir = args[2];
    const compiler_args = args[3..];

    const asked = std.process.run(arena, io, .{
        .argv = &.{ dfl, "compiler", "--zig", zig },
        .cwd = .{ .path = package_dir },
    }) catch |err| {
        std.debug.print(
            "zettel-compile: cannot run dfl ('{s}'): {t}. Put dfl on PATH or pass zig build --search-prefix DIR; " ++
                "the package's README.md says how to get the dfl Zettel pins.\n",
            .{ dfl, err },
        );
        return 1;
    };
    if (!asked.term.success()) {
        std.debug.print("zettel-compile: `dfl compiler` in {s} {f}:\n{s}{s}", .{ package_dir, asked.term, asked.stdout, asked.stderr });
        return 1;
    }

    var argv: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.tokenizeAny(u8, asked.stdout, "\r\n");
    while (lines.next()) |line| try argv.append(arena, line);
    if (argv.items.len == 0) {
        std.debug.print("zettel-compile: `dfl compiler` in {s} printed no command:\n{s}", .{ package_dir, asked.stderr });
        return 1;
    }
    if (compiler_args.len == 0) {
        const file = command_file orelse return 0;
        const cwd = std.Io.Dir.cwd();
        if (cwd.readFileAlloc(io, file, arena, .limited(64 * 1024))) |held| {
            if (std.mem.eql(u8, held, asked.stdout)) return 0;
        } else |_| {}
        try cwd.writeFile(io, .{ .sub_path = file, .data = asked.stdout });
        return 0;
    }
    for (compiler_args) |arg| try argv.append(arena, arg);

    const ran = std.process.run(arena, io, .{ .argv = argv.items }) catch |err| {
        std.debug.print("zettel-compile: cannot run the project compiler '{s}': {t}\n", .{ argv.items[0], err });
        return 1;
    };
    if (ran.term.success()) return 0;
    std.debug.print("zettel-compile: the project compiler {f}:\n{s}{s}", .{ ran.term, ran.stdout, ran.stderr });
    return switch (ran.term) {
        .exited => |code| if (code == 0) 1 else code,
        else => 1,
    };
}
