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

//! kw-sql: the driver of a SQL database, for the backends that kw-orm has.
//!
//! Turns an ORM into a kwatcher driver: routes are plain functions that receive
//! a database connection (folded into the standard `call(inj, context)` route
//! contract via `CallCtx`) and run queries through the comptime query builder
//! (or raw ones). Like the action driver it never listens (no background loop,
//! `jobs(0)`), but it takes a config.
//!
//! Route containers may also declare ORM table definitions as pub decls
//! (`pub const Visit = sqlite.orm.Table(.visit, ...)`). `From` collects them,
//! and the driver migrates them when it has a connection. Tables that another
//! application owns (`External`) are only checked.
//!
//! What a backend `B` declares:
//!
//! | Declaration | |
//! |---|---|
//! | `kind` | the driver kind |
//! | `orm` | its kw-orm module, with `Backend`, `Db` and `checkTable` |
//! | `Config` | the driver's config |
//! | `Connection` | `init(io, conf, allocator, plan)`, `deinit()`, and `lease()`, whose result has `db()` and `release()`; it applies the `Plan` once it is connected |
//! | `rawQuery` | one statement for the introspection console |
//!
//! The contract every driver must satisfy is enforced at comptime by
//! `packages/core/src/driver.zig` → `AssertDriver`, which the driver packages
//! check their driver with.

const std = @import("std");
const metac = @import("kw-core").meta;
const PersistentAllocator = @import("kw-core").mem.PersistentAllocator;
const TaggedAllocator = @import("kw-core").mem.TaggedAllocator;
const klib = @import("klib");

const dep = @import("kw-core").deps;
const server = @import("kw-core");
const Event = @import("kw-core").event.Event;
const EventProperties = @import("kw-core").event.Properties;

const meta = @import("kw-core").meta;
const shared = @import("kw-core").shared;
const MPMCQueue = @import("kw-core").queue.StaticStrict;

