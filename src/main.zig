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
const metac = @import("kw-core").meta;
const builtin = @import("builtin");

const core = @import("kw-core");
const kwatcher = @import("kwatcher");
const amqp = @import("kw-amqp");
const protocol = @import("kw-protocol");
const http = @import("kw-http");
const cron = @import("kw-cron");
const action = @import("kw-action");
const signal = @import("kw-signal");
const sqlite = @import("kw-sqlite");
const auth_oidc = @import("kw-auth-oidc");
const client = @import("kw-http-client");
const kw_config = @import("kw-config");

const build_options = @import("build_options");

// UI-less builds (-Dui=false) have none of the introspect modules wired into
// the module graph, so these @imports must only be analyzed in the taken
// branch — every use below is gated on `build_options.ui`.
const introspect = if (build_options.ui) @import("kw-introspect") else struct {};
const introspect_http = if (build_options.ui) @import("kw-introspect--http") else struct {};
const introspect_cron = if (build_options.ui) @import("kw-introspect--cron") else struct {};
const introspect_signal = if (build_options.ui) @import("kw-introspect--signal") else struct {};
const introspect_sqlite = if (build_options.ui) @import("kw-introspect--sqlite") else struct {};

const docs = @import("kw-gen--docs");

pub const std_options = std.Options{
    .log_scope_levels = &[_]std.log.ScopeLevel{
        .{ .scope = .dependency, .level = .info },
        .{ .scope = .server, .level = .info },
        .{ .scope = .amqp_client, .level = .info },
        .{ .scope = .circuit_breaker_client, .level = .warn },
        .{ .scope = .intern_fmt_cache, .level = .warn },
        .{ .scope = .replay, .level = .info },
        .{ .scope = .client, .level = .info },
        .{ .scope = .example, .level = .info },
    },
};

const log = std.log.scoped(.example);

// ============================================================================
// Configuration
// ============================================================================

/// The application configuration schema.
/// This maps to a JSON config file (e.g., example.json)
pub const Config = struct {
    server: kwatcher.server.Config = .{},
    driver: struct {
        amqp: core.config.BaseConfig,
        public: http.Config,
        /// Defaulted so the UI-less config file can omit it (the private
        /// mount only exists in UI builds).
        private: http.Config = .{},
        sqlite: sqlite.Config = .{},
        /// Egress loopback driver (kw-http-client demo): talks back into our
        /// own public ingress, so it works without any external upstream.
        loopback: client.Config = .{ .base_uri = "http://localhost:2000" },
        /// Egress driver for the OIDC provider: discovery + JWKS refreshes
        /// ride the event queue (recorded IdP traffic). base_uri is the
        /// IdP *origin*; the well-known path comes from `auth.well_known`.
        oidc: client.Config = .{ .base_uri = "http://localhost:8080" },
    },
    middleware: struct {
        cors: http.middleware.Cors.Config,
    },
    /// OIDC bearer-token verification settings for the routes wrapped in
    /// `WithAuth` below. Defaults point at a local dev Keycloak realm;
    /// override in the JSON for a real provider.
    auth: auth_oidc.Settings = .{
        .well_known = "http://localhost:8080/realms/kwatcher/.well-known/openid-configuration",
        .audience = "kwatcher",
    },
    /// IntrospectUI-only knobs — deliberately separate from `auth`: the UI
    /// is its own application with its own OIDC client/audience. The whole
    /// section only exists in UI builds (its types come from kw-introspect);
    /// UI-less builds load `example.noui.json`, which omits it, since the
    /// config parser rejects unknown fields.
    introspect: if (!build_options.ui) struct {} else struct {
        /// Verification settings for the UI's own bearer protection (the
        /// "introspect" scheme): same provider realm, distinct audience.
        auth: auth_oidc.Settings = .{
            .well_known = "http://localhost:8080/realms/kwatcher/.well-known/openid-configuration",
            .audience = "kw-introspect",
        },
        /// Public OIDC client for the UI's `/_introspect/login` button (must
        /// allow the `/_introspect/login/callback` redirect). Null leaves
        /// token-paste as the only way in.
        auth_client_id: ?[]const u8 = "kw-introspect",
        /// Public OIDC clients for the Auth tab's Try-it logins, one entry
        /// per scheme (drivers may each have their own scheme, and one
        /// driver may speak several). Each client must allow the
        /// `/_introspect/auth/{scheme}/callback` redirect.
        tryit_clients: []const introspect.security.LoginClient = &.{},
    } = .{},
    /// Per-protocol tunables, resolved by each protocol's deps extension
    /// (`protocols.<name>`). All defaults, so the JSON may omit the block.
    protocols: struct {
        client_registration: protocol.client_registration.Config = .{},
        secret: protocol.secret.Config = .{},
    } = .{},
    app: AppConfig,
};

pub const AppConfig = struct {
    greeting: []const u8 = "Hello",
    interval_seconds: u32 = 5,
    /// The amount of workers to spawn for the purpose of
    /// consuming events from the queue.
    workers: u8 = 2,
    /// A secret-backed value: the JSON supplies only a reference
    /// (`"api_token": "@secret"`) and the SECRET protocol delivers the
    /// plaintext at runtime. Deliberately without a default so a deployment
    /// cannot forget to bind it. Consumed through the `Resolved(AppConfig)`
    /// snapshot (null until a store answers) — see `SecretConfig` below.
    api_token: kw_config.Secret([]const u8),
};

/// Printed when no config file is found. A test loads it, so keep it a config
/// the example starts with.
const sample_config =
    \\{
    \\  "driver": {
    \\    "amqp": {
    \\      "server": {
    \\        "host": "localhost",
    \\        "port": 5672,
    \\        "heartbeat": 5
    \\      },
    \\      "credentials": {
    \\        "username": "guest",
    \\        "password": "guest"
    \\      }
    \\    },
    \\    "public": {
    \\      "host": "127.0.0.1",
    \\      "port": 2000
    \\    },
    \\    "private": {
    \\      "host": "127.0.0.1",
    \\      "port": 2001
    \\    }
    \\  },
    \\  "middleware": {
    \\    "cors": {
    \\      "allowed_origins": ["http://localhost:2000"]
    \\    }
    \\  },
    \\  "app": {
    \\    "greeting": "Hello",
    \\    "interval_seconds": 5,
    \\    "api_token": "@secret"
    \\  }
    \\}
;

// ============================================================================
// Custom Dependencies
// ============================================================================

/// A singleton dependency that maintains state across requests.
/// Registered as a static dependency.
const CounterDependency = struct {
    count: u64 = 0,

    pub fn increment(self: *CounterDependency) u64 {
        self.count += 1;
        return self.count;
    }
};

// ============================================================================
// Schemas
// ============================================================================

/// A simple heartbeat message schema
pub const HeartbeatMessage = core.schema.Schema(1, "heartbeat", struct {
    /// Unix timestamp (seconds) when the heartbeat was produced.
    timestamp: i64,
    /// The name of the event that triggered this heartbeat.
    event: []const u8,
    count: u64,
    greeting: []const u8,
});

// ============================================================================
// Routes
// ============================================================================

