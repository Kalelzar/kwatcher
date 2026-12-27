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
const dep = @import("kw-core").deps;

pub const SetBuilder = @import("set_builder.zig").SetBuilder;
pub const EvictionStrategy = @import("set_builder.zig").EvictionStrategy;
pub const Residency = @import("set_builder.zig").Residency;
pub const Expiration = @import("set_builder.zig").Expiration;
pub const HotCold = @import("hotcold.zig").HotCold;
pub const context = @import("context.zig");
pub const eviction = @import("eviction.zig");
pub const Tiered = @import("tiered_cache.zig").Cache;
pub const metrics = @import("metrics.zig");

pub fn Cache(comptime Data: type) type {
    return struct {
        config: HotCold(Data),
        inj: *dep.DepCtx,

        pub fn get(self: @This(), invariant: anytype) !Data {
            const ptr: *@TypeOf(invariant) = @constCast(&invariant);
            const arg: *anyopaque = @ptrCast(@alignCast(ptr));
            if (self.config.hot) |h| {
                @branchHint(.likely);
                return @call(.auto, h, .{ self.inj, arg });
            } else if (self.config.cold) |c| {
                @branchHint(.unlikely);
                return @call(.auto, c, .{ self.inj, arg });
            } else {
                @branchHint(.cold);
                return error.NullCacheCalled;
            }
        }

        pub fn push(self: @This(), data: Data, invariant: anytype) !?Data {
            const arg: *anyopaque = @constCast(&invariant);
            if (self.config.push) |h| {
                @branchHint(.likely);
                return @call(.auto, h, .{ self.inj, data, arg });
            } else {
                @branchHint(.cold);
                return error.ReadOnly;
            }
        }
    };
}

fn measuredGet(ctx: anytype, key: u64, io: std.Io) @TypeOf(ctx.get(key)) {
    if (!metrics.enabled or !@hasDecl(@TypeOf(ctx.*), "cacheMetrics")) return ctx.get(key);
    const start = std.Io.Clock.awake.now(io);
    var hit: ?bool = null;
    defer {
        const elapsed = start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
        ctx.cacheMetrics().observe(hit, @intCast(std.math.clamp(elapsed, 0, std.math.maxInt(u64))));
    }
    const result = try ctx.get(key);
    hit = result != null;
    return result;
}

