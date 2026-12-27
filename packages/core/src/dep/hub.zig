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
const metac = @import("../utils/meta_compat.zig");
const klib = @import("klib");
const meta = @import("../utils/meta.zig");
const DriverRegistry = @import("../driver.zig").Drivers;
const ctx_mod = @import("ctx.zig");
const reservered_declarations_map = @import("analyser.zig").reserved_declarations_map;
const DepCtx = ctx_mod.DepCtx;
const StaticBinder = ctx_mod.StaticBinder;
const TaggedAllocator = @import("../mem/mem.zig").TaggedAllocator;

pub fn DepHub(comptime DM: type, comptime Statics: anytype, comptime Config: type) type {
    return struct {
        pub const DependencyMap = DM;
        pub const StaticMap = Statics;

        /// Graph can only contain this many items anyway.
        pub const max_statics = 255;

        /// The process I/O instance; `.with(...)` extensions that build
        /// providers needing one read it off the builder.
        io: std.Io,
        statics: std.ArrayList(StaticBinder),

        /// Explicit opt-ins from registered static owners. Does not call DI
        /// factories or construct unused components.
        pub fn bindMetricSources(self: *const @This(), allocator: std.mem.Allocator) ![]const @import("../metric_sources.zig").Source {
            const Source = @import("../metric_sources.zig").Source;
            var sources: std.ArrayList(Source) = .empty;
            errdefer sources.deinit(allocator);
            inline for (Statics, 0..) |registration, i| {
                const Owner = meta.Bare(registration.@"1");
                if (comptime @typeInfo(Owner) == .@"struct" and @hasDecl(Owner, "metric_source")) {
                    const instance = self.statics.items[i];
                    var source: Source = Owner.metric_source.bind(@ptrCast(@alignCast(instance.ptr)));
                    source.scope = instance.tag;
                    const duplicate = for (sources.items) |existing| {
                        if (existing.owner == source.owner and existing.read == source.read) break true;
                        if (!std.mem.eql(u8, existing.scope, source.scope)) continue;
                        if (source.identity) |identity| if (existing.identity) |other| {
                            if (identity.eql(other)) return error.DuplicateComponentMetricIdentity;
                        };
                    } else false;
                    if (!duplicate) try sources.append(allocator, source);
                }
            }
            return sources.toOwnedSlice(allocator);
        }

        fn fac(comptime T: type, fun: anytype) *const fn (*DepCtx, ?*anyopaque) anyerror!*anyopaque {
            const H = struct {
                pub fn get(ctx: *DepCtx, receiver: ?*anyopaque) anyerror!*anyopaque {
                    var args: std.meta.ArgsTuple(@TypeOf(fun)) = undefined;
                    inline for (args, 0..) |t, i| {
                        args[i] = ctx.require(@TypeOf(t)) catch |e| {
                            if (e == error.DependencyNotFound) {
                                std.log.err("While resolving factory for '{s}'", .{@typeName(T)});
                            }

                            return e;
                        };
                    }

                    if (comptime !klib.meta.isValuePointer(T)) {
                        std.debug.assert(receiver != null);
                        const tr: *T = @ptrCast(@alignCast(receiver.?));
                        tr.* = if (comptime klib.meta.canBeError(fun)) try @call(.auto, fun, args) else @call(.auto, fun, args);
                        return receiver.?;
                    } else {
                        return @ptrCast(@alignCast(@constCast(if (comptime klib.meta.canBeError(fun)) try @call(.auto, fun, args) else @call(.auto, fun, args))));
                    }
                }
            };

            return H.get;
        }

        pub fn compile(self: *@This(), comptime category: anytype, comptime lifetime: DM.Lifetime, allocator: std.mem.Allocator) !DepCtx {
            var nextCtx: u8 = 0;
            var ctx = DepCtx{
                .cache = .{},
                .value = &.{},
                .static = self.statics.items,
            };
            inline for (DependencyMap.Categories, 0..) |C, idx| {
                _ = idx;
                if (comptime !std.mem.eql(u8, @tagName(C.Tag), @tagName(category)) or @backingInt(C.Lifetime) > @backingInt(lifetime)) continue;

                if (C.Lifetime != .static) {
                    inline for (C.ContextStack) |Ctx| {
                        defer nextCtx += 1;

                        try ctx.cache.put(
                            allocator,
                            klib.meta.typeId(*Ctx),
                            .{
                                .ctx = nextCtx,
                            },
                        );
                        inline for (metac.fields(Ctx)) |f| {
                            const ti = @typeInfo(f.type);
                            switch (ti) {
                                .optional => {},
                                else => {
                                    try ctx.cache.put(
                                        allocator,
                                        klib.meta.typeId(f.type),
                                        .{
                                            .resolver = .{
                                                .ctx = nextCtx,
                                                .offset = @offsetOf(Ctx, f.name),
                                                .isPtr = klib.meta.isValuePointer(f.type),
                                            },
                                        },
                                    );
                                    if (!klib.meta.isValuePointer(f.type)) {
                                        try ctx.cache.put(
                                            allocator,
                                            klib.meta.typeId(*f.type),
                                            .{
                                                .resolver = .{
                                                    .ctx = nextCtx,
                                                    .offset = @offsetOf(Ctx, f.name),
                                                },
                                            },
                                        );
                                        try ctx.cache.put(
                                            allocator,
                                            klib.meta.typeId(*const f.type),
                                            .{
                                                .resolver = .{
                                                    .ctx = nextCtx,
                                                    .offset = @offsetOf(Ctx, f.name),
                                                },
                                            },
                                        );
                                    }
                                },
                            }
                        }

                        inline for (@typeInfo(Ctx).@"struct".decl_names) |f| {
                            if (comptime reservered_declarations_map.get(f) != null) continue;
                            const fun = @field(Ctx, f);
                            const funti = @typeInfo(@TypeOf(fun));

                            if (comptime funti == .@"fn") {
                                const RT = klib.meta.Result(fun);
                                if (comptime RT == void) continue;
                                try ctx.cache.put(
                                    allocator,
                                    klib.meta.typeId(RT),
                                    .{
                                        .factory = .{
                                            .ctx = nextCtx,
                                            .fac = fac(RT, fun),
                                        },
                                    },
                                );
                            }
                        }
                    }
                } else {
                    comptime var i: usize = 0;
                    inline for (C.ContextStack) |Ctx| {
                        if (comptime i >= Statics.len) break;
                        inline for (i..Statics.len) |j| {
                            const s = Statics[j];
                            if (comptime std.mem.eql(u8, @tagName(s.@"0"), "all")) break;
                            if (comptime std.mem.eql(u8, @tagName(s.@"0"), @tagName(C.Tag))) break;
                            i += 1;
                        }
                        i += 1;
                        // std.log.info("Found {s} at {d}.", .{ @typeName(Ctx), i });

                        try ctx.cache.put(
                            allocator,
                            klib.meta.typeId(*Ctx),
                            .{
                                .static_ctx = i - 1,
                            },
                        );

                        inline for (metac.fields(Ctx)) |f| {
                            const ti = @typeInfo(f.type);
                            switch (ti) {
                                .optional => {},
                                else => {
                                    try ctx.cache.put(
                                        allocator,
                                        klib.meta.typeId(f.type),
                                        .{
                                            .static = .{
                                                .ctx = i - 1,
                                                .offset = @offsetOf(Ctx, f.name),
                                                .isPtr = klib.meta.isValuePointer(f.type),
                                            },
                                        },
                                    );

                                    if (!klib.meta.isValuePointer(f.type)) {
                                        try ctx.cache.put(
                                            allocator,
                                            klib.meta.typeId(*f.type),
                                            .{
                                                .static = .{
                                                    .ctx = i - 1,
                                                    .offset = @offsetOf(Ctx, f.name),
                                                },
                                            },
                                        );
                                        try ctx.cache.put(
                                            allocator,
                                            klib.meta.typeId(*const f.type),
                                            .{
                                                .static = .{
                                                    .ctx = i - 1,
                                                    .offset = @offsetOf(Ctx, f.name),
                                                },
                                            },
                                        );
                                    }
                                },
                            }
                        }

                        inline for (@typeInfo(Ctx).@"struct".decl_names) |f| {
                            if (comptime reservered_declarations_map.get(f) != null) continue;
                            const fun = @field(Ctx, f);
                            const funti = @typeInfo(@TypeOf(fun));
                            if (comptime funti == .@"fn") {
                                const RT = klib.meta.Result(fun);
                                if (comptime RT == void) continue;
                                try ctx.cache.put(
                                    allocator,
                                    klib.meta.typeId(RT),
                                    .{
                                        .static_factory = .{
                                            .ctx = i - 1,
                                            .fac = fac(RT, fun),
                                        },
                                    },
                                );
                            }
                        }
                    }
                }
            }
            return ctx;
        }

        pub fn swap(comptime DMap: anytype) type {
            return DepHub(DMap, Statics, Config);
        }

        pub fn become(self: @This(), comptime Other: type) Other {
            return .{
                .io = self.io,
                .statics = self.statics,
            };
        }

        pub fn deinit(self: *@This(), tagged: TaggedAllocator) void {
            const allocator = tagged.allocator();
            // Work here is Categories × ContextStack × Statics; the default
            // quota starts failing around a dozen registered statics.
            @setEvalBranchQuota(DM.Categories.len * (Statics.len + 1) * 500 + 10_000);
            inline for (DM.Categories) |C| {
                if (comptime Statics.len == 0) break;
                if (comptime C.Lifetime == .static) out: {
                    var cont = self.compile(C.Tag, C.Lifetime, allocator) catch break :out;
                    self.prepare(&cont, C.Tag, C.Lifetime, allocator) catch break :out;
                    defer reset(&cont, C.Tag, C.Lifetime, allocator);
                    self.actualize(C.Tag, C.Lifetime, &cont) catch break :out;
                    defer deactualize(&cont, C.Tag, C.Lifetime);

                    const Rd = comptime meta.reverse(C.ContextStack);
                    inline for (Rd) |Ctx| {
                        comptime var i: usize = 0;
                        if (comptime i > Statics.len - 1) break;
                        inline for (0..Statics.len) |rj| {
                            const j = Statics.len - rj - 1;
                            const s = Statics[j];
                            //@compileLog(Ctx, "at", j, meta.Bare(s.@"1"), s.@"0", C.Tag);
                            if (comptime std.mem.eql(u8, @tagName(s.@"0"), @tagName(C.Tag))) {
                                if (comptime meta.Bare(s.@"1") == Ctx) {
                                    break;
                                }
                            }
                            i += 1;
                        }
                        if (comptime i > Statics.len - 1) {
                            continue;
                        }
                        const ri = Statics.len - i - 1;
                        // A failed startup may have registered only a prefix of the
                        // declared statics; skip the ones that never got registered.
                        const registered = ri < self.statics.items.len;
                        if (registered and comptime @hasDecl(Ctx, "deconstruct")) blk: {
                            const ctx: *Ctx = @ptrCast(@alignCast(self.statics.items[ri].ptr));
                            const fun = @field(Ctx, "deconstruct");
                            if (@typeInfo(@TypeOf(fun)) != .@"fn") break :blk;
                            var args: std.meta.ArgsTuple(@TypeOf(fun)) = undefined;
                            const fields = metac.fields(std.meta.ArgsTuple(@TypeOf(fun)));
                            const n_deps = comptime fields.len;
                            if (n_deps < 1) {
                                @compileError("Deconstruct must accept self. Why else would you need it?");
                            }
                            args[0] = ctx;
                            inline for (1..n_deps) |j| {
                                args[j] = cont.require(@TypeOf(args[j])) catch @panic("Bad require");
                            }

                            @call(.auto, fun, args);
                        }
                    }
                }
            }

            self.statics.deinit(allocator);
        }

        fn next(
            self: @This(),
            comptime drivers: DriverRegistry,
            allocator: TaggedAllocator,
            comptime i: comptime_int,
        ) Extended(@This(), drivers, i) {
            if (i >= drivers.drivers.len) {
                return self;
            } else {
                const D = drivers.drivers[i];
                if (comptime @hasDecl(D, "DependencyContext")) {
                    return D.DependencyContext.apply(self, .all, allocator, Config).next(
                        drivers,
                        allocator,
                        i + 1,
                    );
                } else {
                    return self.next(drivers, allocator, i + 1);
                }
            }
        }

        fn Extended(comptime DH: type, comptime drivers: DriverRegistry, comptime i: comptime_int) type {
            if (i >= drivers.drivers.len) {
                return DH;
            } else {
                const D = drivers.drivers[i];

                if (comptime @hasDecl(D, "DependencyContext")) {
                    return Extended(
                        D.DependencyContext.Return(.all, Config, DH),
                        drivers,
                        i + 1,
                    );
                } else {
                    return Extended(DH, drivers, i + 1);
                }
            }
        }

        pub fn newBlank(io: std.Io, comptime drivers: DriverRegistry, alloc: TaggedAllocator) Drivers(drivers) {
            var dh: Drivers(drivers) = .{ .io = io, .statics = .empty };
            // FIXME: This needs to ensure that the entire dep list can fit.
            // Context: Right now is set to 16 because it blows up the entire allocator in the server.zig loop.
            dh.statics.ensureTotalCapacity(alloc.allocator(), 16) catch unreachable;
            return dh;
        }

        pub fn new(
            io: std.Io,
            comptime drivers: DriverRegistry,
            alloc: TaggedAllocator,
        ) Extended(Drivers(drivers), drivers, 0) {
            var dh: Drivers(drivers) = .{ .io = io, .statics = .empty };
            dh.statics.ensureTotalCapacity(alloc.allocator(), max_statics) catch unreachable;
            return dh.next(drivers, alloc, 0);
        }

        pub fn verify() void {
            _ = DM.makeGraph();
        }

        pub fn static(
            self: @This(),
            comptime category: anytype,
            ctx: anytype,
        ) Static(category, @TypeOf(ctx)) {
            // std.log.info("Registering static (new) {s}: {s} {x}", .{ @typeName(@TypeOf(ctx)), @tagName(category), @intFromPtr(ctx) });
            var s = self.statics;
            std.debug.assert(s.items.len < max_statics);
            s.appendAssumeCapacity(.{
                .ptr = @ptrCast(@alignCast(ctx)),
                .tag = @tagName(category),
            });

            return .{ .io = self.io, .statics = s };
        }

        pub fn staticAssumeRegistered(
            self: *@This(),
            comptime category: anytype,
            ctx: anytype,
        ) void {
            // std.log.info("Registering static {s}: {s} {x}", .{ @typeName(@TypeOf(ctx)), @tagName(category), @intFromPtr(ctx) });
            std.debug.assert(self.statics.items.len < max_statics);
            self.statics.appendAssumeCapacity(.{
                .ptr = @ptrCast(@alignCast(ctx)),
                .tag = @tagName(category),
            });
        }

        pub fn deactualize(
            ctx: *DepCtx,
            comptime category: anytype,
            comptime lifetime: DM.Lifetime,
        ) void {
            var handles: u64 = 0;
            inline for (DM.Categories) |C| {
                if (comptime std.mem.eql(u8, @tagName(C.Tag), "all")) continue;
                if (comptime std.mem.eql(u8, @tagName(C.Tag), @tagName(category)) and @backingInt(C.Lifetime) <= @backingInt(lifetime)) {
                    if (comptime C.Lifetime != .static) {
                        const Rd = comptime meta.reverse(C.ContextStack);
                        inline for (Rd) |Ctx| {
                            const i = Rd.len - handles - 1;
                            const c: *Ctx = @ptrCast(@alignCast(ctx.value[i]));
                            if (comptime @hasDecl(Ctx, "deconstruct")) blk: {
                                //FIXME: This needs to happen in inverse order! UB!
                                const fun = @field(Ctx, "deconstruct");
                                if (@typeInfo(@TypeOf(fun)) != .@"fn") break :blk;
                                var args: std.meta.ArgsTuple(@TypeOf(fun)) = undefined;
                                const fields = metac.fields(std.meta.ArgsTuple(@TypeOf(fun)));
                                const n_deps = comptime fields.len;
                                if (n_deps < 1) {
                                    @compileError("Deconstruct must accept self. Why else would you need it?");
                                }
                                args[0] = c;
                                inline for (1..n_deps) |j| {
                                    args[j] = ctx.require(@TypeOf(args[j])) catch unreachable;
                                }

                                @call(.auto, fun, args);
                            }
                            handles += 1;
                        }
                    } else {}
                }
            }
        }

        pub fn reset(
            ctx: *DepCtx,
            comptime category: anytype,
            comptime lifetime: DM.Lifetime,
            allocator: std.mem.Allocator,
        ) void {
            ctx.cache.deinit(allocator);
            var i: u64 = 0;
            inline for (DM.Categories) |C| {
                if (comptime std.mem.eql(u8, @tagName(C.Tag), "all")) continue;
                if (comptime std.mem.eql(u8, @tagName(C.Tag), @tagName(category)) and @backingInt(C.Lifetime) <= @backingInt(lifetime)) {
                    if (comptime C.Lifetime != .static) {
                        inline for (C.ContextStack) |Ctx| {
                            defer i += 1;
                            allocator.destroy(@as(*Ctx, @ptrCast(@alignCast(ctx.value[i]))));
                        }
                    } else {}
                }
            }
            allocator.free(ctx.value);
        }

        /// Expand the current container with an extension.
        pub fn with(
            self: @This(),
            comptime category: anytype,
            comptime extension: type,
            allocator: TaggedAllocator,
        ) extension.Return(category, Config, @This()) {
            return extension.apply(self, category, allocator, Config);
        }

        pub fn prepare(
            _: @This(),
            to_ctx: *DepCtx,
            comptime category: anytype,
            comptime lifetime: DM.Lifetime,
            allocator: std.mem.Allocator,
        ) !void {
            var handles: std.ArrayList(*anyopaque) = .empty;
            // A mid-stack create failure must destroy the contexts already
            // created here: the caller's ctx.value is still empty at that
            // point, so reset() cannot reach them.
            errdefer {
                var created: usize = 0;
                inline for (DM.Categories) |C| {
                    if (comptime std.mem.eql(u8, @tagName(C.Tag), "all")) continue;
                    if (comptime std.mem.eql(u8, @tagName(C.Tag), @tagName(category)) and @backingInt(C.Lifetime) <= @backingInt(lifetime)) {
                        if (comptime C.Lifetime != .static) {
                            inline for (C.ContextStack) |Ctx| {
                                if (created < handles.items.len) {
                                    allocator.destroy(@as(*Ctx, @ptrCast(@alignCast(handles.items[created]))));
                                    created += 1;
                                }
                            }
                        }
                    }
                }
                handles.deinit(allocator);
            }
            try handles.ensureUnusedCapacity(allocator, 1);
            inline for (DM.Categories) |C| {
                if (comptime std.mem.eql(u8, @tagName(C.Tag), "all")) continue;
                if (comptime std.mem.eql(u8, @tagName(C.Tag), @tagName(category)) and @backingInt(C.Lifetime) <= @backingInt(lifetime)) {
                    if (comptime C.Lifetime != .static) {
                        try handles.ensureUnusedCapacity(allocator, C.ContextStack.len);
                        inline for (C.ContextStack) |Ctx| {
                            const ctx = try allocator.create(Ctx);
                            handles.appendAssumeCapacity(@ptrCast(@alignCast(ctx)));
                            // std.log.info("={d}=> {s} {x}", .{ handles.items.len - 1, @typeName(Ctx), @intFromPtr(ctx) });
                        }
                    } else {}
                }
            }

            to_ctx.value = try handles.toOwnedSlice(allocator);
        }

        pub fn actualize(
            _: @This(),
            comptime category: anytype,
            comptime lifetime: DM.Lifetime,
            ctx: *DepCtx,
        ) !void {
            var nextCtx: u8 = 0;
            // A mid-stack construct failure must deconstruct the contexts
            // already constructed here — in reverse — so resources (e.g. a
            // leased client) don't leak into the caller's retry loop.
            errdefer {
                const Stack = comptime blk: {
                    var s: []const type = &.{};
                    for (DM.Categories) |C| {
                        if (std.mem.eql(u8, @tagName(C.Tag), "all")) continue;
                        if (std.mem.eql(u8, @tagName(C.Tag), @tagName(category)) and @backingInt(C.Lifetime) <= @backingInt(lifetime) and C.Lifetime != .static) {
                            s = s ++ C.ContextStack;
                        }
                    }
                    break :blk s;
                };
                inline for (0..Stack.len) |ri| {
                    const i = Stack.len - ri - 1;
                    const Ctx = Stack[i];
                    if (i < nextCtx) {
                        const c: *Ctx = @ptrCast(@alignCast(ctx.value[i]));
                        if (comptime @hasDecl(Ctx, "deconstruct")) blk: {
                            const fun = @field(Ctx, "deconstruct");
                            if (@typeInfo(@TypeOf(fun)) != .@"fn") break :blk;
                            var args: std.meta.ArgsTuple(@TypeOf(fun)) = undefined;
                            const n_deps = comptime metac.fields(std.meta.ArgsTuple(@TypeOf(fun))).len;
                            args[0] = c;
                            inline for (1..n_deps) |j| {
                                args[j] = ctx.require(@TypeOf(args[j])) catch unreachable;
                            }
                            @call(.auto, fun, args);
                        }
                    }
                }
            }
            inline for (DM.Categories) |C| {
                if (comptime std.mem.eql(u8, @tagName(C.Tag), "all")) continue;
                if (comptime std.mem.eql(u8, @tagName(C.Tag), @tagName(category)) and @backingInt(C.Lifetime) <= @backingInt(lifetime)) {
                    if (comptime C.Lifetime != .static) {
                        inline for (C.ContextStack) |Ctx| {
                            const v: *Ctx = @ptrCast(@alignCast(ctx.value[nextCtx]));
                            v.* = std.mem.zeroInit(Ctx, .{});
                            if (comptime @hasDecl(Ctx, "construct")) blk: {
                                const fun = @field(Ctx, "construct");
                                if (@typeInfo(@TypeOf(fun)) != .@"fn") break :blk;
                                var args: std.meta.ArgsTuple(@TypeOf(fun)) = undefined;
                                const fields = metac.fields(std.meta.ArgsTuple(@TypeOf(fun)));
                                const n_deps = comptime fields.len;
                                if (n_deps < 1) {
                                    @compileError("Construct must accept self. Why else would you need it?");
                                }
                                args[0] = v;
                                inline for (1..n_deps) |i| {
                                    args[i] = try ctx.require(@TypeOf(args[i]));
                                }

                                switch (comptime @typeInfo(klib.meta.Return(fun))) {
                                    .error_union => try @call(.auto, fun, args),
                                    else => @call(.auto, fun, args),
                                }
                            }
                            nextCtx += 1;
                        }
                    }
                }
            }
        }

        pub fn scoped(self: @This(), comptime category: anytype, comptime T: type) Scoped(category, T) {
            return .{ .io = self.io, .statics = self.statics };
        }

        pub fn Scoped(comptime category: anytype, comptime T: type) type {
            return DepHub(DM.augment(category, .scoped, T), Statics, Config);
        }

        pub fn Static(comptime category: anytype, comptime T: type) type {
            const ti = @typeInfo(T);
            if (ti != .pointer) @compileError("Expected context to be a pointer.");
            return DepHub(
                DM.augment(category, .static, ti.pointer.child),
                Statics ++ .{.{ category, T }},
                Config,
            );
        }

        fn Drivers(comptime drivers: DriverRegistry) type {
            var N = DM;
            inline for (drivers.drivers) |D| {
                N = N.cat(D.key);
                // FIXME: This should provide context for who actually depends on this.
                N = N.requires(D.key, .scoped, D.Dependencies);
            }
            return DepHub(N, Statics, Config);
        }
    };
}

comptime {
    std.testing.refAllDecls(@This());
}
