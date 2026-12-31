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

//! The FILE of the harness's `--secret-config`: JSON, shaped as the config of a
//! kwatcher application is. What is wrong with one is said with the path of the
//! field, `driver.amqp.credentials.password`, and never with its value.

const std = @import("std");
const core = @import("kw-core");
const protocol = @import("kw-protocol");

pub const Config = struct {
    driver: struct {
        amqp: core.config.BaseConfig,
    },
    protocols: struct {
        client_registration: protocol.client_registration.Config = .{},
        /// `key_path` is from the directory of FILE. Without one the key is
        /// beside FILE, and has its name with `.ed25519` for the extension.
        secret: protocol.secret.Config = .{},
    } = .{},
    keycloak: Keycloak,
    /// How long the store has to give a password, in ms, and then the
    /// provider to make a token.
    timeout_ms: u32 = 30_000,
};

/// The test client that tokens are made for.
pub const Keycloak = struct {
    /// The provider's origin, as an `:upstream` is written.
    upstream: []const u8,
    realm: []const u8 = "local",
    client_id: []const u8,
    /// Null for a public client.
    client_secret: ?[]const u8 = null,
};

pub const Read = union(enum) {
    config: Config,
    /// What is wrong, as text for the user.
    wrong: []const u8,
};

/// The config that `text` is, the content of the file at `file`; all of it in
/// `arena`. Its `key_path` is there, and is from the working directory.
pub fn read(arena: std.mem.Allocator, file: []const u8, text: []const u8) error{OutOfMemory}!Read {
    var scanner: std.json.Scanner = .initCompleteInput(arena, text);
    var at: std.json.Diagnostics = .{};
    scanner.enableDiagnostics(&at);
    const value = std.json.parseFromTokenSourceLeaky(std.json.Value, arena, &scanner, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => wrong(arena, "is not JSON: line {d}, column {d}", .{ at.getLine(), at.getColumn() }),
    };
    if (try faultOf(Config, arena, value, "")) |fault| return .{ .wrong = fault };
    var config = std.json.parseFromValueLeaky(Config, arena, value, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        // `faultOf` has read each field.
        else => wrong(arena, "is no config: {t}", .{err}),
    };

    if (!isOrigin(config.keycloak.upstream)) return wrong(arena, "`keycloak.upstream` is not an origin, http://HOST[:PORT] or https://HOST[:PORT]", .{});
    inline for (.{ "realm", "client_id" }) |name| {
        if (@field(config.keycloak, name).len == 0) return wrong(arena, "`keycloak.{s}` is empty", .{name});
    }
    if (config.timeout_ms == 0) return wrong(arena, "`timeout_ms` is 0", .{});

    const key_path = &config.protocols.secret.key_path;
    if (key_path.*) |path| {
        if (path.len == 0) return wrong(arena, "`protocols.secret.key_path` is empty", .{});
        key_path.* = try std.fs.path.resolve(arena, &.{ std.fs.path.dirname(file) orelse ".", path });
    } else key_path.* = try arena.print("{s}.ed25519", .{file[0 .. file.len - std.fs.path.extension(file).len]});
    return .{ .config = config };
}