/// AMQP route handlers.
/// Function names follow the pattern: "method:event exchange/routing_key"
const AmqpRoutes = struct {
    /// Publishes a heartbeat message to the "amq.direct" exchange with routing key "heartbeat"
    /// The context tuple contains: (timestamp, greeting_override)
    pub fn @"publish:heartbeat amq.direct/heartbeat2"(
        ctx: struct { i64, ?[]const u8 },
        counter: *CounterDependency,
        app_config: *AppConfig,
    ) HeartbeatMessage {
        const count = counter.increment();
        const greeting = ctx.@"1" orelse app_config.greeting;

        log.info("Publishing heartbeat #{d} with greeting: {s}", .{ count, greeting });

        return .{
            .timestamp = ctx.@"0",
            .event = "heartbeat",
            .count = count,
            .greeting = greeting,
        };
    }

    /// Drains heartbeats back off the broker — proves that published (and
    /// replayed) messages actually landed instead of bouncing as unrouted.
    pub fn @"consume:heartbeat-drain amq.direct/heartbeat2"(
        heartbeat: HeartbeatMessage,
    ) !void {
        log.info(
            "Drained heartbeat #{d} ({s}) published at {d}.",
            .{ heartbeat.count, heartbeat.greeting, heartbeat.timestamp },
        );
    }

    /// Demonstrates the secret protocol's callback flow, following the
    /// "cancel the publish and call yourself back" pattern: if the secret
    /// isn't cached yet we hand the registry a self-callback event and get
    /// re-run once the store's response is decrypted, plus arm a 5-minute
    /// `rerequest` retry in case the answer never comes. It never actually
    /// publishes — returning null cancels — so the secret itself stays
    /// local and off the broker.
    pub fn @"publish!:secret-demo amq.direct/secret.demo"(
        reg: *protocol.secret.registry,
        persistent_owner: *core.mem.PersistentAllocator,
        inj: *core.deps.DepCtx,
    ) !?core.schema.Message(HeartbeatMessage) {
        const persistent = try persistent_owner.allocatorFor("amqp:amqp:secret-demo");
        const amqp_sched = try inj.require(Scheduler(.amqp));

        const callback = try amqp_sched.publishLater(.{ .@"secret-demo" = .{} }, .{ .inj = inj });
        const ev = try persistent.create(@TypeOf(callback));
        errdefer persistent.destroy(ev);
        ev.* = callback;

        if (try reg.getOrRequest(try inj.require(std.Io), persistent, "secret", @ptrCast(ev), amqp_sched, .{ .inj = inj })) |secret| {
            persistent.destroy(ev); // cache hit: the callback event is still ours
            log.info("[secret-demo] secret 'secret' = '{s}' ({d} bytes)", .{ secret, secret.len });
            return null;
        }

        // Not cached: the registry owns `ev` now and re-enqueues it once the
        // response lands. Arm a retry in case the store never answers — it
        // neutralizes itself if the secret arrived in the meantime, so no
        // timer bookkeeping is needed on the happy path.
        const action_sched = try inj.require(Scheduler(.action));
        const cron_sched = try inj.require(Scheduler(.cron));
        const act = try action_sched.callLater(.{ .rerequest = .{"secret"} }, .{ .inj = inj });
        _ = try cron_sched.after(5 * std.time.s_per_min, act);

        log.info("[secret-demo] not cached yet; requested it and registered a self-callback", .{});

        return null;
    }
};

/// Cron route handlers.
/// Function names follow the pattern: "job_name schedule"
const CronRoutes = struct {
    /// Demonstrates consuming a secret-backed config value: the dependency
    /// is a plain snapshot struct (`Resolved(AppConfig)`), so the secret
    /// field is just a `?[]const u8` — null until a store answers the
    /// kw-config resolver. Only the length is logged; the value stays put.
    pub fn @"secret_config_demo */30 * * * * *"(app: kw_config.Resolved(AppConfig)) !void {
        if (app.api_token) |token| {
            log.info("[secret-config] app.api_token is resolved ({d} bytes)", .{token.len});
        } else {
            log.info("[secret-config] app.api_token is not resolved yet", .{});
        }
    }

    /// Triggers every 5 seconds.
    pub fn @"heartbeat_tick */5 * * * * *"(inj: *core.deps.DepCtx) !void {
        const scheduler = try inj.require(Scheduler(.amqp));
        const timestamp: i64 = @intCast(@divTrunc(std.Io.Clock.real.now(try inj.require(std.Io)).toNanoseconds(), std.time.ns_per_us));

        // Publish a heartbeat event with no greeting override
        try scheduler.publish(
            .{ .heartbeat = .{ timestamp, null } },
            .{ .inj = inj },
        );

        // Record the tick in the sqlite driver's database, then queue a count
        // readback. Both go through the shared event queue, so with several
        // consumer threads the logged count may lag by a tick — it's a demo.
        const sq = try inj.require(Scheduler(.sqlite));
        try sq.call(.{ .recordVisit = .{ timestamp, "heartbeat" } }, .{ .inj = inj });
        try sq.call(.{ .logVisitCount = .{} }, .{ .inj = inj });
    }

    /// Keep the loopback PROVIDE cache warm and demo the async egress path.
    pub fn @"loopback_refresh */30 * * * * *"(inj: *core.deps.DepCtx) !void {
        const sched = try inj.require(Scheduler(.loopback));
        try sched.request(.{ .freshHealth = .{} }, .{ .inj = inj });
        try sched.request(.{ .createUser = .{ .body = .{ .name = "loopback" } } }, .{ .inj = inj });

        // The freshest snapshot from the previous refresh, injected through
        // the PROVIDE cache (fails harmlessly before the first fetch).
        if (inj.require(client.Provided(LoopbackRoutes.HealthSnapshot))) |snap| {
            log.info("[loopback] cached health '{s}' fetched at {d}", .{ snap.value.status, snap.fetched_at });
        } else |_| {
            log.info("[loopback] health not fetched yet", .{});
        }
    }
};

/// Lifecycle route handlers on the internal driver.
/// Function names follow the pattern: "PHASE @identifier".
/// START fans out once, after every driver is initialized (first event on
/// the queue — listeners come up concurrently, it is not a barrier).
/// END fans out once when shutdown is observed, before any driver stops.
const LifecycleRoutes = struct {
    /// Runs once at startup.
    pub fn @"START @hello"() !void {
        log.info("[lifecycle] hello — all drivers are initialized", .{});
    }

    /// Warm the loopback PROVIDE cache immediately (the kw-http-client
    /// provide docs literally say "warm it at startup"); the 30s cron keeps
    /// it fresh. START is first-in-queue but not a barrier, so on a slow
    /// boot the ingress listener may not be up yet — the fetch then fails
    /// with a logged transport warning and the cron retry lands it.
    pub fn @"START @loopback-warm"(inj: *core.deps.DepCtx) !void {
        const sched = try inj.require(Scheduler(.loopback));
        try sched.request(.{ .freshHealth = .{} }, .{ .inj = inj });
    }

    /// Runs once at shutdown, while every driver is still live.
    pub fn @"END @bye"(inj: *core.deps.DepCtx) !void {
        _ = inj;
        log.info("[lifecycle] bye — shutting down after this", .{});
    }
};

