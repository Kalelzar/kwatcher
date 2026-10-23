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

//! The resolution driver: fetches every `Secret(T)` binding of the app
//! config from the SECRET protocol and flips the slots in place.
//!
//! This is an ordinary client of the protocol's public API — nothing in
//! kw-protocol knows config resolution exists. Two delivery paths feed each
//! slot, both funneling through the write-once `Secret(T).set`:
//!
//!  - a low-latency callback: the cron tick registers a heap event with
//!    `SecretRegistry.getOrRequest`; when the response is decrypted the
//!    registry re-enqueues it and `Actions.kw_config_apply` runs;
//!  - a polling catch-up: every tick applies any identifier that is already
//!    in the registry cache (covers dropped callback events, and the
//!    no-action-driver configuration).
//!
//! Unanswered requests are re-published forever on a doubling backoff, one
//! warning per attempt — v0 silence is indistinguishable from denial, so
//! the loop never gives up (the `unrouted:secret-get` route already shouts
//! when no store is listening at all).

const std = @import("std");
const metac = @import("kw-core").meta;
const PersistentAllocator = @import("kw-core").mem.PersistentAllocator;
const TaggedAllocator = @import("kw-core").mem.TaggedAllocator;
const log = std.log.scoped(.kw_config);

const core = @import("kw-core");
const dep = core.deps;
const protocol = @import("kw-protocol");

const secret_field = @import("secret_field.zig");
const Binding = secret_field.Binding;

const SecretRegistry = protocol.secret.registry;

pub const Options = struct {
    /// The protocol list the app passes to `protocol.use` — checked at
    /// comptime: Secret fields need `.secret` (and its prerequisite
    /// `.client_registration`) on the wire.
    protocols: []const protocol.Kind,
    /// Lazy accessor for the app's action-driver scheduler type:
    /// `struct { pub fn Action() type { return Scheduler(.action); } }`.
    /// Lazy because a direct `Drivers` value would close a comptime cycle
    /// (routes → drivers → routes). Null drops the callback path and
    /// resolves by polling alone.
    schedulers: ?type = null,
    /// Config sub-paths to expose as injectable `Resolved(SubType)`
    /// snapshots, in addition to the whole-config snapshot ("app", ...).
    projections: []const []const u8 = &.{},
    /// First re-request delay; doubles per unanswered attempt.
    backoff_initial_s: u64 = 30,
    /// Backoff ceiling.
    backoff_max_s: u64 = 600,
    /// Path prefixes that must never be secret-backed: anything the
    /// bootstrap consumes before AMQP (and thus secret resolution) can
    /// exist. Extend when an app has more bootstrap-critical sections.
    forbidden_prefixes: []const []const u8 = &.{ "driver.amqp", "server", "protocols" },
};

