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
const cache = @import("cache.zig");

pub const EvictionStrategy = enum {
    none,
    lru,
};

pub const Residency = union(enum) {
    count: usize,
    bytes: usize,
    unlimited: void,
};

pub const Expiration = union(enum) {
    absolute: i64,
    sliding: i64,
    unlimited: void,
};

pub fn SetOptions(comptime Data: type) type {
    return union(enum) {
        key: []const u8,
        hot: *const fn (*dep.DepCtx, *anyopaque) anyerror!Data,
        cold: *const fn (*dep.DepCtx, *anyopaque) anyerror!Data,
        push: *const fn (*dep.DepCtx, Data, *anyopaque) anyerror!?Data,
        eviction: EvictionStrategy,
        residency: Residency,
        expiration: Expiration,
    };
}

pub fn SetBuilder(comptime Data: type, comptime Invariant: anytype) type {
    const Opts = SetOptions(Data);
    return struct {
        opts: []Opts,
        const Self = @This();

        fn extend(comptime self: Self, comptime other: Opts) Self {
            comptime {
                const opts = blk: {
                    var opts: [self.opts.len + 1]Opts = undefined;
                    for (self.opts, 0..) |o, i| {
                        opts[i] = o;
                    }
                    opts[self.opts.len] = other;
                    break :blk opts;
                };
                return .{
                    .opts = @constCast(&opts),
                };
            }
        }

        pub fn new() Self {
            return comptime .{
                .opts = &.{},
            };
        }

        pub fn key(comptime self: Self, comptime k: anytype) Self {
            return self.extend(.{ .key = @tagName(k) });
        }

        fn handler(comptime f: anytype) *const fn (*dep.DepCtx, *anyopaque) anyerror!Data {
            const H = struct {
                pub fn handle(
                    inj: *dep.DepCtx,
                    invariant: *anyopaque,
                ) anyerror!Data {
                    const in: *@Tuple(&Invariant) = @ptrCast(@alignCast(@constCast(invariant)));

                    return inj.call_first(f, in.*);
                }
            };

            return &H.handle;
        }

        fn pushHandler(comptime f: anytype) *const fn (*dep.DepCtx, Data, *anyopaque) anyerror!?Data {
            const H = struct {
                pub fn handle(
                    inj: *dep.DepCtx,
                    data: Data,
                    invariant: *anyopaque,
                ) anyerror!?Data {
                    const types = comptime blk: {
                        const in_ti = @typeInfo(@TypeOf(Invariant)).@"struct";
                        var types: [metac.fieldsOf(in_ti).len + 1]type = undefined;
                        types[0] = Data;
                        for (metac.fieldsOf(in_ti), 1..) |field, i| {
                            types[i] = field.type;
                        }
                        break :blk &types;
                    };

                    const in: *@Tuple(&Invariant) = @ptrCast(@alignCast(@constCast(invariant)));
                    const args: @Tuple(types) = undefined;
                    args[0] = data;
                    inline for (1..args.len) |i| {
                        args[i] = in[i - 1];
                    }

                    return inj.call_first(f, args);
                }
            };

            return &H.handle;
        }

        pub fn find(comptime self: Self, comptime keyName: anytype) ?@FieldType(SetOptions(Data), @tagName(keyName)) {
            inline for (self.opts) |o| {
                if (comptime std.meta.activeTag(o) == keyName) {
                    return @field(o, @tagName(keyName));
                }
            }
            return null;
        }

        pub fn hot(comptime self: Self, comptime f: anytype) Self {
            return self.extend(.{ .hot = handler(f) });
        }

        pub fn hotRaw(comptime self: Self, comptime f: anytype) Self {
            return self.extend(.{ .hot = f });
        }

        pub fn cold(comptime self: Self, comptime f: anytype) Self {
            return self.extend(.{ .cold = handler(f) });
        }

        pub fn push(comptime self: Self, comptime f: anytype) Self {
            return self.extend(.{ .push = pushHandler(f) });
        }

        pub fn pushRaw(comptime self: Self, comptime f: anytype) Self {
            return self.extend(.{ .push = f });
        }

        pub fn evict(comptime self: Self, comptime e: EvictionStrategy) Self {
            return self.extend(.{ .eviction = e });
        }

        pub fn residency(comptime self: Self, comptime r: Residency) Self {
            return self.extend(.{ .residency = r });
        }

        pub fn expiration(comptime self: Self, comptime e: Expiration) Self {
            return self.extend(.{ .expiration = e });
        }

        pub fn TypeFor(comptime self: Self) type {
            var has_cold = false;
            var has_hot = false;
            var has_key = false;
            var has_push = false;
            var eviction = EvictionStrategy.none;
            var resident = Residency{ .unlimited = {} };
            var exp = Expiration{ .unlimited = {} };

            comptime {
                for (self.opts) |opts| {
                    switch (opts) {
                        .key => has_key = true,
                        .cold => has_cold = true,
                        .hot => has_hot = true,
                        .push => has_push = true,
                        .eviction => |e| eviction = e,
                        .residency => |r| resident = r,
                        .expiration => |e| exp = e,
                    }
                }

                if (!has_key) {
                    @compileError("A cache always needs a key!");
                }

                return cache.HotCold(Data);
            }
        }

        pub fn interface(comptime self: Self) type {
            return TypeFor(self);
        }

        pub fn build(comptime self: Self) TypeFor(self) {
            var cache_config = std.mem.zeroInit(TypeFor(self), .{});
            inline for (self.opts) |o| {
                if (comptime @hasField(@TypeOf(cache_config), @tagName(std.meta.activeTag(o)))) {
                    @field(cache_config, @tagName(std.meta.activeTag(o))) = @field(o, @tagName(std.meta.activeTag(o)));
                }
            }
            cache_config.action_name = "cache " ++ cache_config.key;
            return cache_config;
        }
    };
}