fn hashingStrategy(comptime Invariant: []const type, comptime off: usize, in: @Tuple(Invariant)) u64 {
    if (comptime off == 0) {
        const actual = comptime blk: {
            var actual: u64 = 0;
            for (0..Invariant.len) |i| {
                actual += @bitSizeOf(Invariant[i]);
            }
            break :blk actual;
        };

        const is_oversized = comptime actual > 64;
        const is_a_simple_type = comptime blk: {
            for (0..Invariant.len) |i| {
                const ti = @typeInfo(Invariant[i]);
                switch (ti) {
                    .@"struct" => |s| {
                        switch (s.layout) {
                            .@"packed" => {},
                            else => break :blk false,
                        }
                    },
                    // Trivially convertable to an integral value
                    .@"enum", .int, .bool, .float => {},
                    .@"anyframe",
                    .@"fn",
                    .@"opaque",
                    .@"union", // FIXME: This might be convertable if all of the fields are simple?
                    .comptime_float,
                    .comptime_int,
                    .error_set,
                    .error_union,
                    .enum_literal,
                    .frame,
                    .noreturn,
                    .void,
                    .undefined,
                    .null,
                    .type,
                    .vector,
                    .optional,
                    .array, // FIXME: Technically we can do this so long as the array type is simple as well but this can be an optimization for later
                    .pointer, // FIXME: See above. Here however we can also choose to interpret the pointer as it's address since that is already easily convertable to a u64/u32. Is that what we *want* though?
                    .spirv,
                    => break :blk false,
                }
            }
            break :blk true;
        };

        if (comptime is_oversized or !is_a_simple_type) {
            // We can't fast path this invariant so we fallback to a proper hash. Sadge.
            var hasher = std.hash.Wyhash.init(0);
            std.hash.autoHashStrat(&hasher, in.*, .DeepRecursive);
            return hasher.final();
        }
    }

    if (comptime Invariant[off] == u64 or (Invariant[off] == usize and @bitSizeOf(usize) == 64)) {
        return in[off];
    } else if (comptime Invariant[off] == u32 or (Invariant[off] == usize and @bitSizeOf(usize) == 32)) {
        if (comptime Invariant.len - off == 1) {
            return @intCast(in[off]);
        } else {
            // Store the current u32 in the higher 4 bytes and we can try to fit the rest of the invariant in the remaining 4.
            // We know that we CAN fit what remains here
            const low = @as(u64, @intCast(in[off]));
            const high = hashingStrategy(Invariant, off + 1, in) << 32;
            return high | low;
        }
    } else if (comptime Invariant[off] == u16) {
        if (comptime Invariant.len - off == 1) {
            return @intCast(in[off]);
        } else {
            // Store the current u16 in the higher 2 bytes and we can try to fit the rest of the invariant in the remaining 6.
            // We know that we CAN fit what remains here.
            const low = @as(u64, @intCast(in[off]));
            const high = hashingStrategy(Invariant, off + 1, in) << 16;
            return high | low;
        }
    } else if (comptime Invariant[off] == u8) {
        if (comptime Invariant.len - off == 1) {
            return @intCast(in[off]);
        } else {
            // Store the current u8 in the highest byte and we can try to fit the rest of the invariant in the remaining 7.
            // We know that we CAN fit what remains here.
            const low = @as(u64, @intCast(in[off]));
            const high = hashingStrategy(Invariant, off + 1, in) << 8;
            return high | low;
        }
    } else if (comptime Invariant[off] == u1) {
        if (comptime Invariant.len - off == 1) {
            return @intCast(in[off]);
        } else {
            // Store the current u1 in the highest byte and we can try to fit the rest of the invariant in the remaining.
            // We know that we CAN fit what remains here.
            const low = @as(u64, @intCast(in[off]));
            const high = hashingStrategy(Invariant, off + 1, in) << 1;
            return high | low;
        }
    } else {
        @compileError("Type '" ++ @typeName(Invariant[off]) ++ "' is missing an invariant hash fast path.");
    }
}

pub fn autoCacheWithContexts(
    comptime Data: type,
    comptime Invariant: anytype,
    comptime Context: anytype,
) *const fn (*dep.DepCtx, *anyopaque) anyerror!Data {
    const InvList: []const type = if (comptime @TypeOf(Invariant) == []const type) Invariant else &Invariant;
    const H = struct {
        pub fn get(inj: *dep.DepCtx, invariant: *anyopaque) anyerror!Data {
            // Identical context types may be mounted under different owners.
            // Resolve the binding for this invocation, not the first one seen.
            const config = try inj.require(HotCold(Data));

            const hash: u64 = blk: {
                const in: *@Tuple(InvList) = @ptrCast(@alignCast(invariant));
                break :blk hashingStrategy(InvList, 0, in.*);
            };

            inline for (0..Context.len) |i| {
                var ctx = try inj.require(*Context[i]);

                const found = if (metrics.enabled and @hasDecl(Context[i], "cacheMetrics"))
                    try measuredGet(ctx, hash, try inj.require(std.Io))
                else
                    try ctx.get(hash);
                if (found) |r| {
                    inline for (0..i) |j| {
                        var other_context = try inj.require(*Context[j]);
                        switch (@typeInfo(Data)) {
                            inline .@"struct" => {
                                if (comptime @hasDecl(Data, "dupe")) {
                                    try other_context.put(hash, try Data.dupe(other_context.allocator, &r));
                                } else {
                                    try other_context.put(hash, r);
                                }
                            },
                            else => try other_context.put(hash, r),
                        }
                    }
                    return r;
                }
            }

            if (config.cold) |c| {
                const data = try @call(.auto, c, .{ inj, invariant });
                inline for (0..Context.len) |i| {
                    var ctx = try inj.require(*Context[i]);
                    try ctx.put(hash, data);
                }

                return data;
            } else {
                return error.CacheMiss;
            }
        }
    };

    return &H.get;
}