/// Egress routes looping back into this app's own public ingress — the
/// kw-http-client demo. Both route forms: simple const declarations (the
/// declared type IS the 2xx response schema) and operation structs
/// (`request` builds the request; other pub fns are per-status handlers).
const LoopbackRoutes = struct {
    /// The wire shape of the ingress `/health` endpoint.
    pub const HealthSnapshot = struct { status: []const u8 };

    /// The client-side mirror of `HeartbeatMessage`'s wire shape.
    pub const Heartbeat = struct {
        schema_version: u32,
        schema_name: []const u8,
        timestamp: i64,
        event: []const u8,
        count: u64,
        greeting: []const u8,
    };

    /// Plain fetch; sync `invoke` returns it typed, async validates + drops.
    pub const @"GET /health @health": HealthSnapshot = undefined;

    /// The freshest health snapshot: refreshed by the cron schedule below,
    /// injectable anywhere as `client.Provided(HealthSnapshot)`.
    pub const @"PROVIDE GET /health @freshHealth": HealthSnapshot = undefined;

    /// Create a user upstream; the scheduling site hands the draft through
    /// `Ctx.body`, `request` turns it into the wire body.
    pub const @"POST /api/v1/users @createUser" = struct {
        pub const Ctx = struct { body: struct { name: []const u8 } };

        pub fn request(ctx: Ctx) struct { name: []const u8 } {
            return .{ .name = ctx.body.name };
        }

        pub fn ok(rctx: struct { body: Heartbeat }) void {
            log.info("[loopback] upstream created user; greeting={s}", .{rctx.body.greeting});
        }

        pub fn client_error(rctx: struct { status: std.http.Status }) void {
            log.warn("[loopback] createUser rejected: {d}", .{@backingInt(rctx.status)});
        }

        pub fn failed(rctx: struct { err: anyerror, attempts: u32 }) void {
            log.warn("[loopback] createUser transport failure: {t} (attempt {d})", .{ rctx.err, rctx.attempts });
        }
    };

    /// Typed captures against the user endpoint.
    pub const @"GET /api/v1/users/{id} @getUser" = struct {
        pub const Ctx = struct { captures: struct { id: u64 } };

        pub fn request(ctx: Ctx) void {
            _ = ctx;
        }

        pub fn ok(rctx: struct { body: Heartbeat, captures: struct { id: u64 } }) void {
            log.info("[loopback] user {d}: event={s}", .{ rctx.captures.id, rctx.body.event });
        }

        pub fn @"error"(rctx: struct { status: std.http.Status }) void {
            log.warn("[loopback] getUser failed upstream: {d}", .{@backingInt(rctx.status)});
        }

        pub fn failed(rctx: struct { err: anyerror }) void {
            log.warn("[loopback] getUser transport failure: {t}", .{rctx.err});
        }
    };
};

/// Action route handlers.
/// Function names are the route id verbatim; the first tuple param is the call context.
const ActionRoutes = struct {
    pub fn greet(ctx: struct { []const u8 }) void {
        log.info("[action:greet] {s}", .{ctx.@"0"});
    }

    /// Cancels a cron timer: either a named route job or an anonymous timer.
    /// The payload is the type-erased `cron.ShimId` (the driver-specific id union
    /// would cycle back into this route's own signature). An anonymous id is
    /// owned by this action — callers dupe it, we free it.
    pub fn cancel(
        ctx: struct { cron.ShimId },
        inj: *core.deps.DepCtx,
        persistent: core.mem.TaggedAllocator,
    ) !void {
        const target = ctx.@"0";
        defer if (target == .anonymous) persistent.free(target.anonymous);
        const name = switch (target) {
            .route, .anonymous => |s| s,
        };
        log.info("Cancelling job: {s}", .{name});

        const scheduler = try inj.require(Scheduler(.cron));
        const Id = metac.params(@TypeOf(Scheduler(.cron).cancel))[1].type.?;
        const id: Id = switch (target) {
            .route => |route| .{
                .route = std.meta.stringToEnum(@FieldType(Id, "route"), route) orelse {
                    log.info("No such cron route: {s}", .{route});
                    return;
                },
            },
            .anonymous => |anon| .{ .anonymous = anon },
        };

        if (scheduler.cancel(id)) |_| {
            log.info("Job cancelled successfully: {s}", .{name});
        } else {
            log.info("Job was already done: {s}", .{name});
        }
    }

    /// Fire-and-forget retry for a secret the store hasn't answered yet:
    /// republishes `secret-get` directly on the AMQP scheduler without
    /// registering a new callback — the original request's pending event is
    /// still armed and resumes the demo route when the answer finally
    /// lands. No-ops if the secret arrived in the meantime.
    pub fn rerequest(
        ctx: struct { []const u8 },
        inj: *core.deps.DepCtx,
        reg: *protocol.secret.registry,
    ) !void {
        if (reg.get(try inj.require(std.Io), ctx.@"0") != null) return;
        const sched = try inj.require(Scheduler(.amqp));
        try sched.publish(.{ .@"secret-get" = .{ctx.@"0"} }, .{ .inj = inj });
    }
};

/// Sqlite route handlers and table definitions.
/// Function names are the route id verbatim; the first tuple param is the call
/// context, followed by the driver's shared connection, then any injected deps.
/// Pub table decls are collected by `sqlite.From` and auto-migrated (CREATE
/// TABLE IF NOT EXISTS) when the driver opens its connection.
const SqliteRoutes = struct {
    pub const Visit = sqlite.orm.Table(.visit, struct {
        id: sqlite.orm.PK(u64),
        event: []const u8,
        at: i64,
    });

    pub fn recordVisit(ctx: struct { i64, []const u8 }, db: *sqlite.Db) !void {
        // id is an INTEGER PRIMARY KEY (rowid alias): omitted -> auto-assigned.
        try db.conn.exec("INSERT INTO visit (event, at) VALUES (?1, ?2)", .{ ctx.@"1", ctx.@"0" });
    }

    pub fn logVisitCount(db: *sqlite.Db, persistent: core.mem.TaggedAllocator) !void {
        const allocator = persistent.allocator();
        var q = sqlite.orm.Query
            .from(.v, Visit)
            .select(.{ .v = .{ .id = .id } });
        defer q.deinit(allocator);
        var n: u64 = 0;
        while (try q.next(db, allocator)) |_| n += 1;
        log.info("[sqlite] {d} visits recorded", .{n});
    }
};

/// Signal route handlers.
/// Function names follow the pattern: "SIG @identifier" (e.g. "INT @shutdown").
/// The first parameter is always the siginfo; any further params are injected deps.
/// Multiple handlers may target the same signal — all of them run.
/// Graceful shutdown on SIGINT/SIGTERM is provided by the pre-built
/// `signal.default.Shutdown` container, concatenated into the driver below.
/// Add your own handlers here; multiple handlers may target the same signal.
const SignalRoutes = struct {
    /// A second handler on SIGINT, demonstrating multi-handler dispatch
    /// (runs alongside the pre-built shutdown handler).
    pub fn @"INT @note"(_: signal.SignalInfo) void {
        log.info("[signal] second SIGINT handler ran too", .{});
    }
};

