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
const PersistentAllocator = @import("kw-core").mem.PersistentAllocator;
const klib = @import("klib");
const cache = @import("cache.zig");
const eviction = @import("eviction.zig");
const dep = @import("kw-core").deps;

pub fn Resolver(
    comptime Data: type,
    comptime Eviction: cache.EvictionStrategy,
    comptime Residency: cache.Residency,
    comptime Expiration: cache.Expiration,
) type {
    const WithExpiration = switch (Expiration) {
        .unlimited => Context,
        .absolute, .sliding => eviction.ttl.Context(Context, Expiration),
    };

    const WithEviction = switch (Eviction) {
        .none => WithExpiration,
        .lru => eviction.lru.Context(WithExpiration, Residency),
    };

    return WithEviction(Data);
}

pub fn Dependencies(
    comptime Data: type,
    comptime Invariant: anytype,
    comptime config: SetBuilder(Data, Invariant),
    comptime tag: []const u8,
) type {
    const __interned = config.intern();
    const Interface = @TypeOf(__interned).Interface;
    const ContextType = @TypeOf(__interned).Context;
    return struct {
        interface: Interface = __interned.interface,
        context: std.atomic.Value(?*ContextType) = .init(null),
        context_lock: std.Io.Mutex = .init,
        pub const metric_source = cache.metrics.Source(@This(), ContextType, __interned.interface.key, tag);

        pub fn contextFactory(self: *@This(), io: std.Io, persistent_owner: *PersistentAllocator) !*ContextType {
            if (self.context.load(.acquire)) |c| {
                @branchHint(.likely);
                return c;
            } else {
                @branchHint(.cold);
                try self.context_lock.lock(io);
                defer self.context_lock.unlock(io);
                if (self.context.load(.acquire)) |c| return c;

                const persistent = try persistent_owner.allocatorFor(tag);
                const ptr = try persistent.create(ContextType);
                errdefer persistent.destroy(ptr);
                const key = self.interface.key;
                if (comptime klib.meta.canBeError(ContextType.init)) {
                    ptr.* = try .init(io, persistent, key);
                } else {
                    ptr.* = .init(io, persistent, key);
                }
                self.context.store(ptr, .release);

                return ptr;
            }
        }

        pub fn cacheFactory(inj: *dep.DepCtx, intf: Interface) cache.Cache(Data) {
            return .{ .config = intf.interface(), .inj = inj };
        }

        pub fn deconstruct(self: *@This()) void {
            if (self.context.swap(null, .acq_rel)) |c| {
                const alloc = c.allocator; // Yucky!. We need to update deconstruct to support parameter injection.
                c.deinit();
                alloc.destroy(c);
            }
        }
    };
}

pub fn Container(comptime config: anytype, comptime tag: []const u8) type {
    const Data = @TypeOf(config).DataType;
    const Invariant = @TypeOf(config).InvariantType;

    return Dependencies(Data, Invariant, config, tag);
}

pub fn SetBuilder(comptime Data: type, comptime Invariant: anytype) type {
    return struct {
        const Self = @This();
        const DataType = Data;
        const InvariantType = Invariant;

        builder: cache.SetBuilder(Data, Invariant),

        pub fn cold(comptime self: Self, comptime f: anytype) Self {
            return .{
                .builder = self.builder.cold(f),
            };
        }

        pub fn evict(comptime self: Self, comptime e: cache.EvictionStrategy) Self {
            return .{
                .builder = self.builder.evict(e),
            };
        }

        pub fn residency(comptime self: Self, comptime r: cache.Residency) Self {
            return .{
                .builder = self.builder.residency(r),
            };
        }

        pub fn expiration(comptime self: Self, comptime r: cache.Expiration) Self {
            return .{
                .builder = self.builder.expiration(r),
            };
        }

        pub fn key(comptime self: Self, comptime k: anytype) Self {
            return .{
                .builder = self.builder.key(k),
            };
        }

        pub fn intern(comptime self: Self) struct {
            pub const Context = self.resolve();
            pub const Interface = self.builder.interface();
            interface: Interface,

            pub fn initContext(s: @This(), alloc: std.mem.Allocator, name: []const u8) klib.meta.Return(self.resolve().init) {
                _ = s;
                return self.resolve().init(alloc, name);
            }
        } {
            return .{
                .interface = self.build(),
            };
        }

        pub fn build(comptime self: Self) self.builder.interface() {
            const Ctx = self.resolve();
            const act = self.builder
                .hotRaw(cache.autoCacheWithContexts(
                    Data,
                    Invariant,
                    .{Ctx},
                ))
                .pushRaw(cache.autoPushWithContexts(
                    Data,
                    Invariant,
                    .{Ctx},
                ))
                .build();
            return act;
        }

        pub fn resolve(comptime self: Self) type {
            const eviction_strat = self.builder.find(.eviction) orelse .none;
            const resident = self.builder.find(.residency) orelse cache.Residency{ .unlimited = {} };
            const exp = self.builder.find(.expiration) orelse cache.Expiration{ .unlimited = {} };
            return Resolver(Data, eviction_strat, resident, exp);
        }
    };
}