pub fn autoPushWithContexts(
    comptime Data: type,
    comptime Invariant: anytype,
    comptime Context: anytype,
) *const fn (*dep.DepCtx, Data, *anyopaque) anyerror!?Data {
    const InvList: []const type = if (comptime @TypeOf(Invariant) == []const type) Invariant else &Invariant;
    const H = struct {
        pub fn push(inj: *dep.DepCtx, data: Data, invariant: *anyopaque) anyerror!?Data {
            const hash: u64 = blk: {
                const in: *@Tuple(InvList) = @ptrCast(@alignCast(invariant));
                break :blk hashingStrategy(InvList, 0, in.*);
            };

            inline for (0..Context.len) |i| {
                var ctx = try inj.require(*Context[i]);
                try ctx.put(hash, data);
            }

            // NOTE: Reserved for future expansion.
            // `Put' may return any evicted members in a future implementation.
            return null;
        }
    };

    return &H.push;
}

comptime {
    metac.refAllDeclsRecursive(@This());
}

// Ref all decls — instantiate the generics refAllDeclsRecursive can't reach.
comptime {
    const Data = struct { v: u64 };

    _ = Cache(Data);
    _ = HotCold(Data);
    _ = autoCacheWithContexts(Data, .{u64}, .{});
    _ = autoPushWithContexts(Data, .{u64}, .{});

    // SetBuilder / context builder chain (mirrors real usage from the amqp driver).
    const Built = context.memory.Cache(Data, .{u64})
        .key(.refcache)
        .evict(.none)
        .residency(.{ .unlimited = {} })
        .expiration(.{ .unlimited = {} });
    _ = context.memory.Container(Built, "test:test:cache");
}

test "cache metrics distinguish hits, misses, overwrites and removals" {
    var store = context.memory.Context(u64).init(std.testing.io, std.testing.allocator, "metrics");
    defer store.deinit();
    try std.testing.expectEqual(null, try measuredGet(&store, 1, std.testing.io));
    try store.put(1, 10);
    try store.put(1, 20);
    try std.testing.expectEqual(20, (try measuredGet(&store, 1, std.testing.io)).?);
    if (@import("kw-core").route_metrics.enabled) {
        const values = store.cacheMetrics().snapshot();
        try std.testing.expectEqual(1, values.entries);
        try std.testing.expectEqual(1, values.hits);
        try std.testing.expectEqual(1, values.misses);
        try std.testing.expectEqual(2, values.lookup_duration.count);
    }
    try std.testing.expect(store.remove(1));
    try std.testing.expect(!store.remove(1));
    if (@import("kw-core").route_metrics.enabled) try std.testing.expectEqual(0, store.cacheMetrics().snapshot().entries);
}

test "file cache residency includes entries from a previous owner" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    var environ = std.process.Environ.Map.init(a);
    defer environ.deinit();
    try environ.put("XDG_CACHE_HOME", base);

    const File = context.file.Context(u64);
    const key: u64 = 0x1234fedcba987654;
    {
        var first = try File.init(io, &environ, a, "metrics");
        defer first.deinit();
        try first.put(key, 1);
        try first.put(key, 2);
        if (metrics.enabled) try std.testing.expectEqual(1, first.metricsSnapshot().entries);
    }
    var reopened = try File.init(io, &environ, a, "metrics");
    defer reopened.deinit();
    if (metrics.enabled) try std.testing.expectEqual(1, reopened.metricsSnapshot().entries);
    try std.testing.expectEqual(2, (try measuredGet(&reopened, key, io)).?);
    try std.testing.expect(reopened.remove(key));
    try std.testing.expectEqual(null, try measuredGet(&reopened, key, io));
    if (metrics.enabled) {
        const values = reopened.metricsSnapshot();
        try std.testing.expectEqual(0, values.entries);
        try std.testing.expectEqual(1, values.hits);
        try std.testing.expectEqual(1, values.misses);
        try std.testing.expectEqual(2, values.lookup_duration.count);
    }
}