pub fn Resolver(comptime Config: type, comptime options: Options) type {
    const bs = secret_field.bindings(Config);

    // Policy checks, eagerly at instantiation: bootstrap-critical paths
    // cannot be secret-backed, and the wire protocols must actually be
    // spoken when there is anything to resolve.
    comptime {
        for (bs) |b| {
            for (options.forbidden_prefixes) |prefix| {
                const hit = std.mem.eql(u8, b.path, prefix) or
                    (b.path.len > prefix.len and
                        std.mem.startsWith(u8, b.path, prefix) and
                        b.path[prefix.len] == '.');
                if (hit)
                    @compileError("kw-config: config secret at '" ++ b.path ++
                        "' is bootstrap-critical (prefix '" ++ prefix ++
                        "'): it is needed before AMQP/secret resolution can exist");
            }
        }
        if (bs.len > 0) {
            var has_secret = false;
            var has_creg = false;
            for (options.protocols) |p| {
                if (p == .secret) has_secret = true;
                if (p == .client_registration) has_creg = true;
            }
            if (!has_secret or !has_creg)
                @compileError("kw-config: the config declares Secret fields but the app's " ++
                    "protocol list lacks .secret/.client_registration");
        }
    }

    return struct {
        pub const bindings = bs;

        const BindingState = struct {
            /// A pending callback event is armed with the registry.
            registered: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
            attempts: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
            /// Wall-clock ms deadline for the next re-request.
            next_ms: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),
            /// Current backoff span (ms); doubles per attempt up to the cap.
            backoff_ms: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
        };
        var states: [bs.len]BindingState = @splat(.{});

        /// Cron surface: stitch `cron.From(<Resolver>.Timers)` into the cron
        /// driver's routes. Apps wanting a different cadence can write their
        /// own one-line timer calling `tick`.
        pub const Timers = struct {
            pub fn @"kw_config_secret_resolve */10 * * * * *"(inj: *dep.DepCtx) !void {
                try tick(inj);
            }
        };

        /// Startup surface: stitch
        /// `.lifecycle(core.lifecycle.From(<Resolver>.Lifecycle))` into the
        /// driver registry. Kicks the first resolution round the moment the
        /// drivers are up instead of waiting out the first cron period; the
        /// timer remains the backoff/retry and re-resolution engine.
        pub const Lifecycle = struct {
            pub fn @"START @kw-config-resolve"(inj: *dep.DepCtx) !void {
                try tick(inj);
            }
        };

        /// Action surface: stitch `action.From(<Resolver>.Actions)` into the
        /// action driver's routes (required only when `options.schedulers`
        /// is set — it is the callback the registry fires on delivery).
        pub const Actions = struct {
            pub fn kw_config_apply(ctx: struct { usize }, inj: *dep.DepCtx) !void {
                try applyIndex(ctx[0], inj);
            }
        };

        /// One resolution pass. Called by the cron timer; callable directly
        /// by an app-owned timer instead.
        pub fn tick(inj: *dep.DepCtx) !void {
            if (comptime bs.len == 0) return;
            const conf = try inj.require(*Config);
            const reg = try inj.require(*SecretRegistry);
            const persistent = try (try inj.require(*PersistentAllocator)).allocatorFor("kwatcher:protocol:secret:tick");
            const io = try inj.require(std.Io);
            const now = std.Io.Clock.real.now(io).toMilliseconds();
            inline for (bs, 0..) |b, i| {
                const slot = secret_field.fieldAt(Config, b.path, conf);
                if (!slot.isResolved()) {
                    try tickOne(b, i, slot, reg, persistent, now, inj);
                }
            }
        }

        fn tickOne(
            comptime b: Binding,
            comptime i: usize,
            slot: *secret_field.Secret(b.Value),
            reg: *SecretRegistry,
            persistent: std.mem.Allocator,
            now: i64,
            inj: *dep.DepCtx,
        ) !void {
            if (slot.identifier.len == 0) {
                log.err(
                    "config secret at '" ++ b.path ++
                        "' has no identifier: the JSON must bind it to \"@<identifier>\"",
                    .{},
                );
                return;
            }

            // Cache catch-up: covers answers that raced the previous tick,
            // dropped callback events, and the polling-only configuration.
            if (reg.get(try inj.require(std.Io), slot.identifier)) |plaintext| {
                applySlot(b, slot, plaintext, persistent);
                return;
            }

            const st = &states[i];
            const ssched = try inj.require(protocol.secret.Scheduler);

            if (!st.registered.load(.acquire)) {
                if (comptime options.schedulers) |schedulers| {
                    // First round: arm the delivery callback and request.
                    const ASched = schedulers.Action();
                    const CallCtx = metac.params(@TypeOf(ASched.callLater))[1].type.?;
                    comptime {
                        if (!@hasField(CallCtx, "kw_config_apply"))
                            @compileError("kw-config: stitch action.From(<Resolver>.Actions) into the " ++
                                "action driver's routes (its scheduler has no 'kw_config_apply' route)");
                    }
                    const asched = try inj.require(ASched);
                    const cb = try asched.callLater(.{ .kw_config_apply = .{i} }, .{ .inj = inj });
                    const ev = try persistent.create(@TypeOf(cb));
                    errdefer persistent.destroy(ev);
                    ev.* = cb;
                    if (try reg.getOrRequest(try inj.require(std.Io), persistent, slot.identifier, @ptrCast(ev), ssched, .{ .inj = inj })) |plaintext| {
                        persistent.destroy(ev);
                        applySlot(b, slot, plaintext, persistent);
                        return;
                    }
                } else {
                    // Polling-only: plain request, the tick catch-up applies it.
                    try ssched.publish(.{ .@"secret-get" = .{slot.identifier} }, .{ .inj = inj });
                }
                st.registered.store(true, .release);
                st.attempts.store(1, .release);
                const backoff = options.backoff_initial_s * std.time.ms_per_s;
                st.backoff_ms.store(backoff, .release);
                st.next_ms.store(now + @as(i64, @intCast(backoff)), .release);
                log.info(
                    "requested config secret at '" ++ b.path ++ "' ('{s}')",
                    .{slot.identifier},
                );
            } else if (now >= st.next_ms.load(.acquire)) {
                // Unanswered: silence is indistinguishable from denial, so
                // warn loudly and re-request forever on a doubling backoff.
                // The original callback event (if any) stays armed with the
                // registry — re-publishing must NOT add another.
                const attempts = st.attempts.fetchAdd(1, .acq_rel) + 1;
                const prev = st.backoff_ms.load(.acquire);
                const backoff = @min(prev * 2, options.backoff_max_s * std.time.ms_per_s);
                st.backoff_ms.store(backoff, .release);
                st.next_ms.store(now + @as(i64, @intCast(backoff)), .release);
                log.warn(
                    "config secret at '" ++ b.path ++
                        "' ('{s}') unresolved after {d} attempt(s); re-requesting",
                    .{ slot.identifier, attempts },
                );
                try ssched.publish(.{ .@"secret-get" = .{slot.identifier} }, .{ .inj = inj });
            }
        }

        fn applyIndex(idx: usize, inj: *dep.DepCtx) !void {
            if (comptime bs.len == 0) return;
            const io = try inj.require(std.Io);
            const conf = try inj.require(*Config);
            const reg = try inj.require(*SecretRegistry);
            const persistent = try (try inj.require(*PersistentAllocator)).allocatorFor("kwatcher:protocol:secret:apply");
            inline for (bs, 0..) |b, i| {
                if (i == idx) {
                    const slot = secret_field.fieldAt(Config, b.path, conf);
                    if (slot.isResolved()) return;
                    // The registry puts strictly before dispatching pending
                    // events, so the plaintext is in the cache by now.
                    const plaintext = reg.get(io, slot.identifier) orelse return;
                    applySlot(b, slot, plaintext, persistent);
                    return;
                }
            }
            log.warn("kw_config_apply got an out-of-range binding index: {d}", .{idx});
        }

        /// Parse the delivered plaintext as the declared type and publish it
        /// into the slot. The slot must own its value — the registry frees
        /// and zeroizes its copy on a re-delivery — hence the dupe/parse
        /// into the persistent allocator. Malformed secrets stay unresolved
        /// and keep the retry loop alive: a store re-answering with a fixed
        /// value eventually lands.
        fn applySlot(
            comptime b: Binding,
            slot: *secret_field.Secret(b.Value),
            plaintext: []const u8,
            persistent: std.mem.Allocator,
        ) void {
            const v = parseValue(b.Value, persistent, plaintext) catch |err| {
                log.err(
                    "config secret at '" ++ b.path ++ "' ('{s}') failed to parse as " ++
                        @typeName(b.Value) ++ ": {}",
                    .{ slot.identifier, err },
                );
                return;
            };
            if (slot.set(v)) {
                log.info(
                    "resolved config secret at '" ++ b.path ++ "' ('{s}')",
                    .{slot.identifier},
                );
            } else {
                // Lost the write-once race. Strings are freed; a JSON-parsed
                // graph leaks its interior allocations — bounded to at most
                // one loser per binding for the whole run.
                if (comptime b.Value == []const u8 or b.Value == []u8) {
                    persistent.free(v);
                }
            }
        }

        // ====================================================================
        // DI surface
        // ====================================================================

        fn ProjectionCtx(comptime path: []const u8) type {
            const Sub = secret_field.FieldAt(Config, path);
            return struct {
                pub fn snapshotFac(conf: *Config) !secret_field.Resolved(Sub) {
                    return secret_field.snapshot(Sub, secret_field.fieldAtConst(Config, path, conf));
                }
            };
        }

        /// Deps extension (`.with(.all, <Resolver>.Deps, allocator)`):
        /// registers a snapshot factory for the whole config plus one per
        /// `options.projections` path. Factories run on every require, so
        /// each handler invocation sees the current resolution state as a
        /// plain struct of `?T`s.
        pub const Deps = DepsImpl(&[_][]const u8{""} ++ options.projections);

        fn DepsImpl(comptime paths: []const []const u8) type {
            return struct {
                pub fn apply(
                    dephub: anytype,
                    comptime category: anytype,
                    allocator: TaggedAllocator,
                    comptime C: type,
                ) Return(category, C, @TypeOf(dephub)) {
                    comptime {
                        if (C != Config)
                            @compileError("kw-config: Deps registered against a container of a different Config type");
                    }
                    const H = struct {
                        var fixme_move_elsewhere_cache = ProjectionCtx(paths[0]){};
                    };
                    const next = dephub.static(.all, &H.fixme_move_elsewhere_cache);
                    if (comptime paths.len == 1) {
                        return next;
                    } else {
                        return DepsImpl(paths[1..]).apply(next, category, allocator, C);
                    }
                }

                pub fn Return(
                    comptime category: anytype,
                    comptime C: type,
                    comptime DH: type,
                ) type {
                    const Next = DH.Static(.all, *ProjectionCtx(paths[0]));
                    if (comptime paths.len == 1) return Next;
                    return DepsImpl(paths[1..]).Return(category, C, Next);
                }
            };
        }

        /// Completing factory for a driver-owned plain config type whose
        /// schema subtree was `Secretize`d: registered at the driver's
        /// category IN PLACE of the `default.config(Plain, path)` line. The
        /// factory fails (so the scope cannot actualize and is retried)
        /// until every slot in the subtree is resolved, then materializes a
        /// stable plain `Plain` once — the driver itself never learns any
        /// of this. Not usable for configs consumed eagerly at driver init:
        /// init runs before the first resolution is possible.
        pub fn Provide(comptime path: []const u8, comptime Plain: type) type {
            const SchemaSub = secret_field.FieldAt(Config, path);
            const Ctx = struct {
                const CState = enum(u8) { empty, writing, ready };
                var state = std.atomic.Value(u8).init(@backingInt(CState.empty));
                var cache: Plain = undefined;

                pub fn completedFac(conf: *Config) !*Plain {
                    if (state.load(.acquire) == @backingInt(CState.ready)) return &cache;
                    var tmp: Plain = undefined;
                    try fill(Plain, SchemaSub, &tmp, secret_field.fieldAtConst(Config, path, conf));
                    if (state.cmpxchgStrong(
                        @backingInt(CState.empty),
                        @backingInt(CState.writing),
                        .acq_rel,
                        .acquire,
                    ) == null) {
                        cache = tmp;
                        state.store(@backingInt(CState.ready), .release);
                        return &cache;
                    }
                    // A concurrent actualization won the fill; its value is
                    // identical (write-once slots), just wait it out.
                    while (state.load(.acquire) != @backingInt(CState.ready)) {
                        std.atomic.spinLoopHint();
                    }
                    return &cache;
                }
            };
            return struct {
                /// The registered static context (exposed for tests; the DI
                /// contract only reads `apply`/`Return`).
                pub const Context = Ctx;

                pub fn apply(
                    dephub: anytype,
                    comptime category: anytype,
                    allocator: TaggedAllocator,
                    comptime C: type,
                ) Return(category, C, @TypeOf(dephub)) {
                    comptime {
                        if (C != Config)
                            @compileError("kw-config: Provide registered against a container of a different Config type");
                    }
                    _ = allocator;
                    const H = struct {
                        var fixme_move_elsewhere_cache = Ctx{};
                    };
                    return dephub.static(category, &H.fixme_move_elsewhere_cache);
                }

                pub fn Return(
                    comptime category: anytype,
                    comptime C: type,
                    comptime DH: type,
                ) type {
                    _ = C;
                    return DH.Static(category, *Ctx);
                }
            };
        }
    };
}