fn wrong(arena: std.mem.Allocator, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!Read {
    return .{ .wrong = try arena.print(fmt, args) };
}

/// Why `value`, which is at `path`, is no `T`; null when it is one.
fn faultOf(comptime T: type, arena: std.mem.Allocator, value: std.json.Value, path: []const u8) error{OutOfMemory}!?[]const u8 {
    if (@typeInfo(T) != .@"struct") {
        _ = std.json.parseFromValueLeaky(T, arena, value, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return try arena.print("`{s}` is not {s}", .{ path, comptime nameOf(T) }),
        };
        return null;
    }
    const object = switch (value) {
        .object => |object| object,
        else => return if (path.len == 0) "is not a JSON object" else try arena.print("`{s}` is not an object", .{path}),
    };
    const dot = if (path.len == 0) "" else ".";
    for (object.keys()) |key| {
        inline for (comptime core.meta.fields(T)) |f| {
            if (std.mem.eql(u8, key, f.name)) break;
        } else return try arena.print("`{s}{s}{s}` is no field of a config", .{ path, dot, key });
    }
    inline for (comptime core.meta.fields(T)) |f| {
        const name = try arena.print("{s}{s}{s}", .{ path, dot, f.name });
        if (object.get(f.name)) |of| {
            if (try faultOf(f.type, arena, of, name)) |fault| return fault;
        } else if (f.default_value_ptr == null) return try arena.print("`{s}` is missing", .{name});
    }
    return null;
}

fn nameOf(comptime T: type) []const u8 {
    return switch (@typeInfo(T)) {
        .optional => |o| nameOf(o.child) ++ " or null",
        .int => std.fmt.comptimePrint("an integer from {d} to {d}", .{ std.math.minInt(T), std.math.maxInt(T) }),
        .bool => "true or false",
        else => if (T == []const u8) "a string" else @compileError("a field of the config is a " ++ @typeName(T)),
    };
}

/// Whether `url` says where the provider is and nothing else, as the
/// `:upstream` of a suite does.
fn isOrigin(url: []const u8) bool {
    const uri = std.Uri.parse(url) catch return false;
    if (!std.mem.eql(u8, uri.scheme, "http") and !std.mem.eql(u8, uri.scheme, "https")) return false;
    if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null) return false;
    const path = switch (uri.path) {
        .raw, .percent_encoded => |text| text,
    };
    var host: [std.Io.net.HostName.max_len]u8 = undefined;
    _ = std.Io.net.HostName.fromUri(uri, &host) catch return false;
    return uri.port != 0 and (path.len == 0 or std.mem.eql(u8, path, "/"));
}

// ---------------------------------------------------------------------------

const testing = std.testing;

/// The least there is in a config.
const least =
    \\{"driver":{"amqp":{"credentials":{"username":"harness","password":"hunter2"}}},
    \\ "keycloak":{"upstream":"https://auth.example","client_id":"kwspec"}}
;

test "a config has the shape of an application's, and a key beside it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const config = (try read(arena, "dir/kwspec.json", least)).config;
    try testing.expectEqualStrings("localhost", config.driver.amqp.server.host);
    try testing.expectEqual(5672, config.driver.amqp.server.port);
    try testing.expectEqualStrings("hunter2", config.driver.amqp.credentials.password);
    try testing.expectEqualStrings("local", config.keycloak.realm);
    try testing.expectEqual(null, config.keycloak.client_secret);
    try testing.expectEqualStrings("dir/kwspec.ed25519", config.protocols.secret.key_path.?);
    try testing.expectEqualStrings("kwspec.ed25519", (try read(arena, "kwspec", least)).config.protocols.secret.key_path.?);

    const absolute = if (@import("builtin").os.tag == .windows) "C:\\keys\\seed" else "/keys/seed";
    for ([_][2][]const u8{ .{ "keys/seed", "dir/keys/seed" }, .{ absolute, absolute } }) |case| {
        const text = try arena.print("{{\"protocols\":{{\"secret\":{{\"key_path\":{f}}}}},{s}", .{ std.json.fmt(case[0], .{}), least[1..] });
        const wanted = try std.fs.path.resolve(arena, &.{case[1]});
        try testing.expectEqualStrings(wanted, (try read(arena, "dir/kwspec.json", text)).config.protocols.secret.key_path.?);
    }
}

