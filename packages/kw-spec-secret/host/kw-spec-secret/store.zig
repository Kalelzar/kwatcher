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

//! A client of a secret store (kw-protocol, `src/secret/SECRET.md`): a kwatcher
//! application with the framework's protocols `.client_registration` and
//! `.secret`, whose own part is a job that asks for one secret until it is
//! there. It runs for one `fetch`.

const std = @import("std");
const core = @import("kw-core");
const kwatcher = @import("kwatcher");
const amqp = @import("kw-amqp");
const cron = @import("kw-cron");
const protocol = @import("kw-protocol");
const Config = @import("config.zig").Config;

const client_info: core.schema.Client.V1 = .{ .name = "kw-spec-secret", .version = "0.1.0" };

const protocols: []const protocol.Kind = &.{ .client_registration, .secret };

/// What the protocols' routes go by.
const RouteContext = struct {
    client: protocol.client_registration.registry = .{ .assigned_id = null },
    secrets: protocol.secret.registry = .{},
};

/// The secret that is asked for.
const Wanted = struct {
    identifier: []const u8,
    /// Where `secret` is put.
    allocator: std.mem.Allocator,
    secret: ?[]const u8 = null,
    /// How often the job ran.
    ticks: u32 = 0,
    /// The secret came, or the application is over.
    done: std.Io.Event = .unset,
};

/// A request that no store answered is sent again after so many seconds: a
/// store says nothing when it declines, and an answer that comes before the
/// queue for it is bound is lost.
const ask_again_s = 5;

const Jobs = struct {
    pub fn @"ask_store * * * * * *"(wanted: *Wanted, secrets: *protocol.secret.registry, io: std.Io, inj: *core.deps.DepCtx) !void {
        if (wanted.secret != null) return;
        // The consumer that runs this is also the one that puts secrets there,
        // so none is replaced while it is copied.
        if (secrets.get(io, wanted.identifier)) |secret| {
            wanted.secret = try wanted.allocator.dupe(u8, secret);
            return wanted.done.set(io);
        }
        defer wanted.ticks += 1;
        if (wanted.ticks % ask_again_s != 0) return;
        const scheduler = try inj.require(protocol.secret.Scheduler);
        try scheduler.publish(.{ .@"secret-get" = .{wanted.identifier} }, .{ .inj = inj });
    }
};

const drivers = core.DriverRegistry.new()
    .client(client_info)
    .lifecycle(protocol.use(struct {
        pub const kind = .internal;
    }, protocols, RouteContext))
    .registerHandler(amqp.Driver.new(.amqp)
        .config("driver.amqp")
        .listen(true)
        .jobs(1)
        .routes(protocol.use(struct {
            pub const kind = .amqp;
        }, protocols, RouteContext))
        .build())
    .registerHandler(cron.Driver.new(.cron)
    .listen(true)
    .jobs(1)
    .routes(cron.From(Jobs) ++ protocol.use(struct {
        pub const kind = .cron;
    }, protocols, RouteContext))
    .build());

/// What gives a protocol's routes the scheduler of the broker's mount.
fn Shim(comptime Scheduler: type) type {
    return amqp.BridgeShimCtx(Scheduler, drivers.Schedulers()[@backingInt(@as(drivers.DriverKeys(), .amqp))]);
}

/// The application's config, with each part where the framework looks for it.
const App = struct {
    server: kwatcher.server.Config,
    driver: struct { amqp: core.config.BaseConfig },
    protocols: struct {
        client_registration: protocol.client_registration.Config,
        secret: protocol.secret.Config,
    },
};

/// The client's Ed25519 key, which a store knows it by.
pub const Key = struct {
    kid: [protocol.secret.crypto.kid_hex_len]u8,
    /// There was none before.
    made: bool,

    /// The one at `path`, made when there is none, for its owner alone where
    /// files have modes.
    pub fn at(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, path: []const u8) !Key {
        const made = if (std.Io.Dir.cwd().access(io, path, .{})) |_| false else |err| err == error.FileNotFound;
        var registry: protocol.secret.registry = .{};
        defer registry.deinit(gpa);
        _ = try registry.ensureKeys(io, environ, gpa, path);
        return .{ .kid = registry.kid_hex, .made = made };
    }
};