/// Materialize a Secretized schema value into the driver's plain type:
/// slots must all be resolved (else `error.SecretUnresolved`); untouched
/// subtrees are copied wholesale.
fn fill(
    comptime P: type,
    comptime S: type,
    dst: *P,
    src: *const S,
) error{SecretUnresolved}!void {
    if (comptime P == S) {
        dst.* = src.*;
        return;
    }
    comptime {
        if (@typeInfo(P) != .@"struct" or @typeInfo(S) != .@"struct")
            @compileError("kw-config: cannot materialize " ++ @typeName(S) ++ " into " ++ @typeName(P));
    }
    inline for (metac.fields(P)) |f| {
        const SF = @FieldType(S, f.name);
        if (comptime secret_field.isSecret(SF)) {
            comptime {
                if (SF.Value != f.type)
                    @compileError("kw-config: secretized field '" ++ f.name ++ "' is Secret(" ++
                        @typeName(SF.Value) ++ ") but the plain type wants " ++ @typeName(f.type));
            }
            @field(dst.*, f.name) = @field(src.*, f.name).get() orelse return error.SecretUnresolved;
        } else {
            try fill(f.type, SF, &@field(dst.*, f.name), &@field(src.*, f.name));
        }
    }
}

/// Plaintext bytes → the declared field type. Strings take the bytes raw
/// (no quoting demanded of stores); anything else is parsed as JSON.
pub fn parseValue(comptime T: type, allocator: std.mem.Allocator, plaintext: []const u8) !T {
    if (comptime T == []const u8 or T == []u8) {
        return try allocator.dupe(u8, plaintext);
    }
    return try std.json.parseFromSliceLeaky(T, allocator, plaintext, .{ .allocate = .alloc_always });
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "parseValue: strings are raw bytes, the rest is JSON" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const s = try parseValue([]const u8, a, "hunter2 with spaces, not json");
    try testing.expectEqualStrings("hunter2 with spaces, not json", s);

    const n = try parseValue(u32, a, "1234");
    try testing.expectEqual(@as(u32, 1234), n);

    const Pair = struct { user: []const u8, pass: []const u8 };
    const p = try parseValue(Pair, a,
        \\{ "user": "svc", "pass": "hunter2" }
    );
    try testing.expectEqualStrings("svc", p.user);
    try testing.expectEqualStrings("hunter2", p.pass);

    try testing.expectError(error.SyntaxError, parseValue(u32, a, "not a number"));
}

