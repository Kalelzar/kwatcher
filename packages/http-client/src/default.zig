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

//! Default DI wiring for an egress driver instance:
//!
//! ```zig
//! .with(.github, client.defaultFor(drivers.drivers, RouteContext), allocator)
//! ```
//!
//! Registers, in the driver's own category: the narrowed driver config (the
//! path is recovered from the driver itself — no repetition), the shared
//! `StdTransport` behind the `Transport` vtable (built lazily, torn down at
//! deconstruct), and the app RouteContext instance used by `[param]`
//! segments.

const std = @import("std");
const PersistentAllocator = @import("kw-core").mem.PersistentAllocator;
const TaggedAllocator = @import("kw-core").mem.TaggedAllocator;

const dep = @import("kw-core").deps;
const DriverRegistry = @import("kw-core").driver.Drivers;
const Resolver = @import("kw-core").resolver.Resolver;

const config_mod = @import("config.zig");
const transport_mod = @import("transport.zig");
const StdTransport = @import("std_transport.zig").StdTransport;
const engine = @import("engine.zig");

/// The static dependency context for one egress driver instance.
pub fn Static(comptime Context: type, comptime Config: type, comptime subpath: []const u8, comptime key_name: []const u8) type {
    const OurConfig = Resolver(Config).resolveType(subpath);
    if (OurConfig != config_mod.Config) {
        @compileError("Config mismatch: the '" ++ subpath ++
            "' section of the app config must be kw-http-client's Config struct");
    }
    return struct {
        const Lock = struct { mutex: std.Io.Mutex = .init };
        lock: Lock = .{},
        std_transport: ?StdTransport = null,
        context: Context = .{},

        /// A factory producing a narrowed view into the config matching just
        /// this driver's config section.
        /// @lifetime transient
        pub fn ourConfig(inj: *dep.DepCtx, config: *Config) !*OurConfig {
            return Resolver(Config).resolveRef(inj, subpath, config);
        }

        /// The shared transport: one std.http.Client per driver instance,
        /// keep-alive pooled, threadsafe — the request pool's workers and
        /// sync invoke all go through it.
        /// @lifetime static
        pub fn transportFac(self: *@This(), io: std.Io, persistent_owner: *PersistentAllocator, config: *OurConfig) !transport_mod.Transport {
            if (self.std_transport) |*tp| {
                @branchHint(.likely);
                return tp.transport();
            }

            try self.lock.mutex.lock(io);
            defer self.lock.mutex.unlock(io);

            if (self.std_transport) |*tp| {
                @branchHint(.cold);
                return tp.transport();
            }

            const allocator = try persistent_owner.allocatorFor("http_client:" ++ key_name ++ ":transport");
            self.std_transport = try StdTransport.init(io, allocator, config);
            return self.std_transport.?.transport();
        }

        pub fn deconstruct(self: *@This()) void {
            if (self.std_transport) |*tp| tp.deinit();
        }
    };
}

/// The standard DepHub extension for one egress driver: the category IS the
/// driver key, and the config path is recovered from the driver itself.
pub fn defaultFor(comptime drv: DriverRegistry, comptime Context: type) type {
    return struct {
        pub fn apply(
            dephub: anytype,
            comptime category: anytype,
            allocator: TaggedAllocator,
            comptime Config: type,
        ) Return(category, Config, @TypeOf(dephub)) {
            _ = allocator;
            const Us = drv.get(category);
            const S = Static(Context, Config, Us.config_path, @tagName(category));
            const H = struct {
                var s = S{};
            };
            return dephub
                .static(category, &H.s)
                .scoped(category, engine.RequestArena);
        }

        pub fn Return(comptime category: anytype, comptime Config: type, comptime DH: type) type {
            const Us = drv.get(category);
            return DH
                .Static(category, *Static(Context, Config, Us.config_path, @tagName(category)))
                .Scoped(category, engine.RequestArena);
        }
    };
}