pub fn Cache(comptime Data: type, comptime Invariant: anytype) SetBuilder(Data, Invariant) {
    return .{
        .builder = .new(),
    };
}

/// A simple hash map backed in-memory cache.
/// NOTE: This should be converted to a vtable so that the implementation can be swapped by the user.
pub fn Context(comptime Data: type) type {
    return struct {
        const RawHashContext = struct {
            pub fn hash(self: @This(), key: u64) u32 {
                _ = self;
                return @truncate(key);
            }

            pub fn eql(self: @This(), a: u64, b: u64, b_index: usize) bool {
                _ = self;
                _ = b_index;
                return a == b;
            }
        };

        pub const id = "memory";
        pub const data_ownership = .owned;
        pub const key_type = .raw;
        name: []const u8,
        buf: std.ArrayHashMapUnmanaged(u64, Data, RawHashContext, false),
        //buf: std.array_hash_map.String(Data),
        allocator: std.mem.Allocator,
        metric_state: cache.metrics.State = .{},

        pub fn cacheMetrics(self: *@This()) *cache.metrics.State {
            return &self.metric_state;
        }

        pub fn get(self: *@This(), key: u64) !?Data {
            return self.buf.get(key);
        }

        pub fn getPtr(self: *@This(), key: u64) !?*Data {
            return self.buf.getPtr(key);
        }

        pub fn put(self: *@This(), key: u64, data: Data) !void {
            return try self.putBorrowed(key, data);
        }

        /// @deprecated Keys are no longer strings so this doesn't make sense
        pub fn putBorrowed(self: *@This(), key: u64, data: Data) !void {
            try self.buf.put(
                self.allocator,
                key,
                data,
            );
            if (cache.metrics.enabled) self.metric_state.setEntries(self.len());
        }

        pub fn init(io: std.Io, allocator: std.mem.Allocator, name: []const u8) @This() {
            _ = io; // plain storage needs no clock; the parameter keeps every context's init uniform
            return .{
                .buf = .{},
                .allocator = allocator,
                .name = name,
            };
        }

        pub inline fn len(self: *@This()) usize {
            return self.buf.entries.len;
        }

        pub fn remove(self: *@This(), key: u64) bool {
            const removed = self.buf.swapRemove(key);
            if (cache.metrics.enabled and removed) self.metric_state.setEntries(self.len());
            return removed;
        }

        pub fn ensure(self: *@This(), size: usize) !void {
            try self.buf.ensureTotalCapacity(self.allocator, size);
        }

        pub fn deinit(self: *@This()) void {
            var it = self.buf.iterator();
            while (it.next()) |e| {
                const ti = @typeInfo(Data);
                switch (ti) {
                    .@"struct" => {
                        if (comptime @hasDecl(Data, "deinit")) {
                            const dfn = @typeInfo(@TypeOf(Data.deinit));
                            switch (dfn) {
                                .@"fn" => |f| {
                                    if (comptime metac.paramsOf(f).len > 1 and metac.paramsOf(f)[1].type == std.mem.Allocator) {
                                        e.value_ptr.deinit(self.allocator);
                                    } else if (comptime metac.paramsOf(f).len == 1) {
                                        e.value_ptr.deinit();
                                    } else {
                                        // FIXME
                                    }
                                },
                                else => {},
                            }
                        }
                    },
                    else => {},
                }
            }

            self.buf.deinit(self.allocator);
        }
    };
}