const FakePlain = struct {
    host: []const u8 = "localhost",
    port: u16 = 8080,
    tls: struct {
        cert: []const u8 = "",
        key_passphrase: []const u8 = "",
    } = .{},

    pub fn portDoubled(self: @This()) u32 {
        return @as(u32, self.port) * 2;
    }
};

const FakeSchema = secret_field.Secretize(FakePlain, &.{"tls.key_passphrase"});

test "fill errors until every slot is resolved, then materializes the plain type" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var schema_value = try std.json.parseFromSliceLeaky(FakeSchema, arena.allocator(),
        \\{ "host": "example.org", "port": 9090,
        \\  "tls": { "cert": "/etc/cert.pem", "key_passphrase": "@tls/passphrase" } }
    , .{ .allocate = .alloc_always });

    var plain: FakePlain = undefined;
    try testing.expectError(
        error.SecretUnresolved,
        fill(FakePlain, FakeSchema, &plain, &schema_value),
    );

    try testing.expect(secret_field.fieldAt(FakeSchema, "tls.key_passphrase", &schema_value).set("s3cr3t"));

    try fill(FakePlain, FakeSchema, &plain, &schema_value);
    try testing.expectEqualStrings("example.org", plain.host);
    try testing.expectEqual(@as(u16, 9090), plain.port);
    try testing.expectEqualStrings("/etc/cert.pem", plain.tls.cert);
    try testing.expectEqualStrings("s3cr3t", plain.tls.key_passphrase);
    // The plain type keeps its decls — the whole point of materializing.
    try testing.expectEqual(@as(u32, 18180), plain.portDoubled());
}