/// HTTP route handlers.
/// Function names follow the pattern: "[MODIFIER] VERB /path [@identifier]"
const HTTPRoutes = struct {
    // --- /api/v1/users family (shared prefix) ---

    /// Get the root index.
    /// This is a placeholder that just returns an empty object
    /// @200 An empty placeholder
    pub fn @"GET / @index"(_: http.data.Request(null)) []const HeartbeatMessage {
        log.info("HELLO FROM SERVER", .{});
        return &.{};
    }

    pub fn @"GET /api/v1/ok @okExample"(
        _: http.data.Request(null),
        inj: *core.deps.DepCtx,
        persistent: core.mem.TaggedAllocator,
    ) !http.data.Json(
        HeartbeatMessage,
        .{.ok},
    ) {
        const act: Scheduler(.action) = try inj.require(Scheduler(.action));
        const scron: Scheduler(.cron) = try inj.require(Scheduler(.cron));
        const ev = try act.callLater(.{ .greet = .{"hello from /ok"} }, .{ .inj = inj });
        const id = try scron.after(5, ev);
        log.info("Scheduled: {s}", .{id.anonymous});

        // The idea is that we schedule the job to be canceled if it has taken too long to run.
        // A better example would be debouncing, we can cache the id of the last job we emitted here and cancel the last one.
        const cev = try act.callLater(.{ .cancel = .{.{ .anonymous = try persistent.dupe(u8, id.anonymous) }} }, .{ .inj = inj });
        const cid = try scron.after(8, cev);
        log.info("Scheduled: {s}", .{cid.anonymous});
        return .{
            .value = .{
                .ok = .{
                    .timestamp = 0,
                    .event = "ok",
                    .count = 1,
                    .greeting = "Hello",
                },
            },
        };
    }

    pub fn @"GET /api/v1/bad @badExample"(_: http.data.Request(null)) http.data.Json(
        HeartbeatMessage,
        &.{400},
    ) {
        return .{
            .value = .{
                .bad_request = .{
                    .type = error.Bad,
                    .title = "Bad",
                    .instance = "HELLO",
                    .details = "An expected bad request",
                },
            },
        };
    }

    pub fn @"GET /api/v1/users @listUsers"(_: http.data.Request(null)) []const HeartbeatMessage {
        return &.{};
    }

    pub fn @"POST /api/v1/users @createUser"(ctx: http.data.Request(struct { name: []const u8 })) HeartbeatMessage {
        return .{
            .timestamp = 0,
            .event = "user_created",
            .count = 0,
            .greeting = ctx.body.name,
        };
    }

    /// Fetch a single user by id. Returns a heartbeat snapshot for that user.
    pub fn @"GET /api/v1/users/{id} @getUser"(ctx: struct {
        request: *http.Request,
        response: *http.Response,
        captures: struct { id: u64 },
    }) HeartbeatMessage {
        return .{
            .timestamp = 0,
            .event = "user_fetched",
            .count = ctx.captures.id,
            .greeting = "",
        };
    }

    pub fn @"GET /api/v1/users/{id}/name @getUserName"(ctx: struct {
        request: *http.Request,
        response: *http.Response,
        captures: struct { id: u64 },
    }) []const u8 {
        _ = ctx;
        return "TODO";
    }

    pub fn @"GET /api/v1/users/{id}/id @getUserId"(ctx: struct {
        request: *http.Request,
        response: *http.Response,
        captures: struct { id: u64 },
    }) []const u8 {
        _ = ctx;
        return "TODO";
    }

    pub fn @"DELETE /api/v1/users/{id} @deleteUser"(ctx: struct {
        request: *http.Request,
        response: *http.Response,
        captures: struct { id: u64 },
    }) []const u8 {
        _ = ctx;
        return "";
    }

    // --- /api/v1/config (shared /api/v1 prefix, different leaf) ---

    pub fn @"GET /api/v1/config @getConfig"(
        rq: http.data.FullRequest(
            null,
            struct { key: []const u8 },
        ),
    ) http.data.Json(
        struct { key: []const u8, value: []const u8 },
        &.{ .ok, .bad_request },
    ) {
        if (rq.query.key.len == 0) {
            return .{
                .value = .{
                    .bad_request = .{
                        .type = error.EmptyQueryParam,
                        .title = "Empty query parameter",
                        .details = "Parameter 'key' is empty",
                        .instance = "TODO",
                    },
                },
            };
        }

        return .{
            .value = .{
                .ok = .{
                    .key = rq.query.key,
                    .value = "value",
                },
            },
        };
    }

    pub fn @"PUT /api/v1/config @updateConfig"(ctx: http.data.Request(
        struct { greeting: []const u8, interval_seconds: u32 },
    )) kw_config.Resolved(AppConfig) {
        // The echo uses the requestor-facing projection: the secret-backed
        // field is a plain optional there (left null — the response must
        // not carry the token).
        return .{
            .greeting = ctx.body.greeting,
            .interval_seconds = ctx.body.interval_seconds,
        };
    }

    /// Kicks off the secret-protocol demo: schedules the `secret-demo`
    /// publish, whose handler fetches the secret 'secret' via getOrRequest
    /// and re-fires itself when the store's answer arrives (check the logs).
    pub fn @"GET /api/v1/secret @requestSecret"(
        _: http.data.Request(null),
        inj: *core.deps.DepCtx,
    ) !http.data.Json(struct { status: []const u8 }, .{.ok}) {
        const sched = try inj.require(Scheduler(.amqp));
        try sched.publish(.{ .@"secret-demo" = .{} }, .{ .inj = inj });
        return .{ .value = .{ .ok = .{ .status = "requested" } } };
    }

    // --- /health (no shared prefix with /api) ---

    pub fn @"GET /health @healthCheck"(_: http.data.Request(null)) struct { status: []const u8 } {
        return .{ .status = "ok" };
    }

    // --- /files (wildcard capture, no shared prefix) ---

    pub fn @"GET /files/{*path} @serveFile"(ctx: struct {
        request: *http.Request,
        response: *http.Response,
        captures: struct { path: []const u8 },
    }) struct { content: []const u8 } {
        _ = ctx;
        return .{ .content = "" };
    }
};

/// HTTP routes behind OIDC bearer auth. Wrapped in `auth_oidc.WithAuth`
/// below, which both enforces the check and marks the routes' security
/// metadata for OpenAPI/IntrospectUI. The verified identity arrives as an
/// ordinary dependency argument.
const SecuredHTTPRoutes = struct {
    /// Echo the verified identity of the caller.
    pub fn @"GET /api/v1/me @whoami"(
        _: http.data.Request(null),
        identity: auth_oidc.Identity,
    ) struct { sub: []const u8, username: ?[]const u8, email: ?[]const u8 } {
        return .{
            .sub = identity.claims.sub,
            .username = identity.claims.preferred_username,
            .email = identity.claims.email,
        };
    }
};

// ============================================================================
// Driver Setup
// ============================================================================

/// Context type for dynamic routing (can hold request-scoped data).
/// The `client` and `secrets` fields are the protocol registries: the
/// client-registration and secret protocols resolve them off this context
/// (and their `{client.id}`-bound consume routes resolve through `client`).
const RouteContext = struct {
    request_id: u64 = 0,
    client: protocol.client_registration.registry = .{ .assigned_id = null, .state = .unregistered },
    secrets: protocol.secret.registry = .{},
    /// OIDC egress fragment: the spread segment in `auth_oidc.egress.Routes`
    /// resolves `oidc.well_known_path` (filled from config at startup).
    oidc: auth_oidc.egress.Context = .{},
};