test "file cache handles sharing a directory see the same residency" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    var environ = std.process.Environ.Map.init(a);
    defer environ.deinit();
    try environ.put("XDG_CACHE_HOME", base);

    const File = context.file.Context(u64);
    var first = try File.init(io, &environ, a, "shared");
    defer first.deinit();
    var second = try File.init(io, &environ, a, "shared");
    defer second.deinit();
    try first.put(1, 10);
    try second.put(1, 20);
    if (metrics.enabled) {
        try std.testing.expectEqual(1, first.metricsSnapshot().entries);
        try std.testing.expectEqual(1, second.metricsSnapshot().entries);
    }
    try std.testing.expect(second.remove(1));
    if (metrics.enabled) try std.testing.expectEqual(0, first.metricsSnapshot().entries);
}

test "static caches cannot declare the same metric identity" {
    if (!metrics.enabled) return;
    const core = @import("kw-core");
    const io = std.testing.io;
    const a = std.testing.allocator;
    const First = context.memory.Container(context.memory.Cache(u32, .{u64}).key(.identical), "cache:test");
    const Second = context.memory.Container(context.memory.Cache(u64, .{u64}).key(.identical), "cache:test");
    const registry = comptime core.DriverRegistry.new().client(.{ .name = "cache-metrics-test" });
    var persistent = core.mem.PersistentAllocator.init(io, a);
    defer persistent.deinit();
    const tagged = try persistent.suballocator("cache-test-di");
    var first: First = .{};
    var second: Second = .{};
    var hub = dep.DependencyContainer(struct {}).newBlank(io, registry, tagged).static(.all, &first).static(.all, &second);
    defer hub.deinit(tagged);
    if (hub.bindMetricSources(a)) |found| {
        a.free(found);
        return error.ExpectedDuplicateComponentMetricIdentity;
    } else |err| try std.testing.expectEqual(error.DuplicateComponentMetricIdentity, err);
}

test "unreadable file cache shards do not disable cache operations" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    var environ = std.process.Environ.Map.init(a);
    defer environ.deinit();
    try environ.put("XDG_CACHE_HOME", base);
    try tmp.dir.createDirPath(io, "metrics/ab");

    var overrides = io.vtable.*;
    overrides.dirOpenDir = struct {
        fn open(userdata: ?*anyopaque, dir: std.Io.Dir, name: []const u8, options: std.Io.Dir.OpenOptions) std.Io.Dir.OpenError!std.Io.Dir {
            if (options.iterate and std.mem.eql(u8, name, "ab")) return error.AccessDenied;
            return std.testing.io.vtable.dirOpenDir(userdata, dir, name, options);
        }
    }.open;
    const failure_io: std.Io = .{ .vtable = &overrides, .userdata = io.userdata };
    const File = context.file.Context(u64);
    var store = try File.init(failure_io, &environ, a, "metrics");
    defer store.deinit();
    try store.put(1, 12);
    try std.testing.expectEqual(12, (try measuredGet(&store, 1, io)).?);
    if (metrics.enabled) {
        const sample = store.metricsSnapshot();
        try std.testing.expectEqual(1, sample.hits);
        try std.testing.expectEqual(null, sample.entries);
    }
}

