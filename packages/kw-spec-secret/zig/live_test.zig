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

//! Builds the harness of test/live-specs and runs its spec where no broker
//! listens and with configs that are wrong:
//!
//!   live_test DFL     (in the package's directory)
//!
//! Each run ends in `environment`, exit status 3, before a SUT is started. Its
//! standard error says why, and has no secret of the config. The first run that
//! reads a config makes the key and says its kid; the next has the same.

const std = @import("std");

const package = "test/live-specs";
const spec = "a-user-has-a-refresh-token";
/// Where the config and the key are.
const work = "zig/.zig-cache/live_test";
const config = work ++ "/kwspec.json";

/// What no output may have.
const secrets = [_][]const u8{ "br0ker-s3cr3t", "cl1ent-s3cr3t" };

const login = "\"credentials\":{\"username\":\"harness\",\"password\":\"br0ker-s3cr3t\"}";
const keycloak = "\"keycloak\":{\"upstream\":\"http://127.0.0.1:1\",\"client_id\":\"kwspec\",\"client_secret\":\"cl1ent-s3cr3t\"}";
/// Nothing listens on port 1.
const no_broker = "{\"driver\":{\"amqp\":{\"server\":{\"host\":\"127.0.0.1\",\"port\":1}," ++ login ++ "}}," ++ keycloak ++ ",\"timeout_ms\":2000}";

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const cwd = std.Io.Dir.cwd();
    const args = try init.minimal.args.toSlice(arena);

    const built = try std.process.run(arena, io, .{ .argv = &.{ args[1], "build", "harness" }, .cwd = .{ .path = package } });
    const said = "executable 'harness' (";
    const at = std.mem.find(u8, built.stderr, said);
    if (!built.term.success() or at == null) {
        std.debug.print("live_test: dfl build of {s} fails:\n{s}\n", .{ package, built.stderr });
        return 1;
    }
    const cache = std.mem.cutScalar(u8, built.stderr[at.? + said.len ..], ')').?[0];
    const harness = try arena.print("{s}/{s}/zig-out/bin/harness{s}", .{ package, cache, @import("builtin").target.exeFileExt() });

    try cwd.deleteTree(io, work);
    try cwd.createDirPath(io, work);
    var failures: usize = 0;
    var kid: []const u8 = "";
    const did_not_come = "kw-spec-secret: the secret 'kw-secret-test-user' did not come in 2000 ms: the broker 127.0.0.1:1 is not reached, no secret store is there, or none gives it to the kid ";
    const made = "kw-spec-secret: made the key " ++ work ++ "/kwspec.ed25519; allow-list its kid in the secret store: ";
    for ([_]struct { text: ?[]const u8, says: []const u8, makes: bool = false }{
        .{ .text = null, .says = "kw-spec-secret: the harness was given no --secret-config FILE\n" },
        .{ .text = "{\"driver\":{\"amqp\":{\"credentials\":{\"password\":\"br0ker-s3cr3t\"}}}," ++ keycloak ++ "}", .says = "kw-spec-secret: the config " ++ config ++ ": `driver.amqp.credentials.username` is missing\n" },
        .{ .text = no_broker, .says = did_not_come, .makes = true },
        .{ .text = no_broker, .says = did_not_come },
    }, 0..) |case, i| {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{ harness, "--spec", spec, "--seed", "7", "--sut", "no-such-sut" });
        if (case.text) |text| {
            try cwd.writeFile(io, .{ .sub_path = config, .data = text });
            try argv.appendSlice(arena, &.{ "--secret-config", config });
        }
        const got = try std.process.run(arena, io, .{ .argv = argv.items });
        var wrong = !std.meta.eql(got.term, .{ .exited = 3 });
        for (secrets) |secret| for ([_][]const u8{ got.stdout, got.stderr }) |text| {
            wrong = wrong or std.mem.find(u8, text, secret) != null;
        };
        for ([_][]const u8{ case.says, "environment: the spec '" ++ spec ++ "': live-refresh-token made no value for the live argument rt of its case 1 of 5, seed 7\n" }) |text| {
            wrong = wrong or std.mem.find(u8, got.stderr, text) == null;
        }
        const makes = after(got.stderr, made);
        wrong = wrong or (makes.len > 0) != case.makes;
        if (case.makes) kid = makes;
        if (case.says.ptr == did_not_come.ptr) wrong = wrong or kid.len != 64 or !std.mem.eql(u8, after(got.stderr, did_not_come), kid);
        if (!wrong) continue;
        failures += 1;
        std.debug.print("live_test: run {d}: {f}\n{s}{s}\n", .{ i + 1, got.term, got.stdout, got.stderr });
    }
    return @intFromBool(failures > 0);
}

/// What follows `start` in `text`, to the end of the line; nothing without it.
fn after(text: []const u8, start: []const u8) []const u8 {
    const at = std.mem.find(u8, text, start) orelse return "";
    return std.mem.sliceTo(text[at + start.len ..], '\n');
}