pub fn SqlDriver(comptime B: type) type {
    return struct {
        const log = std.log.scoped(B.kind);

        /// Schema work is comptime and grows with tables, columns and foreign keys;
        /// the default quota of 1000 runs out at about ten tables.
        const schema_quota = 100_000;
        const Root = @This();

        /// The ORM this driver fronts.
        pub const orm = B.orm;
        pub const Db = orm.Db;
        pub const kind = B.kind;
        pub const Config = B.Config;

        /// What a driver's connection does with the tables, once it is there.
        pub const Plan = struct {
            /// The application, as whose the migrations are kept.
            owner: []const u8,
            /// The committed history and the build-time candidate, or null for an
            /// application without migrations, whose tables are created if missing.
            migrations: ?struct {
                committed: []const orm.runner.Committed,
                candidate: ?orm.runner.Candidate,
            },
            /// Everything that `CREATE ... IF NOT EXISTS` creates.
            create: []const u8,
            /// Fails if a table of another application isn't as declared here.
            checkExternal: *const fn (*Db, std.mem.Allocator) anyerror!void,

            pub fn apply(self: Plan, io: std.Io, db: *Db, allocator: std.mem.Allocator) !void {
                if (self.migrations) |m| {
                    // Committed history first, then the candidate. The runner has its
                    // own transaction.
                    try orm.runner.applyAs(io, db, self.owner, m.committed, m.candidate, allocator);
                } else if (self.create.len != 0) {
                    // All or nothing: a failure halfway mustn't leave some of the
                    // tables behind.
                    try orm.Backend.beginMigration(db);
                    errdefer orm.Backend.rollbackMigration(db);
                    try db.execAll(self.create);
                    try orm.Backend.commitMigration(db);
                }
                try self.checkExternal(db, allocator);
            }
        };

        /// The context handed to a route's generated `call`: the schedulable payload
        /// plus the driver's connection, folded together so `call` keeps the standard
        /// two-parameter driver signature (`call(inj, context)`).
        pub fn CallCtx(comptime T: type) type {
            return struct {
                db: *Db,
                ctx: T,
            };
        }

        pub const Driver = shared.DriverBuilder(DriverBuilder, true);

        /// Comptime carrier letting a table definition ride the `.routes()` slice —
        /// the fluent builder's only channel into the driver. `DriverBuilder`
        /// partitions carriers out before any shared route helper sees them.
        pub fn TableCarrier(comptime T: type) type {
            return struct {
                pub const __kw_sql_table = {};
                pub const TableDef = T;
            };
        }

        pub fn isTableCarrier(comptime R: type) bool {
            return @typeInfo(R) == .@"struct" and @hasDecl(R, "__kw_sql_table");
        }

        /// Comptime carrier wiring an app's migration history into the driver, riding
        /// the `.routes()` slice like `TableCarrier`. `snapshot` is the committed
        /// schema IR (`migrations/schema.zon`, wired as a zon import by the build);
        /// `Embedded` is the generated module embedding the committed migration files
        /// (duck-typed: `pub const all: []const struct { version, up, down }`).
        pub fn MigrationSource(comptime snapshot: orm.ir.Schema, comptime Embedded: type) type {
            return struct {
                pub const __kw_sql_migrations = {};
                pub const committed_snapshot = snapshot;
                pub const EmbeddedMigrations = Embedded;
            };
        }

        fn isMigrationSource(comptime R: type) bool {
            return @typeInfo(R) == .@"struct" and @hasDecl(R, "__kw_sql_migrations");
        }

        /// The MigrationSource carrier as a routes-slice fragment, so wiring reads
        /// as plain concatenation: `.routes(From(Container) ++ Migrations(snap, Em))`.
        pub fn Migrations(comptime snapshot: orm.ir.Schema, comptime Embedded: type) []const type {
            return &.{MigrationSource(snapshot, Embedded)};
        }

        /// The routes slice minus carriers, order preserved (order = RouteKeys
        /// enum order = dispatch index).
        fn RealRoutes(comptime Rs: []const type) []const type {
            comptime {
                @setEvalBranchQuota(schema_quota);
                var routes: []const type = &.{};
                for (Rs) |R| {
                    if (!isTableCarrier(R) and !isMigrationSource(R)) routes = routes ++ &[_]type{R};
                }
                return routes;
            }
        }

        /// The migration source extracted from the routes slice, if any.
        fn MigrationDef(comptime Rs: []const type) ?type {
            comptime {
                @setEvalBranchQuota(schema_quota);
                var found: ?type = null;
                for (Rs) |R| {
                    if (isMigrationSource(R)) {
                        if (found != null) @compileError("At most one MigrationSource may be wired per database driver.");
                        found = R;
                    }
                }
                return found;
            }
        }

        /// The table definitions extracted from carriers, order preserved: those that
        /// the application owns, or those that it doesn't (`External`).
        fn TableDefs(comptime Rs: []const type, comptime external: bool) []const type {
            comptime {
                @setEvalBranchQuota(schema_quota);
                var tables: []const type = &.{};
                for (Rs) |R| {
                    if (isTableCarrier(R) and R.TableDef.external == external) tables = tables ++ &[_]type{R.TableDef};
                }
                return tables;
            }
        }

        pub fn DriverBuilder(
            comptime driver_key: @EnumLiteral(),
            comptime config: []const u8,
            comptime listen: bool,
            comptime _jobs: comptime_int,
            comptime _Routes: []const type,
            comptime ErrorHandler: type,
        ) *const fn (comptime u12) type {
            _ = listen;
            _ = ErrorHandler;
            const Tables = TableDefs(_Routes, false);
            const ExternalTables = TableDefs(_Routes, true);
            const MigrationSrc = MigrationDef(_Routes);
            const H = struct {
                pub fn SqlHandler(comptime block_start: u12) type {
                    return struct {
                        pub const ConfigType = Root.Config;
                        pub const config_path = config;
                        pub const jobs = _jobs;
                        pub const key = driver_key;
                        pub const kind = Root.kind;
                        /// The table definitions collected from the route containers;
                        /// migrated at init.
                        pub const tables = Tables;
                        /// Those of other applications: checked, never migrated.
                        pub const external_tables = ExternalTables;
                        /// Schema IR + rendered DDL for the collected tables — the
                        /// surface the docgen backend consumes. Published here
                        /// because the backend cannot import the ORM itself: a second
                        /// ORM instance in the generator graph would not be
                        /// marker-identity-compatible with the app's table types.
                        pub const schema = blk: {
                            @setEvalBranchQuota(schema_quota);
                            break :blk orm.SchemaIr(Tables);
                        };
                        pub const schema_sql = blk: {
                            @setEvalBranchQuota(schema_quota);
                            var s: []const u8 = "";
                            for (Tables) |T| s = s ++ orm.TableGen(T) ++ ";\n" ++ orm.IndexGen(T);
                            break :blk s;
                        };
                        /// The migration source collected from the carrier (null when
                        /// the app didn't wire one; init then auto-migrates instead).
                        pub const migration_source = MigrationSrc;
                        pub const committed_migrations: []const orm.runner.Committed = blk: {
                            const M = MigrationSrc orelse break :blk &.{};
                            var res: []const orm.runner.Committed = &.{};
                            for (M.EmbeddedMigrations.all) |m| {
                                res = res ++ &[_]orm.runner.Committed{.{ .version = m.version, .up = m.up }};
                            }
                            break :blk res;
                        };
                        fn plan(owner: []const u8) Plan {
                            return .{
                                .owner = owner,
                                .migrations = if (MigrationSrc == null) null else .{
                                    .committed = committed_migrations,
                                    .candidate = if (candidate_up.len == 0) null else .{ .up = candidate_up, .down = candidate_down },
                                },
                                .create = schema_sql,
                                .checkExternal = &checkExternal,
                            };
                        }

                        fn checkExternal(db: *Db, allocator: std.mem.Allocator) anyerror!void {
                            inline for (ExternalTables) |T| try orm.checkTable(comptime orm.TableIrOf(T), db, allocator);
                        }

                        /// The build-time candidate migration: committed snapshot ->
                        /// current schema. Empty when they already match. Applied at
                        /// init by the runner, emitted as files by docgen.
                        pub const candidate_up: []const u8 = blk: {
                            @setEvalBranchQuota(schema_quota);
                            const old: orm.ir.Schema = if (MigrationSrc) |M| M.committed_snapshot else .{ .tables = &.{} };
                            break :blk orm.migration.renderMigration(orm.migration.diff(old, schema), .up);
                        };
                        pub const candidate_down: []const u8 = blk: {
                            @setEvalBranchQuota(schema_quota);
                            const old: orm.ir.Schema = if (MigrationSrc) |M| M.committed_snapshot else .{ .tables = &.{} };
                            break :blk orm.migration.renderMigration(orm.migration.diff(old, schema), .down);
                        };
                        /// The routes slice minus carriers — the per-route surface
                        /// docgen backends project (id/meta/CallContext/Result).
                        pub const Routes = RealRoutes(_Routes);
                        pub const RouteKeys = shared.EnumerateRoutes(Routes);
                        pub const CallContext = shared.UniteCallContext(Routes);
                        pub const Dependencies = shared.MergeDeps(Routes, &.{*PersistentAllocator});
                        pub const map = shared.RouteMap(Routes);

                        pub const EventType = enum(u12) {
                            call = block_start,
                        };

                        pub const EventValues = union(EventType) {
                            call: CallContext,
                        };

                        pub inline fn __block_end() u12 {
                            comptime {
                                return block_start + meta.count(EventType);
                            }
                        }

                        pub fn Yield(comptime ET: type, comptime EV: type, comptime client_name: []const u8) type {
                            const E = Event(ET, EV);
                            return struct {
                                const Self = @This();

                                queue: ?*MPMCQueue(E) = null,
                                io: std.Io,
                                conn: B.Connection,

                                pub const accepts = server.genAccepts(ET, EventType);

                                pub const Scheduler = struct {
                                    parent: *Self,

                                    /// The driver's connection, for what the database
                                    /// can do beside running routes.
                                    pub fn connection(self: @This()) *B.Connection {
                                        return &self.parent.conn;
                                    }

                                    pub fn call(self: @This(), data: CallContext, extra: struct { inj: ?*dep.DepCtx = null }) !void {
                                        const value = @unionInit(
                                            EV,
                                            @tagName(key),
                                            .{
                                                .call = data,
                                            },
                                        );

                                        var ev = E{
                                            .event_data = value,
                                            .event_type = @field(ET, @tagName(key) ++ "_call"),
                                        };

                                        if (extra.inj) |inj| {
                                            const p = try inj.require(EventProperties);
                                            if (p.correlation_id.isUnset()) {
                                                log.err("scheduling a query from a handler without a correlation id (bug)", .{});
                                            }
                                            ev.properties.correlation_id = p.correlation_id;
                                        }

                                        _ = self.parent.queue.?.tryPush(
                                            self.parent.io,
                                            ev,
                                            std.time.ns_per_ms * 1,
                                        ) catch |e| switch (e) {
                                            error.WouldBlock => {
                                                @panic("Preemptive execution is not implemented!");
                                            },
                                            else => return e,
                                        };
                                    }

                                    pub fn callLater(self: @This(), data: CallContext, extra: struct { inj: ?*dep.DepCtx = null }) !E {
                                        _ = self;
                                        const value = @unionInit(
                                            EV,
                                            @tagName(key),
                                            .{
                                                .call = data,
                                            },
                                        );

                                        var ev = E{
                                            .event_data = value,
                                            .event_type = @field(ET, @tagName(key) ++ "_call"),
                                        };

                                        if (extra.inj) |inj| {
                                            const p = try inj.require(EventProperties);
                                            if (p.correlation_id.isUnset()) {
                                                log.err("scheduling a query from a handler without a correlation id (bug)", .{});
                                            }
                                            ev.properties.correlation_id = p.correlation_id;
                                        }

                                        return ev;
                                    }

                                    /// Runs the route synchronously on the caller's
                                    /// thread and returns its result. The route tag is
                                    /// comptime so the result type flows through —
                                    /// unlike the queued paths, which discard results.
                                    /// Runs as its own correlation hop: the caller's
                                    /// correlation is saved and restored around the
                                    /// call (so nothing the outer route scheduled is
                                    /// orphaned), and the hop is relayed to the
                                    /// recorder through the internal driver's
                                    /// `.record` event.
                                    pub fn callImmediate(
                                        self: @This(),
                                        comptime tag: std.meta.Tag(CallContext),
                                        // @FieldType, not std.meta.TagPayload: the
                                        // latter's comptime field scan re-runs per
                                        // instantiation and blows the eval-branch
                                        // quota once a bridge inline-else expands
                                        // this for every route of a large driver.
                                        args: @FieldType(CallContext, @tagName(tag)),
                                        inj: *dep.DepCtx,
                                    ) anyerror!Routes[@backingInt(tag)].Result {
                                        const R = Routes[@backingInt(tag)];
                                        const props = try inj.require(*EventProperties);
                                        const saved = props.*;
                                        defer props.* = saved;
                                        props.beginDirect(self.parent.io);
                                        // The stamp lands before the route runs, so a
                                        // failing route still gets its record — same
                                        // as the queued path.
                                        _ = try server.event.stampRoute(inj, client_name, @tagName(Root.kind), @tagName(key), R.id);
                                        const result = call: {
                                            var lease = self.parent.conn.lease() catch |e| break :call @as(anyerror!R.Result, e);
                                            defer lease.release();
                                            break :call R.call(inj, .{ .db = lease.db(), .ctx = args });
                                        };
                                        props.finish(self.parent.io, if (result) |_| null else |e| e);
                                        const shim = try inj.require(server.scheduler.InternalSchedulerShim);
                                        const owner = try server.owned.Record.create(try (try inj.require(TaggedAllocator)).allocatorFor("callImmediate"));
                                        const heap = heap: {
                                            // Only until it is handed over: `result`
                                            // may well be an error.
                                            errdefer owner.deinit();
                                            const heap = try owner.arena.allocator().create(E);
                                            heap.* = try self.callLater(
                                                @unionInit(CallContext, @tagName(tag), try server.owned.clone(owner.arena.allocator(), args)),
                                                .{ .inj = inj },
                                            );
                                            heap.properties = props.*;
                                            break :heap heap;
                                        };
                                        shim.recordIndirect(@ptrCast(heap), .{ .allocator = owner.allocator() });
                                        return result;
                                    }
                                };

                                fn dispatch(data: CallContext, inj: *dep.DepCtx, conn: *B.Connection, comptime stamp: bool) anyerror!void {
                                    if (comptime Routes.len == 0) return;
                                    switch (data) {
                                        inline else => |rctx, tag| {
                                            const R = comptime Routes[@backingInt(tag)];
                                            if (comptime stamp) {
                                                _ = try server.event.stampRoute(inj, client_name, @tagName(Root.kind), @tagName(key), R.id);
                                            }
                                            // Queued events have no receiver: discard.
                                            var lease = try conn.lease();
                                            defer lease.release();
                                            _ = try R.call(inj, .{ .db = lease.db(), .ctx = rctx });
                                        },
                                    }
                                }

                                pub fn init(io: std.Io, conf: *ConfigType, tagged: TaggedAllocator) !@This() {
                                    return .{ .io = io, .conn = try .init(io, conf, tagged.allocator(), comptime plan(client_name)) };
                                }

                                pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
                                    _ = allocator;
                                    self.conn.deinit();
                                }

                                pub fn bind(self: *@This(), queue: *MPMCQueue(E)) void {
                                    self.queue = queue;
                                }

                                pub fn scheduler(self: *@This()) Scheduler {
                                    return .{
                                        .parent = self,
                                    };
                                }

                                pub fn watch(
                                    self: *@This(),
                                    io: std.Io,
                                    group: *std.Io.Group,
                                    deps: anytype,
                                    allocator: TaggedAllocator,
                                ) anyerror!void {
                                    _ = self;
                                    _ = io;
                                    _ = group;
                                    _ = deps;
                                    _ = allocator;
                                    // This driver never listens: it has no background loop.
                                }

                                pub fn stop(self: *@This()) void {
                                    _ = self;
                                }

                                pub fn handle(self: *@This(), comptime ehint: ET, event: E, inj: *dep.DepCtx) anyerror!void {
                                    const et: EventType = comptime @fromBackingInt(@intCast(@backingInt(ehint)));
                                    const ev: EventValues = @field(event.event_data, @tagName(key));

                                    switch (et) {
                                        inline .call => try dispatch(ev.call, inj, &self.conn, true),
                                    }
                                }
                            };
                        }
                    };
                }
            };

            return H.SqlHandler;
        }

        pub fn From(comptime Container: type) []type {
            comptime {
                var rp = RouteParser(){ .routes = &.{} };
                for (std.meta.declarations(Container)) |d| {
                    const decl = @field(Container, d);
                    if (@TypeOf(decl) == type) {
                        // Table definitions ride the routes slice as carriers;
                        // other pub types are none of our business.
                        if (orm.model.markerKind(decl)) |k| {
                            if (k == .table) rp = rp.extend(TableCarrier(decl));
                        }
                        continue;
                    }
                    if (@typeInfo(@TypeOf(decl)) != .@"fn") continue;
                    rp = rp.parse(Container, d);
                }
                return rp.routes;
            }
        }

        pub const CapabilityType = enum { name };

        pub const Capability = union(CapabilityType) {
            name: []const u8,
        };

        /// Docgen-facing route identity. `raw` is the original fn name — the doc
        /// index is keyed by it, so it survives `.mod(.{ .name = ... })` renames.
        pub const Meta = struct { raw: []const u8 };

        pub fn RouteBase(comptime HandlerFac: anytype, comptime parsed_id: []const u8, comptime route_meta: Meta) type {
            return struct {
                pub const Handler = HandlerFac(@This());
                pub const id = parsed_id;
                pub const meta = route_meta;

                pub const CallContext = Handler.CallContext;
                pub const Dependencies = Handler.Dependencies;
                pub const Result = Handler.Result;
                pub const call = Handler.call;
                pub const name = Handler.name;

                pub fn swap(comptime NextHandler: anytype) type {
                    return RouteBase(NextHandler, parsed_id, route_meta);
                }

                pub fn wrap(comptime NextHandlerFac: anytype) type {
                    return RouteBase(NextHandlerFac(HandlerFac).make, parsed_id, route_meta);
                }

                pub fn requires(comptime ct: anytype) void {
                    if (comptime !server.meta.hasKey(CapabilityType, ct)) {
                        @compileError(
                            "Required capability '" ++ @tagName(ct) ++ "' is not supported by database routes.",
                        );
                    }
                }

                pub fn satisfies(comptime ct: anytype) bool {
                    return server.meta.hasKey(CapabilityType, ct);
                }

                pub fn mod(
                    comptime capability: Capability,
                ) type {
                    return switch (capability) {
                        inline .name => |n| RouteBase(HandlerFac, n, route_meta),
                    };
                }

                pub fn query(comptime ct: anytype) @FieldType(
                    Capability,
                    @tagName(ct),
                ) {
                    requires(ct);
                    return switch (ct) {
                        .name => parsed_id,
                        else => unreachable,
                    };
                }
            };
        }

        pub fn RouteParser() type {
            return struct {
                routes: []type,

                fn extend(comptime self: @This(), comptime Other: type) @This() {
                    comptime {
                        const routes = blk: {
                            var routes: [self.routes.len + 1]type = undefined;
                            for (self.routes, 0..) |o, i| {
                                routes[i] = o;
                            }
                            routes[self.routes.len] = Other;
                            break :blk routes;
                        };
                        return .{
                            .routes = @constCast(&routes),
                        };
                    }
                }

                pub fn parse(
                    comptime self: @This(),
                    comptime Container: type,
                    comptime fnname: []const u8,
                ) @This() {
                    comptime {
                        const f = @field(Container, fnname);

                        const fargs = metac.params(@TypeOf(f));
                        const has_context = fargs.len > 0 and blk: {
                            const ti = @typeInfo(fargs[0].type.?);
                            switch (ti) {
                                .@"struct" => |s| break :blk s.is_tuple,
                                else => break :blk false,
                            }
                        };

                        // The connection param is mandatory: right after the
                        // call-context tuple, or first when there is none. It is
                        // threaded by dispatch, not DI — deliberately absent from
                        // Dependencies.
                        const db_idx = if (has_context) 1 else 0;
                        if (fargs.len <= db_idx or fargs[db_idx].type.? != *Root.Db) {
                            @compileError(@tagName(kind) ++ " route '" ++ fnname ++ "' must declare `*" ++ @tagName(kind) ++ ".Db` as its " ++
                                (if (has_context) "second parameter (after the call-context tuple)." else "first parameter."));
                        }

                        const di_start_idx = db_idx + 1;
                        const __CallContext = if (has_context) fargs[0].type.? else struct {};

                        const __Dependencies = blk: {
                            var deps: [fargs.len - di_start_idx]type = undefined;
                            for (fargs[di_start_idx..fargs.len], 0..) |a, i| {
                                deps[i] = a.type.?;
                            }
                            break :blk deps;
                        };

                        const H = struct {
                            pub fn make(comptime Base: type) type {
                                _ = Base;
                                return struct {
                                    pub const CallContext = __CallContext;
                                    pub const Dependencies = __Dependencies;
                                    /// The route fn's payload result (error union
                                    /// stripped). Returned by `call`; call sites
                                    /// with no receiver (the queued paths) discard it.
                                    pub const Result = klib.meta.Result(f);

                                    pub fn name(inj: *dep.DepCtx) ![]const u8 {
                                        const allocator = (try inj.require(TaggedAllocator)).allocator();
                                        return allocator.print("{s}: {s}", .{ @tagName(Root.kind), fnname });
                                    }

                                    pub fn call(inj: *dep.DepCtx, context: Root.CallCtx(CallContext)) anyerror!Result {
                                        var args: std.meta.ArgsTuple(@TypeOf(f)) = undefined;

                                        inline for (0..db_idx) |i| {
                                            args[i] = context.ctx;
                                        }
                                        args[db_idx] = context.db;

                                        inline for (di_start_idx..args.len) |i| {
                                            args[i] = try inj.require(@TypeOf(args[i]));
                                        }
                                        const maybe_result = @call(.auto, f, args);

                                        return switch (comptime @typeInfo(klib.meta.Return(f))) {
                                            .error_union => try maybe_result,
                                            else => maybe_result,
                                        };
                                    }
                                };
                            }
                        };

                        const RB = RouteBase(H.make, fnname, .{ .raw = fnname });

                        return self.extend(RB);
                    }
                }
            };
        }

        /// Console safety valve: an arbitrary SELECT stops rendering after this many
        /// rows so a `SELECT * FROM huge` can't balloon the introspection response.
        pub const max_console_rows = 500;

        /// One executed statement's rendered result — every cell stringified so the
        /// introspection console can render it with no type information.
        pub const QueryResult = struct {
            columns: []const []const u8 = &.{},
            /// rows[i][j] is the stringified value of column j in row i.
            rows: []const []const []const u8 = &.{},
            /// Affected-row count, set when the statement returned no columns (DML).
            affected: ?i64 = null,
            /// True when `max_console_rows` cut the result short.
            truncated: bool = false,
            /// The database's error message when preparation or stepping failed.
            err: ?[]const u8 = null,
        };

        /// A named-query invocation's rendered outcome.
        pub const RunResult = struct {
            /// JSON of the route's result; empty for void routes.
            output: []const u8 = "",
            err: ?[]const u8 = null,
        };

        /// Type-erased handle to a database driver's live connection and routes.
        ///
        /// The real `Yield(ET, EV).Scheduler` is parameterized by the app's event
        /// union — types only known once the driver set is assembled — so framework
        /// packages (the introspection UI) depend on this fixed vtable instead, the
        /// cron `SchedulerShim` model. All surface types are file-scope.
        pub const DbShim = struct {
            _queryFn: *const fn (*anyopaque, []const u8, std.mem.Allocator) anyerror!QueryResult,
            _runNamedFn: *const fn (*anyopaque, []const u8, []const []const u8, *dep.DepCtx, std.mem.Allocator) anyerror!RunResult,
            _ctx: *anyopaque,

            /// Runs one arbitrary SQL statement; see the backend's `rawQuery` for the contract.
            pub fn query(self: @This(), sql: []const u8, arena: std.mem.Allocator) !QueryResult {
                return self._queryFn(self._ctx, sql, arena);
            }

            /// Runs the named route synchronously with one string per call-context
            /// element, each converted to the element's type. The route's DI deps
            /// resolve from the CALLER's injector — a dep the caller's mount cannot
            /// see fails resolution and surfaces as an error return.
            pub fn runNamed(
                self: @This(),
                route: []const u8,
                args: []const []const u8,
                inj: *dep.DepCtx,
                arena: std.mem.Allocator,
            ) !RunResult {
                return self._runNamedFn(self._ctx, route, args, inj, arena);
            }
        };

        /// Converts one string element to a call-context element type. Primitives get
        /// friendly bare forms (`42`, `true`, an unquoted string / enum tag); any
        /// other type is parsed as JSON text — the same shape a REST caller embeds
        /// inline in the args array. Failures report at runtime rather than
        /// compile-erroring the bridge.
        pub fn convertArg(comptime T: type, s: []const u8, arena: std.mem.Allocator) !T {
            return switch (@typeInfo(T)) {
                .int => std.fmt.parseInt(T, std.mem.trim(u8, s, " \t"), 10) catch error.InvalidArgument,
                .float => std.fmt.parseFloat(T, std.mem.trim(u8, s, " \t")) catch error.InvalidArgument,
                .bool => blk: {
                    const t = std.mem.trim(u8, s, " \t");
                    if (std.ascii.eqlIgnoreCase(t, "true") or std.mem.eql(u8, t, "1")) break :blk true;
                    if (std.ascii.eqlIgnoreCase(t, "false") or std.mem.eql(u8, t, "0")) break :blk false;
                    break :blk error.InvalidArgument;
                },
                .@"enum" => std.meta.stringToEnum(T, std.mem.trim(u8, s, " \t")) orelse error.InvalidArgument,
                // An empty field means null; anything present converts as the child.
                .optional => |o| if (s.len == 0) null else try convertArg(o.child, s, arena),
                .pointer => |p| if (comptime p.size == .slice and p.child == u8 and p.sentinel_ptr == null)
                    try arena.dupe(u8, s)
                else
                    jsonArg(T, s, arena),
                else => jsonArg(T, s, arena),
            };
        }

        /// Non-primitive elements (structs, arrays, unions, non-u8 slices) arrive as
        /// JSON text.
        fn jsonArg(comptime T: type, s: []const u8, arena: std.mem.Allocator) !T {
            return std.json.parseFromSliceLeaky(T, arena, s, .{ .allocate = .alloc_always }) catch error.InvalidArgument;
        }

        /// Adapts a concrete `Scheduler` to the type-erased `DbShim` vtable.
        /// Route names map to `RouteKeys` at runtime via `stringToEnum`, then to a
        /// comptime tag via `inline else` — `callImmediate` needs one so the result
        /// type flows through.
        pub fn DbBridge(comptime RealScheduler: type) type {
            // Extract the driver's nested per-app types from method signatures.
            const CallContext = metac.params(@TypeOf(RealScheduler.call))[1].type.?;
            const RouteKeys = std.meta.Tag(CallContext);

            return struct {
                real: RealScheduler,

                fn queryImpl(ctx: *anyopaque, sql: []const u8, arena: std.mem.Allocator) anyerror!QueryResult {
                    const self: *@This() = @ptrCast(@alignCast(ctx));
                    var lease = self.real.parent.conn.lease() catch |e| {
                        return .{ .err = try arena.print("no connection: {s}", .{@errorName(e)}) };
                    };
                    defer lease.release();
                    return B.rawQuery(QueryResult, max_console_rows, lease.db(), sql, arena);
                }

                fn runNamedImpl(
                    ctx: *anyopaque,
                    route: []const u8,
                    args: []const []const u8,
                    inj: *dep.DepCtx,
                    arena: std.mem.Allocator,
                ) anyerror!RunResult {
                    const self: *@This() = @ptrCast(@alignCast(ctx));
                    const tag = std.meta.stringToEnum(RouteKeys, route) orelse return error.UnknownRoute;
                    switch (tag) {
                        inline else => |ctag| {
                            const Args = @FieldType(CallContext, @tagName(ctag));
                            const arg_fields = metac.fields(Args);
                            if (args.len != arg_fields.len) {
                                return .{ .err = try arena.print(
                                    "expected {d} argument(s), got {d}",
                                    .{ arg_fields.len, args.len },
                                ) };
                            }
                            var call_args: Args = undefined;
                            inline for (arg_fields, 0..) |f, i| {
                                call_args[i] = convertArg(f.type, args[i], arena) catch |e| {
                                    return .{ .err = try arena.print(
                                        "argument {d} ({s}): {s}",
                                        .{ i, @typeName(f.type), @errorName(e) },
                                    ) };
                                };
                            }
                            const res = self.real.callImmediate(ctag, call_args, inj) catch |e| {
                                return .{ .err = try arena.print("route failed: {s}", .{@errorName(e)}) };
                            };
                            if (comptime @TypeOf(res) == void) {
                                return .{};
                            } else {
                                return .{ .output = try arena.print(
                                    "{f}",
                                    .{std.json.fmt(res, .{ .whitespace = .indent_2 })},
                                ) };
                            }
                        },
                    }
                }

                pub fn toShim(self: *@This()) DbShim {
                    return .{
                        ._queryFn = &queryImpl,
                        ._runNamedFn = &runNamedImpl,
                        ._ctx = @ptrCast(self),
                    };
                }
            };
        }

        /// DI factory wrapper that lazily builds a `DbBridge` on first request.
        /// `shimDbFac` depends on the concrete `RealScheduler`, which the DI system
        /// resolves from the `SchedulerCtx` the Server registers in `bind()`.
        pub fn BridgeShimCtx(comptime RealScheduler: type) type {
            const BridgeType = DbBridge(RealScheduler);
            return struct {
                bridge: ?BridgeType = null,

                pub fn shimDbFac(self: *@This(), real_sched: RealScheduler) DbShim {
                    if (self.bridge == null) {
                        self.bridge = .{ .real = real_sched };
                    }
                    return self.bridge.?.toShim();
                }
            };
        }

        /// Dephub extension registering the type-erased DB shim under `.all`
        /// (visible to every mount, including the private introspection UI).
        /// Wire with `.with(.<driver key>, <driver module>.defaultFor(<registry>), allocator)`.
        pub fn defaultFor(comptime drv: server.DriverRegistry) type {
            return struct {
                pub fn apply(
                    dephub: anytype,
                    comptime category: anytype,
                    allocator: TaggedAllocator,
                    comptime DriverConfig: type,
                ) Return(category, DriverConfig, @TypeOf(dephub)) {
                    _ = allocator;
                    const drk: drv.DriverKeys() = category;
                    const Shim = BridgeShimCtx(drv.Schedulers()[@backingInt(drk)]);
                    const H = struct {
                        var shim = Shim{};
                    };
                    return dephub.static(.all, &H.shim);
                }

                pub fn Return(comptime category: anytype, comptime DriverConfig: type, comptime DH: type) type {
                    _ = DriverConfig;
                    const drk: drv.DriverKeys() = category;
                    const Shim = BridgeShimCtx(drv.Schedulers()[@backingInt(drk)]);
                    return DH.Static(.all, *Shim);
                }
            };
        }
    };
}