/// The protocols the example app speaks. `.secret` requires
/// `.client_registration` (its response route binds on the effective
/// registration id).
const protocols: []const protocol.Kind = &.{ .client_registration, .secret };

/// Secret-backed config resolution (kw-config): finds every `Secret(T)`
/// field in `Config`, requests the identifiers over the SECRET protocol,
/// and flips the slots in the DI-owned config copy as answers arrive.
/// Stitched below: `Actions` into the action driver (the delivery
/// callback), `Timers` into the cron driver (request + retry-forever
/// loop), and `Deps` into the container (the `Resolved(...)` snapshot
/// factories handlers consume).
const SecretConfig = kw_config.Resolver(Config, .{
    .protocols = protocols,
    .projections = &.{"app"},
    // Lazy accessor: naming `Scheduler(.action)` directly here would close
    // a comptime cycle (routes → drivers → routes).
    .schedulers = struct {
        pub fn Action() type {
            return Scheduler(.action);
        }
    },
});

/// AMQP driver configuration
const amqp_driver = amqp.Driver
    .new(.amqp)
    .config("driver.amqp")
    .listen(true) // Consume the heartbeat drain route
    .jobs(1)
    .routes(core.meta.flatten(&.{
        amqp.From(AmqpRoutes, RouteContext),
        protocol.use(struct {
            pub const kind = .amqp;
        }, protocols, RouteContext),
    }))
    .build();

/// Cron driver configuration
const cron_driver = cron.Driver
    .new(.cron)
    .listen(true)
    .jobs(1)
    .routes(cron.From(CronRoutes) ++ cron.From(amqp.Replay) ++ cron.From(SecretConfig.Timers) ++ cron.From(auth_oidc.Timers) ++ protocol.use(struct {
        pub const kind = .cron;
    }, protocols, RouteContext))
    .build();

/// The private introspection-UI mount (a second `.private` HTTP driver) and its registry/dep
/// wiring, all hardcoded in the library — see `kw-introspect`'s `MountWith`. The docs manifest
/// and the backends are threaded in, plus the auth wrap: every inner route (fragments, actions,
/// renderers) goes behind the OIDC bearer middleware; shells and the login flows stay open
/// (browser navigations can't carry headers). The UI's own login page authenticates against
/// the "bearer" scheme and stores its token under kw:introspect:token.
const introspection = if (build_options.ui) introspect.MountWith(
    docs,
    .{ introspect_http, introspect_cron, introspect_signal, introspect_sqlite },
    .{ .auth = "introspect" },
) else NoopMount;

/// Stand-in for the introspection mount when the UI is compiled out — mirrors
/// `MountWith`'s `register` shape so the driver-registry wiring below stays
/// unconditional. `deps` is deliberately not mirrored: the `.private`
/// category itself only exists in UI builds, so the whole deps chain is
/// gated in `juicyMain` instead.
const NoopMount = struct {
    pub fn register(comptime base: anytype) @TypeOf(base) {
        return base;
    }
};

const http_driver = http.Driver
    .new(.public)
    .config("driver.public")
    .listen(true)
    .jobs(1)
    .routes(http.middleware.cors(
        http.From(HTTPRoutes, RouteContext) ++
            auth_oidc.WithAuth(http.From(SecuredHTTPRoutes, RouteContext), .{}),
    ))
    .error_handler(http.DefaultErrorHandler)
    .build();

/// Action driver configuration (never listens; routes are just functions to call)
const action_driver = action.Driver
    .new(.action)
    .listen(false)
    .jobs(0)
    .routes(action.From(ActionRoutes) ++ action.From(SecretConfig.Actions))
    .build();

/// The sqlite driver: non-listening like action, but config-taking — the
/// config path names the database file. Tables declared in the route
/// container ride the same routes slice; the Migrations fragment wires the
/// committed history (migrations/ + schema.zon, embedded by the build), so
/// init runs the migration runner: committed migrations first, then the
/// build-time candidate (current schema vs committed snapshot).
const sqlite_snapshot: sqlite.orm.ir.Schema = @import("kw-sqlite--snapshot");
const sqlite_driver = sqlite.Driver
    .new(.sqlite)
    .config("driver.sqlite")
    .listen(false)
    .jobs(0)
    .routes(sqlite.From(SqliteRoutes) ++ sqlite.Migrations(sqlite_snapshot, @import("kw-sqlite--migrations")))
    .build();

/// The egress loopback driver: one origin (our own public ingress), a
/// dedicated request pool of 2 blocking-IO threads fed by a driver-owned
/// queue — event workers never block on the network.
const loopback_driver = client.Driver
    .new(.loopback)
    .config("driver.loopback")
    .listen(true)
    .jobs(2)
    .routes(client.From(LoopbackRoutes, RouteContext))
    .error_handler(client.DefaultErrorHandler)
    .build();

/// The OIDC egress driver: discovery + JWKS fetches as recorded events
/// (see `auth_oidc.egress`). One job — the IdP is low-traffic.
const oidc_driver = client.Driver
    .new(.oidc)
    .config("driver.oidc")
    .listen(true)
    .jobs(1)
    .routes(client.From(auth_oidc.egress.Routes, RouteContext))
    .error_handler(client.DefaultErrorHandler)
    .build();

/// The signal driver's routes, hoisted so the driver and the process-wide block
/// mask (`signal.blockRouted` in `juicyMain`) share one source of truth.
const signal_routes = signal.From(SignalRoutes) ++ signal.From(signal.default.Shutdown);

/// Signal driver configuration (always listens on a dedicated sigtimedwait thread)
const signal_driver = signal.Driver
    .new(.signal)
    .listen(true)
    .jobs(1)
    .routes(signal_routes)
    .build();

/// The application's client identity: hashed into every operation id and
/// registered as the default ClientInfo, so declare it once.
pub const client_info: core.schema.Client.V1 = .{
    .name = "example",
    .version = "1.0.l0",
};

/// Combined driver registry
pub const drivers = struct {
    pub const drivers = reg: {
        const base = core.DriverRegistry
            .new()
            .client(client_info)
            .lifecycle(core.lifecycle.From(LifecycleRoutes) ++
                core.lifecycle.From(SecretConfig.Lifecycle) ++
                core.lifecycle.From(auth_oidc.Lifecycle) ++
                core.lifecycle.From(amqp.ReplayLifecycle) ++
                protocol.use(struct {
                    pub const kind = .internal;
                }, protocols, RouteContext))
            .registerHandler(cron_driver)
            .registerHandler(amqp_driver)
            .registerHandler(http_driver)
            .registerHandler(action_driver)
            .registerHandler(sqlite_driver)
            .registerHandler(loopback_driver)
            .registerHandler(oidc_driver);
        // The signal driver is POSIX-only: its listener thread is a
        // `rt_sigtimedwait` syscall loop, which nothing outside linux can
        // serve. Registering it is what instantiates that loop, so gating the
        // registration is what keeps it out of the binary — the driver and its
        // routes above stay declared either way. Drop this once a driver
        // backed by the Windows primitives exists to swap in.
        const with_signal = if (builtin.os.tag == .linux)
            base.registerHandler(signal_driver)
        else
            base;
        // The private introspection mount is appended only in normal runtime builds, not during
        // docgen (the UI is generated *from* the docs); `register` handles that gating.
        break :reg introspection.register(with_signal);
    };
};

