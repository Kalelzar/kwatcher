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
const log = std.log.scoped(.kwatcher_config);
const c = std.c;
const klib = @import("klib");

const meta = klib.meta;
const config = klib.config;

// FIXME: This is the AMPQ config. It belongs with the AMQP driver.
// This is a holdover from when Kwatcher was AMQP-only (v1)
pub const BaseConfig = struct {
    server: struct {
        host: []const u8 = "localhost",
        port: i32 = 5672,
        /// Seconds between AMQP heartbeats; the broker drops a connection it
        /// hears nothing from for about two of them. 0 turns them off.
        heartbeat: i32 = 5,
    } = .{},
    credentials: struct {
        username: []const u8,
        password: []const u8,
    },
    /// FIXME: This doesn't belong here. We need a separate base config that can hold stuff like this.
    user: struct {
        // If left null it will be auto-generated from hostname + user name
        // Only override if you want to do some data correlation based on user id
        // such as, say, you have a Spotify/MPD watcher running on a PI since it doesn't need to be on
        // your every system as you only have one Spotify account to listen to anyway, but want to attribute
        // the spotify data to yourself.
        // Or, you have multiple of the same watcher running on the same box under the same account and you want to track them differently.
        id: ?[]const u8 = null,
    } = .{},
    config: struct {
        debug: bool = false,
        recording_dir: []const u8 = ".recording",
        /// Rotate durable recordings once they grow past this many bytes.
        recording_max_bytes: u64 = 1024 * 1024,
        /// How many deliveries the broker hands each consumer before it
        /// waits for one to be settled. 1 is one at a time; 0 is no limit.
        prefetch: u16 = 200,
        heartbeat_interval: u64 = std.time.ns_per_s * 5, //nanoseconds. TODO: Update name.
        polling_interval: u64 = std.time.ns_per_s / 2, //nanoseconds. TODO: Update name.
        timeout: struct {
            const Self = @This();
            seconds: i32 = 60,
            microseconds: i32 = 0,

            pub fn toTimeval(self: Self) c.timeval {
                return c.timeval{
                    .sec = self.seconds,
                    .usec = self.microseconds,
                };
            }
        } = .{},
    } = .{},
};

/// Extend a config with an extension.
/// @deprecated This is legacy code.
pub fn Config(comptime Extension: type) type {
    return config.Config(BaseConfig, Extension);
}

/// FIXME: This used to be part of a system that allowed configuration to be loaded from mulitple files.
/// The idea is neat though so we should resurrect it even if this implementation was shite.
/// FIXME: If we do reuse something like this... We should really generate it from the fucking BaseConfig above.
pub const _BaseNullable = config.validate(BaseConfig, struct {
    server: struct {
        host: ?[]const u8 = null,
        port: ?i32 = null,
        heartbeat: ?i32 = null,
    } = .{},
    credentials: struct {
        username: ?[]const u8 = null,
        password: ?[]const u8 = null,
    } = .{},
    user: struct {
        id: ?[]const u8 = null,
    } = .{},
    config: struct {
        debug: ?bool = null,
        recording_dir: ?[]const u8 = null,
        recording_max_bytes: ?u64 = null,
        prefetch: ?u16 = null,
        heartbeat_interval: ?u64 = null, //nanoseconds
        polling_interval: ?u64 = null, //nanoseconds
        timeout: struct {
            const Self = @This();
            seconds: ?i32 = null,
            microseconds: ?i32 = null,
        } = .{},
    } = .{},
});

/// Finds a config file.
pub fn findConfigFile(
    comptime ConfigType: type,
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    comptime config_name: []const u8,
) !?ConfigType {
    return config.findConfigFile(
        ConfigType,
        allocator,
        io,
        environ,
        "kwatcher",
        config_name,
    );
}

/// Updates a config file in place.
/// @deprecated Abominable. Kill it with fire.
pub fn findConfigToUpdate(
    conf_value: anytype,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    allocator: std.mem.Allocator,
    comptime config_name: []const u8,
) !void {
    try config.findConfigFileToUpdate(
        conf_value,
        io,
        environ,
        allocator,
        "kwatcher",
        config_name,
    );
}

/// Does a multi-file load of the config.
/// Would be cool if it worked again.
pub fn findConfigFileWithDefaults(
    comptime ConfigType: type,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    comptime config_name: []const u8,
    arena: *std.heap.ArenaAllocator,
) !config.Config(BaseConfig, ConfigType) {
    return config.findConfigFileWithDefaults(
        BaseConfig,
        _BaseNullable,
        ConfigType,
        io,
        environ,
        "kwatcher",
        "kwatcher",
        config_name,
        arena,
    );
}

// Ref all decls — Config requires an Extension structurally compatible with
// BaseConfig, so it can't be instantiated standalone here; it's exercised by the
// runtime/example with a real extension. refAllDeclsRecursive covers the rest.
comptime {
    metac.refAllDeclsRecursive(@This());
}
