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
//! deconstruct; behind a `RecordingTransport` when the config sets
//! `recording_dir`), and the app RouteContext instance used by `[param]`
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
const RecordingTransport = @import("recording_transport.zig").RecordingTransport;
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
        /// In front of `std_transport` when the config sets `recording_dir`.
        recording: ?*RecordingTransport = null,
        /// What `transportFac` hands out; set last, once the above are built.
        ready: ?transport_mod.Transport = null,
        context: Context = .{},

        /// A factory producing a narrowed view into the config matching just
        /// this driver's config section.
        /// @lifetime transient
        pub fn ourConfig(inj: *dep.DepCtx, config: *Config) !*OurConfig {
            return Resolver(Config).resolveRef(inj, subpath, config);
        }

        /// The shared transport: one std.http.Client per driver instance,
        /// keep-alive pooled, threadsafe — the request pool's workers and
        /// sync invoke all go through it. With `recording_dir` set, a
        /// `RecordingTransport` in front of it records every call (the file
        /// is created here: a directory it can't create fails the driver).
        /// @lifetime static
        pub fn transportFac(self: *@This(), io: std.Io, persistent_owner: *PersistentAllocator, config: *OurConfig) !transport_mod.Transport {
            if (self.ready) |tp| {
                @branchHint(.likely);
                return tp;
            }

            try self.lock.mutex.lock(io);
            defer self.lock.mutex.unlock(io);

            if (self.ready) |tp| {
                @branchHint(.cold);
                return tp;
            }

            const allocator = try persistent_owner.allocatorFor("http_client:" ++ key_name ++ ":transport");
            self.std_transport = try StdTransport.init(io, allocator, config);
            errdefer {
                self.std_transport.?.deinit();
                self.std_transport = null;
            }
            var tp = self.std_transport.?.transport();
            if (config.recording_dir) |dir| {
                self.recording = try RecordingTransport.create(io, allocator, tp, dir, key_name);
                tp = self.recording.?.transport();
            }
            self.ready = tp;
            return tp;
        }

        pub fn deconstruct(self: *@This()) void {
            if (self.recording) |rec| rec.destroy();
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