/// Type alias for the scheduler (used to publish events from cron routes)
/// SchedulerMap() returns a function that maps driver keys to scheduler types
const Scheduler = drivers.drivers.SchedulerMap();

// ============================================================================
// Main Application
// ============================================================================

var config_slot: Config = undefined;

pub fn juicyMain(backing: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) !void {
    var persistent = core.mem.PersistentAllocator.init(io, backing);
    defer persistent.deinit();
    const root = try persistent.suballocator("kwatcher");
    const allocator = try root.suballocator("di");
    var allocator_context = struct { persistent: *core.mem.PersistentAllocator }{ .persistent = &persistent };
    // Block the signals owned by the signal driver process-wide BEFORE any thread
    // spawns, so every runtime thread inherits the block and the driver's dedicated
    // sigtimedwait thread is their sole consumer. The mask is derived from the
    // driver's routes, so it can never drift out of sync — this is also what makes
    // the introspection UI's Send button (kill(getpid())) reliable.
    signal.blockRouted(signal_routes);

    var arena = std.heap.ArenaAllocator.init(try root.allocatorFor("config"));
    defer arena.deinit();

    // Load configuration from file
    // UI-less builds load their own config file (no `introspect` /
    // `driver.private` sections) — the parser rejects unknown fields.
    const config_name = if (build_options.ui) "example" else "example.noui";
    config_slot = try core.config.findConfigFile(Config, arena.allocator(), io, environ, config_name) orelse {
        std.log.err("Could not load config! Create '" ++ config_name ++ ".json' with the required fields.", .{});
        std.log.err("Example config:\n{s}", .{sample_config});
        return error.MissingConfig;
    };

    // Create singleton dependencies
    var counter = CounterDependency{};
    var ctx: RouteContext = .{};
    // The secret registry's pending bookkeeping (identifier keys, lists) is
    // heap-owned; hand it back once the server has stopped. Events still
    // pending at shutdown stay with their creators per the registry's
    // ownership rule.
    const secrets_allocator = try root.allocatorFor("secrets");
    defer ctx.secrets.deinit(secrets_allocator);
    ctx.oidc.well_known_path = auth_oidc.egress.pathOf(config_slot.auth.well_known);

    // The OIDC discovery/JWKS store: written only by the egress driver,
    // read by the verification middleware in every enforced scope.
    var oidc_store = auth_oidc.DiscoveryStoreCtx{};
    oidc_store.store.alloc = try root.allocatorFor("oidc:store");

    // The private mount's registries — the app owns all three, and the split
    // is deliberate: AuthSchemes/LoginClients describe the *application's*
    // schemes (what the Auth tab lists for Try-it logins), while UiAuth is
    // the UI's own scheme/login client, which must never show up in the tab.
    // All UI-only: their types come from kw-introspect and their pointers are
    // registered into the `.private` scope, neither of which exists in
    // UI-less builds.
    var scheme_storage = if (comptime build_options.ui) [_]introspect.security.RuntimeScheme{
        .{ .name = "bearer", .well_known = config_slot.auth.well_known },
    } else {};
    var auth_schemes = if (comptime build_options.ui)
        introspect.security.AuthSchemesCtx{ .schemes = .{ .schemes = &scheme_storage } }
    else {};
    var login_clients = if (comptime build_options.ui) introspect.security.LoginClientsCtx{
        .clients = .{ .clients = config_slot.introspect.tryit_clients },
    } else {};
    var ui_auth = if (comptime build_options.ui) introspect.security.UiAuthCtx{ .ui = .{
        .scheme = .{ .name = "introspect", .well_known = config_slot.introspect.auth.well_known },
        .client_id = config_slot.introspect.auth_client_id,
    } } else {};

    // Build the dependency container
    // The chain of .with() and .static() calls registers dependencies at different lifetimes:
    // - .static(): Lives for the entire application lifetime
    // - .scoped(): Created fresh for each request
    var default_context = kwatcher.default.Static(Config, client_info).init(io, config_slot, std.heap.page_allocator);
    const base_deps = kwatcher.default.bindDefault(
        core.deps.DependencyContainer(Config).new(io, drivers.drivers, allocator).static(.all, &allocator_context),
        .all,
        &default_context,
    )
        // Register app-specific config resolver
        .with(.all, kwatcher.default.config(AppConfig, "app"), allocator)
        // Register the kw-config snapshot factories: handlers inject
        // `kw_config.Resolved(AppConfig)` (and `Resolved(Config)`) as plain
        // structs whose secret fields are ?T — null until resolved.
        .with(.all, SecretConfig.Deps, allocator)
        // Register the base server's own config (kwev recording directory etc.)
        .with(.all, kwatcher.default.config(kwatcher.server.Config, "server"), allocator)
        .with(.public, kwatcher.default.config(http.middleware.Cors.Config, "middleware.cors"), allocator)
        // Register AMQP client pool and connection handling
        .with(.amqp, amqp.defaultFor(drivers.drivers, RouteContext), allocator)
        // Register the client-registration + secret protocol deps (config
        // resolvers, registries off RouteContext, scheduler shim bridges).
        // client_registration also provides the registry-aware ClientInfo
        // factory on .all; apps not wiring the protocol register a fallback
        // instead: .with(.all, kwatcher.default.clientInfo(client_info), allocator)
        .with(.amqp, protocol.deps(drivers.drivers, RouteContext, protocols), allocator)
        // Register the type-erased cron scheduler shim (drives the introspection Timers tab)
        .with(.cron, cron.defaultFor(drivers.drivers), allocator)
        // TODO: create a http.defaultFor
        .with(.public, kwatcher.default.config(http.Config, "driver.public"), allocator)
        // OIDC bearer auth on the public mount: settings resolver, JWKS
        // state, and the per-request verified identity.
        .with(.public, auth_oidc.extension("auth"), allocator)
        // Register the sqlite driver's config (database file path); the driver
        // resolves it at init to open its connection.
        .with(.sqlite, kwatcher.default.config(sqlite.Config, "driver.sqlite"), allocator)
        // Register the type-erased sqlite DB shim (drives the introspection
        // Queries/Console tabs)
        .with(.sqlite, sqlite.defaultFor(drivers.drivers), allocator)
        // Register the egress loopback driver's config + shared transport
        // (one pooled std.http.Client) + PROVIDE caches
        .with(.loopback, client.defaultFor(drivers.drivers, RouteContext), allocator)
        // Register the OIDC egress driver's config + transport, and the
        // process-wide discovery store it feeds
        .with(.oidc, client.defaultFor(drivers.drivers, RouteContext), allocator)
        // Register the type-erased egress scheduler shim bridge the packaged
        // oidc refresh timer resolves (auth_oidc.Timers, on the cron driver)
        .with(.oidc, auth_oidc.egress.deps(drivers.drivers), allocator)
        .static(.all, &oidc_store)
        // Register our custom counter as a static dependency
        .static(.all, &ctx)
        .static(.amqp, &counter);

    // The private introspection mount's deps (cors config + a keyed http.Config per served http
    // mount + its own config). `introspection.deps` no-ops during docgen, so within UI builds
    // this stays one unconditional `.with`; UI-less builds have no `.private` category at all.
    const with_mount = if (comptime build_options.ui)
        base_deps.with(.private, introspection.deps, allocator)
    else
        base_deps;

    // The private mount enforces the UI's own "introspect" scheme (its own
    // audience/client), and carries the scheme + login-client registries the
    // Auth tab and both login flows read. Gated like the mount itself:
    // during docgen (and UI-less builds) the `.private` category does not exist.
    const deps = if (comptime !build_options.ui or docs.isDocgen) with_mount else with_mount
        .with(.private, auth_oidc.extension("introspect.auth"), allocator)
        .static(.private, &auth_schemes)
        .static(.private, &login_clients)
        .static(.private, &ui_auth);

    // Create and start the server
    var server = try kwatcher.server.Server(@TypeOf(deps), drivers.drivers)
        .init(io, environ, root, deps, config_slot.app.workers); // 4 consumer threads
    defer server.deinit();
    const metric_sources = [_]kwatcher.allocator_metrics.Source{
        .{ .name = "root", .owner = .{ .persistent = &persistent } },
        .{ .name = "requests", .owner = .{ .pooled = &default_context.pool } },
    };
    try server.bindAllocatorMetrics(&metric_sources);

    log.info("Starting example server...", .{});
    log.info("Press Ctrl+C to stop.", .{});

    try server.start();
}