const TestConfig = struct {
    driver: struct {
        fake: FakeSchema = undefined,
    },
    app: struct {
        token: secret_field.Secret([]const u8),
        pin: secret_field.Secret(u32),
        greeting: []const u8 = "hi",
    },
};

const TestResolver = Resolver(TestConfig, .{
    .protocols = &.{ .client_registration, .secret },
    .projections = &.{"app"},
});

test "Provide's completing factory gates on resolution and then caches" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var conf: TestConfig = undefined;
    conf.driver.fake = try std.json.parseFromSliceLeaky(FakeSchema, arena.allocator(),
        \\{ "host": "example.org",
        \\  "tls": { "cert": "/etc/cert.pem", "key_passphrase": "@tls/passphrase" } }
    , .{ .allocate = .alloc_always });

    // The factory is a decl on the static ctx the extension registers;
    // call it directly the way the DI's static_factory wrapper would.
    const P = TestResolver.Provide("driver.fake", FakePlain);

    // Not resolved yet: the dependency cannot be actualized.
    try testing.expectError(error.SecretUnresolved, P.Context.completedFac(&conf));

    try testing.expect(secret_field.fieldAt(TestConfig, "driver.fake.tls.key_passphrase", &conf).set("s3cr3t"));

    const plain = try P.Context.completedFac(&conf);
    try testing.expectEqualStrings("example.org", plain.host);
    try testing.expectEqualStrings("s3cr3t", plain.tls.key_passphrase);
    // Second call returns the same materialized instance.
    const again = try P.Context.completedFac(&conf);
    try testing.expectEqual(plain, again);
}