/// The secret `identifier` of the store that `config` leads to, in `gpa`; null
/// when none came within `config.timeout_ms`. What the framework records of
/// its run, no secret among it, is in a directory that is removed after it.
pub fn fetch(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, config: Config, identifier: []const u8) !?[]const u8 {
    // The framework does not free all that it takes.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const tmp = environ.get("TMPDIR") orelse environ.get("TEMP") orelse environ.get("TMP") orelse "/tmp";
    var nonce: u64 = undefined;
    io.random(std.mem.asBytes(&nonce));
    const dir = try std.fs.path.join(arena, &.{ tmp, try arena.print("kw-spec-secret-{x:0>16}", .{nonce}) });
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch |err| std.log.warn("kw-spec-secret: could not remove {s}: {t}", .{ dir, err });

    var app: App = .{
        .server = .{ .kwev = .{ .base_dir = dir } },
        .driver = .{ .amqp = config.driver.amqp },
        .protocols = .{ .client_registration = config.protocols.client_registration, .secret = config.protocols.secret },
    };
    app.driver.amqp.config.recording_dir = dir;
    // The application ends once it has tried all calls to the broker that are
    // left, some 30 where that one hangs.
    const seconds = &app.driver.amqp.config.timeout.seconds;
    seconds.* = std.math.clamp(seconds.*, 1, std.math.lossyCast(i32, config.timeout_ms / 10 / std.time.ms_per_s + 1));

    var persistent = core.mem.PersistentAllocator.init(io, arena);
    defer persistent.deinit();
    const root = try persistent.suballocator("kw-spec-secret");
    const di = try root.suballocator("di");
    var wanted: Wanted = .{ .identifier = identifier, .allocator = gpa };
    errdefer if (wanted.secret) |secret| gpa.free(secret);
    var owned = struct {
        persistent: *core.mem.PersistentAllocator,
        wanted: *Wanted,
        // A field, as the routes take it both by value and by pointer.
        context: RouteContext = .{},
    }{ .persistent = &persistent, .wanted = &wanted };
    // Those of `protocol.deps` are the process's, and stay with the scheduler of
    // its first application; what is bound last is taken in their place.
    var shims = struct {
        client: Shim(protocol.client_registration.Scheduler) = .{},
        secrets: Shim(protocol.secret.Scheduler) = .{},
    }{};
    const secrets_allocator = try root.allocatorFor("secrets");
    defer owned.context.secrets.deinit(secrets_allocator);
    var defaults = kwatcher.default.Static(App, client_info).init(io, app, arena);

    var deps = kwatcher.default.bindDefault(
        core.deps.DependencyContainer(App).new(io, drivers, di).static(.all, &owned),
        .all,
        &defaults,
    )
        .with(.all, kwatcher.default.config(kwatcher.server.Config, "server"), di)
        .with(.amqp, amqp.defaultFor(drivers, struct {}), di)
        .with(.amqp, protocol.deps(drivers, RouteContext, protocols), di)
        .static(.all, &shims);

    // With one consumer, which `ask_store` relies on.
    var server = kwatcher.server.Server(@TypeOf(deps), drivers).init(io, environ, root, deps, 1) catch |err| {
        deps.deinit(di);
        return err;
    };
    defer server.deinit();
    const Serving = struct {
        fn run(s: *@TypeOf(server), done: *std.Io.Event) anyerror!void {
            defer done.set(s.io);
            try s.start();
        }
    };
    var serving = try io.concurrent(Serving.run, .{ &server, &wanted.done });
    const waited = wanted.done.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(config.timeout_ms), .clock = .awake } });
    server.stop();
    try serving.await(io);
    waited catch |err| switch (err) {
        error.Timeout => {},
        error.Canceled => return err,
    };
    return wanted.secret;
}