test "what is wrong with a config names the field, and not its value" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const login = "\"credentials\":{\"username\":\"harness\",\"password\":\"hunter2\"}";
    const amqp = "\"driver\":{\"amqp\":{" ++ login ++ "}}";
    const keycloak = "\"keycloak\":{\"upstream\":\"https://auth.example\",\"client_id\":\"kwspec\"}";
    const no_origin = "`keycloak.upstream` is not an origin, http://HOST[:PORT] or https://HOST[:PORT]";
    for ([_][2][]const u8{
        .{ "", "is not JSON: line 1, column " },
        .{ "{\"driver\":\n hunter2}", "is not JSON: line 2, column " },
        .{ "[\"hunter2\"]", "is not a JSON object" },
        .{ "{" ++ keycloak ++ "}", "`driver` is missing" },
        .{ "{" ++ amqp ++ "}", "`keycloak` is missing" },
        .{ "{\"driver\":{\"amqp\":{\"credentials\":{\"password\":\"hunter2\"}}}," ++ keycloak ++ "}", "`driver.amqp.credentials.username` is missing" },
        .{ "{\"driver\":{\"amqp\":{\"credentials\":{\"username\":\"a\",\"password\":{\"hunter2\":1}}}}," ++ keycloak ++ "}", "`driver.amqp.credentials.password` is not a string" },
        .{ "{\"driver\":{\"amqp\":{\"server\":{\"port\":\"hunter2\"}," ++ login ++ "}}," ++ keycloak ++ "}", "`driver.amqp.server.port` is not an integer from -2147483648 to 2147483647" },
        .{ "{\"driver\":{\"amqp\":{\"credentials\":\"hunter2\"}}," ++ keycloak ++ "}", "`driver.amqp.credentials` is not an object" },
        .{ "{\"driver\":{\"amqp\":{\"login\":\"hunter2\"," ++ login ++ "}}," ++ keycloak ++ "}", "`driver.amqp.login` is no field of a config" },
        .{ "{" ++ amqp ++ "," ++ keycloak ++ ",\"timeout\":1}", "`timeout` is no field of a config" },
        .{ "{" ++ amqp ++ "," ++ keycloak ++ ",\"timeout_ms\":0}", "`timeout_ms` is 0" },
        .{ "{" ++ amqp ++ "," ++ keycloak ++ ",\"timeout_ms\":-1}", "`timeout_ms` is not an integer from 0 to 4294967295" },
        .{ "{" ++ amqp ++ "," ++ keycloak ++ ",\"protocols\":{\"secret\":{\"key_path\":\"\"}}}", "`protocols.secret.key_path` is empty" },
        .{ "{" ++ amqp ++ ",\"keycloak\":{\"upstream\":\"https://auth.example\"}}", "`keycloak.client_id` is missing" },
        .{ "{" ++ amqp ++ ",\"keycloak\":{\"upstream\":\"https://auth.example\",\"client_id\":\"\"}}", "`keycloak.client_id` is empty" },
        .{ "{" ++ amqp ++ ",\"keycloak\":{\"upstream\":\"https://auth.example\",\"client_id\":\"a\",\"realm\":\"\"}}", "`keycloak.realm` is empty" },
        .{ "{" ++ amqp ++ ",\"keycloak\":{\"upstream\":\"https://auth.example\",\"client_id\":\"a\",\"client_secret\":{\"hunter2\":1}}}", "`keycloak.client_secret` is not a string or null" },
        .{ "{" ++ amqp ++ ",\"keycloak\":{\"upstream\":\"https://auth.example/hunter2\",\"client_id\":\"a\"}}", no_origin },
        .{ "{" ++ amqp ++ ",\"keycloak\":{\"upstream\":\"auth.example\",\"client_id\":\"a\"}}", no_origin },
    }) |case| switch (try read(arena, "kwspec.json", case[0])) {
        .config => {
            std.debug.print("{s} is a config\n", .{case[0]});
            return error.TestExpectedError;
        },
        .wrong => |text| {
            // The column is std's to say.
            if (std.mem.endsWith(u8, case[1], " ")) try testing.expectStringStartsWith(text, case[1]) else try testing.expectEqualStrings(case[1], text);
            try testing.expect(std.mem.find(u8, text, "hunter2") == null);
        },
    };
}