pub fn main(init: std.process.Init) !void {
    // Zig 0.17 "juicy main": `init.gpa` is a leak-checked allocator in Debug
    // and the default general-purpose one otherwise; the environment is no
    // longer process-global and is threaded down from here. The Io instance
    // every blocking operation goes through is either the default
    // `Io.Threaded` from `init.io` or, with `-Dio=evented`, an app-owned
    // `Io.Evented` (io_uring + fibers) built here for comparison.
    switch (build_options.io) {
        .threaded => juicyMain(init.gpa, init.io, init.environ_map) catch |e| {
            std.log.err("Application error: {}", .{e});
            return e;
        },
        .evented => {
            var evented: std.Io.Evented = undefined;
            try evented.init(init.gpa, .{
                .argv0 = .init(init.minimal.args),
                .environ = init.minimal.environ,
            });
            defer evented.deinit();
            std.log.info("Io backend: evented (io_uring)", .{});
            juicyMain(init.gpa, evented.io(), init.environ_map) catch |e| {
                std.log.err("Application error: {}", .{e});
                return e;
            };
        },
    }
}

test "the printed sample config loads" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The loader looks in the working directory, then under XDG_CONFIG_HOME;
    // the file name keeps a developer's own example.json out of the test.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "kwatcher");
    try tmp.dir.writeFile(io, .{ .sub_path = "kwatcher/sample-config-test.json", .data = sample_config });
    var environ = std.process.Environ.Map.init(a);
    try environ.put("XDG_CONFIG_HOME", try tmp.dir.realPathFileAlloc(io, ".", a));

    const config = (try core.config.findConfigFile(Config, a, io, &environ, "sample-config-test")).?;
    // `driver.private` has a default, but it is the public driver's port.
    try std.testing.expect(config.driver.public.port != config.driver.private.port);
}

test "all server metric sources share the captured client identity" {
    const Hits = struct {
        pub const definition: core.route_metrics.Definition = .{
            .name = "test_hits_total",
            .help = "Test hits.",
            .kind = .counter,
            .unit = "hits",
        };
        pub const State = core.route_metrics.Counter;
    };
    const routes = comptime core.route_metrics.Attach(action.From(struct {
        pub fn probe() void {}
    }), Hits);
    const http_routes = comptime kwatcher.middleware.latency(http.From(struct {
        pub fn @"GET /probe @probe"(_: struct { request: *http.Request, response: *http.Response }) []const u8 {
            return "ok";
        }
    }, void));
    const identity_client = core.schema.Client.V1{ .name = "metrics-client", .version = "test" };
    const D = comptime core.DriverRegistry.new().client(identity_client)
        .registerHandler(action.Driver.new(.action).listen(false).jobs(0).routes(routes).build())
        .registerHandler(http.Driver.new(.public).config("public").error_handler(http.DefaultErrorHandler).routes(http_routes).build());
    const H = D.Handlers(D.EventList(), D.EventValues());

    const a = std.testing.allocator;
    var persistent = core.mem.PersistentAllocator.init(std.testing.io, a);
    defer persistent.deinit();
    var defaults = kwatcher.default.Static(struct {}, identity_client).init(std.testing.io, .{}, a);
    const tagged = try persistent.allocatorFor("action:action:probe");
    const payload = try tagged.alloc(u8, 8);
    defer tagged.free(payload);
    const sources = [_]kwatcher.allocator_metrics.Source{
        .{ .name = "root", .owner = .{ .persistent = &persistent } },
        .{ .name = "requests", .owner = .{ .pooled = &defaults.pool } },
    };

    const di = try persistent.suballocator("test-di");
    var context: protocol.client_registration.ProtocolContext = .{};
    var provider: protocol.client_registration.deps.ClientInfoCtx(@TypeOf(context)) = .{};
    var app = struct { persistent: *core.mem.PersistentAllocator, http_config: http.Config = .{} }{ .persistent = &persistent };
    const bare = core.deps.DependencyContainer(struct {}).newBlank(std.testing.io, D, di);
    var deps = kwatcher.default.bindDefault(bare, .all, &defaults)
        .static(.all, &app).static(.all, &context).static(.all, &provider);
    // Both hub views share the same allocation; only the full one owns it.
    defer deps.deinit(di);

    // Exercise capture without starting recorders, queues, or network listeners.
    var server: kwatcher.server.Server(@TypeOf(deps), D) = undefined;
    server.bound = .init(false);
    server.io = std.testing.io;
    try server.bindAllocatorMetrics(&sources);
    if (!core.route_metrics.enabled) {
        try std.testing.expect((try server.snapshotMetrics(a)) == null);
        return;
    }
    {
        server.metrics_identity = @TypeOf(server.metrics_identity).init();
        var unbound = (try server.snapshotMetrics(a)).?;
        defer unbound.deinit(a);
        try std.testing.expectEqual(null, unbound.routes[1]);
        try std.testing.expectEqualStrings("unknown", unbound.labels.client_id);
        try std.testing.expect(!std.mem.eql(u8, "unknown", unbound.labels.host));
    }

    try server.metrics_identity.bindClientId(&deps);
    server.component_sources = &.{};

    server.handlers[1] = H[1].init(std.testing.io);
    defer server.handlers[1].deinit(a);
    server.handlers[2] = H[2].init(std.testing.io);
    defer server.handlers[2].deinit(a);
    server.handlers[1].route_metric_state.slot(0, Hits).add(3);
    server.bound.store(true, .release);

    var pre_ack = (try server.snapshotMetrics(a)).?;
    defer pre_ack.deinit(a);
    try std.testing.expectEqualStrings(context.client.placeholder(std.testing.io, "metrics-client"), pre_ack.labels.client_id);

    try context.client.assignId(std.testing.io, a, "first-id");
    defer a.free(context.client.assigned_id.?);
    var snapshot = (try server.snapshotMetrics(a)).?;
    defer snapshot.deinit(a);
    try context.client.assignId(std.testing.io, a, "next-id");
    var next = (try server.snapshotMetrics(a)).?;
    defer next.deinit(a);
    try std.testing.expectEqualStrings("metrics-client", snapshot.labels.client_name);
    try std.testing.expectEqualStrings("first-id", snapshot.labels.client_id);
    try std.testing.expectEqualStrings("next-id", next.labels.client_id);
    try std.testing.expectEqualStrings(pre_ack.labels.host, next.labels.host);
    try std.testing.expectEqual(@as(u64, 3), snapshot.routes[1].?[0].get(Hits));
    const owner = snapshot.allocators.owners[0];
    try std.testing.expectEqualStrings("root", owner.labels.allocator);
    try std.testing.expectEqualStrings("action:action:probe", owner.values.persistent[0].tag);
    try std.testing.expectEqual(@as(i64, 8), owner.values.persistent[0].stats.current_bytes);
    const http_sample = snapshot.routes[2].?[0];
    try std.testing.expectEqual(@as(u64, 0), http_sample.get(http.route_metrics.Responses).get(.@"2xx"));
    try std.testing.expectEqualStrings("kwatcher_route_handler_duration_nanoseconds", http_sample.route.metrics[1].name);
    const pooled = snapshot.allocators.owners[1];
    try std.testing.expectEqualStrings("requests", pooled.labels.allocator);
    try std.testing.expectEqual(null, pooled.labels.tag);
}