test "snapshot factory body produces per-call views" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var conf: TestConfig = undefined;
    conf.driver.fake = try std.json.parseFromSliceLeaky(FakeSchema, arena.allocator(),
        \\{ "host": "h", "tls": { "cert": "", "key_passphrase": "@x" } }
    , .{ .allocate = .alloc_always });
    conf.app = .{
        .token = try secret_field.Secret([]const u8).fromRef("@api/token"),
        .pin = try secret_field.Secret(u32).fromRef("@api/pin"),
    };

    const AppSub = secret_field.FieldAt(TestConfig, "app");
    const before = secret_field.snapshot(AppSub, &conf.app);
    try testing.expect(before.token == null);

    try testing.expect(conf.app.token.set("tok"));
    const after = secret_field.snapshot(AppSub, &conf.app);
    try testing.expectEqualStrings("tok", after.token.?);
    try testing.expect(after.pin == null);
}

// Ref all decls — Resolver is generic: instantiate with the test config.
// tick/applyIndex need a live DepCtx (exercised by the example app); the
// comptime machinery and factories are covered above.
comptime {
    std.testing.refAllDecls(@This());
    _ = TestResolver.Timers;
    _ = TestResolver.Actions;
    _ = TestResolver.Deps;
    _ = TestResolver.bindings;
}