test "a memory LRU eviction updates resident size" {
    const io = std.testing.io;
    const Lru = context.memory.Resolver(u64, .lru, .{ .count = 2 }, .unlimited);
    var store = try Lru.init(io, std.testing.allocator, "metrics-lru");
    defer store.deinit();
    try store.put(1, 10);
    try store.put(2, 20);
    try store.put(3, 30);
    try std.testing.expectEqual(null, try measuredGet(&store, 1, io));
    try std.testing.expectEqual(20, (try measuredGet(&store, 2, io)).?);
    if (metrics.enabled) {
        const values = store.cacheMetrics().snapshot();
        try std.testing.expectEqual(2, values.entries);
        try std.testing.expectEqual(1, values.hits);
        try std.testing.expectEqual(1, values.misses);
    }
}

test "the same cache declaration records independently for distinct static owners" {
    const core = @import("kw-core");
    const a = std.testing.allocator;
    const io = std.testing.io;
    const built = comptime context.memory.Cache(u64, .{u64}).key(.owner_test).cold(struct {
        fn compute(key: u64) u64 {
            return key + 1;
        }
    }.compute);
    const Owner = context.memory.Container(built, "test:owner");
    const registry = comptime core.DriverRegistry.new().client(.{ .name = "cache-metrics-test" });
    var persistent = core.mem.PersistentAllocator.init(io, a);
    defer persistent.deinit();
    const tagged = try persistent.suballocator("cache-test-di");
    var defaults = struct { persistent: *core.mem.PersistentAllocator, io: std.Io }{ .persistent = &persistent, .io = io };
    var first: Owner = .{};
    var second: Owner = .{};
    var first_hub = dep.DependencyContainer(struct {}).newBlank(io, registry, tagged).static(.all, &defaults).static(.all, &first);
    var second_hub = dep.DependencyContainer(struct {}).newBlank(io, registry, tagged).static(.all, &defaults).static(.all, &second);
    defer first_hub.deinit(tagged);
    defer second_hub.deinit(tagged);

    var first_inj = try first_hub.compile(.internal, .static, a);
    var second_inj = try second_hub.compile(.internal, .static, a);
    defer @TypeOf(first_hub).reset(&first_inj, .internal, .static, a);
    defer @TypeOf(second_hub).reset(&second_inj, .internal, .static, a);
    // Both call the same generated `hot`/`push` functions.
    const first_cache = try first_inj.require(Cache(u64));
    const second_cache = try second_inj.require(Cache(u64));
    const key: @Tuple(&.{u64}) = .{1};
    try std.testing.expectEqual(null, try first_cache.push(10, key));
    try std.testing.expectEqual(10, try first_cache.get(key));
    try std.testing.expectEqual(2, try second_cache.get(key));

    if (metrics.enabled) {
        const first_sources = try first_hub.bindMetricSources(a);
        defer a.free(first_sources);
        const second_sources = try second_hub.bindMetricSources(a);
        defer a.free(second_sources);
        try std.testing.expectEqual(1, first_sources.len);
        try std.testing.expectEqual(1, second_sources.len);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const one = (try first_sources[0].read(first_sources[0].owner, arena.allocator())).?;
        const two = (try second_sources[0].read(second_sources[0].owner, arena.allocator())).?;
        try std.testing.expectEqualStrings("owner_test", one.labels[0].value);
        try std.testing.expectEqualStrings("test:owner", two.labels[2].value);
        try std.testing.expectEqual(1, one.samples[0].value.unsigned);
        try std.testing.expectEqual(0, one.samples[1].value.unsigned);
        try std.testing.expectEqual(0, two.samples[0].value.unsigned);
        try std.testing.expectEqual(1, two.samples[1].value.unsigned);
        try std.testing.expectEqual(1, two.samples[2].value.unsigned);
        try std.testing.expectEqual(1, two.samples[3].value.histogram.count);
        const again = (try second_sources[0].read(second_sources[0].owner, arena.allocator())).?;
        try std.testing.expectEqualDeep(two.samples, again.samples);
    }
}