test "AMQP publish results are captured independently for two mounts" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const D = comptime core.DriverRegistry.new().client(.{ .name = "publish-metrics" })
        .registerHandler(amqp.Driver.new(.orders).config("null").listen(false).jobs(0).routes(&.{}).build())
        .registerHandler(amqp.Driver.new(.audit).config("null").listen(false).jobs(0).routes(&.{}).build());
    const ET = D.EventList();
    const EV = D.EventValues();
    const E = core.event.Event(ET, EV);
    const H = D.Handlers(ET, EV);
    const Def = struct {
        persistent: *core.mem.PersistentAllocator,
        tagged: core.mem.TaggedAllocator,
        props: core.event.Properties,
        io: std.Io,
        amqp_client: amqp.Client,
        breakers: *amqp.Client.BreakerRegistry,
        config: core.config.BaseConfig = .{ .credentials = .{ .username = "", .password = "" } },
    };
    var persistent = core.mem.PersistentAllocator.init(io, a);
    defer persistent.deinit();
    const root = try persistent.suballocator("test-di");
    var breakers = amqp.Client.BreakerRegistry.init(io, a);
    defer breakers.deinit();
    var buf: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    var logger = amqp.Client.Logging.init(io, &writer);
    const accepting_client = logger.client();
    var failing_client_ops = accepting_client.vtable.*;
    failing_client_ops.publish = struct {
        fn publish(_: *anyopaque, _: core.schema.SendMessage, _: amqp.Client.ChannelOpts) anyerror!void {
            return error.TestPublishFailed;
        }
    }.publish;
    var providers = Def{
        .persistent = &persistent,
        .tagged = root,
        .props = .{ .correlation_id = .newRoot(io, 1, 2) },
        .io = io,
        .amqp_client = accepting_client,
        .breakers = &breakers,
    };
    var orders_metrics: amqp.driver_metrics.State = .{};
    var audit_metrics: amqp.driver_metrics.State = .{};
    const Mount = struct { metrics: *amqp.driver_metrics.State };
    var orders: Mount = .{ .metrics = &orders_metrics };
    var audit: Mount = .{ .metrics = &audit_metrics };
    var deps = core.deps.DependencyContainer(struct {}).newBlank(io, D, root)
        .static(.all, &providers).static(.orders, &orders).static(.audit, &audit);
    defer deps.deinit(root);
    var server: kwatcher.server.Server(@TypeOf(deps), D) = undefined;
    server.io = io;
    server.bound = .init(false);
    try server.bindAllocatorMetrics(&.{});
    if (core.route_metrics.enabled) {
        server.metrics_identity = @TypeOf(server.metrics_identity).init();
        var unbound = (try server.snapshotMetrics(a)).?;
        defer unbound.deinit(a);
        try std.testing.expectEqual(null, unbound.drivers[1]);
        try std.testing.expectEqual(null, unbound.drivers[2]);
    }
    server.handlers[1] = H[1].init(io);
    defer server.handlers[1].deinit(a);
    server.handlers[2] = H[2].init(io);
    defer server.handlers[2].deinit(a);
    if (core.route_metrics.enabled) server.component_sources = &.{};
    inline for (.{ .orders, .audit }, 1..) |key, index| {
        var inj = try deps.compile(key, .static, a);
        defer @TypeOf(deps).reset(&inj, key, .static, a);
        try server.handlers[index].bindDriverMetrics(&inj);
        const tag = @field(ET, @tagName(key) ++ "_raw");
        const event = E{
            .event_type = tag,
            .properties = providers.props,
            .event_data = @unionInit(EV, @tagName(key), .{ .raw = .{
                .exchange = "amq.direct",
                .routing_key = "identical.destination",
                .body = "{}",
                .encoding = .json,
                .norecord = true,
                .publisher_key = "test",
                .owner = a,
            } }),
        };
        for (0..index) |_| try server.handlers[index].handle(tag, event, &inj);
        providers.amqp_client.vtable = &failing_client_ops;
        try std.testing.expectError(error.TestPublishFailed, server.handlers[index].handle(tag, event, &inj));
        providers.amqp_client = accepting_client;
    }
    // Both native handler events and recorder updates are read from the
    // mounted owner, with no route, connection or file path in its identity.
    orders_metrics.increment(.recordings_created);
    server.bound.store(true, .release);
    if (!core.route_metrics.enabled) {
        try std.testing.expectEqual(null, try server.snapshotMetrics(a));
        return;
    }
    var first = (try server.snapshotMetrics(a)).?;
    defer first.deinit(a);
    var again = (try server.snapshotMetrics(a)).?;
    defer again.deinit(a);
    try std.testing.expectEqualStrings("publish-metrics", first.labels.client_name);
    try std.testing.expectEqualStrings("unknown", first.labels.client_id);
    try std.testing.expect(first.labels.host.len > 0);
    try std.testing.expectEqualStrings("orders", first.drivers[1].?.driver);
    try std.testing.expectEqualStrings("audit", first.drivers[2].?.driver);
    const Values = @TypeOf(first.drivers[1].?.values);
    try std.testing.expectEqualStrings("kwatcher_amqp_publish_accepted_total", Values.definitions.publishes_accepted.name);
    try std.testing.expectEqual(@as(u64, 1), first.drivers[1].?.values.publishes_accepted);
    try std.testing.expectEqual(@as(u64, 2), first.drivers[2].?.values.publishes_accepted);
    try std.testing.expectEqual(1, first.drivers[1].?.values.get(.publish_errors));
    try std.testing.expectEqual(1, first.drivers[2].?.values.get(.publish_errors));
    try std.testing.expectEqual(1, first.drivers[1].?.values.get(.recordings_created));
    try std.testing.expectEqual(0, first.drivers[2].?.values.get(.recordings_created));
    try std.testing.expectEqualDeep(first.drivers, again.drivers);
}

comptime {
    std.testing.refAllDecls(@This());
}
