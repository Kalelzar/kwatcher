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
const pool = @import("../mem/pool_allocator.zig");

pub const StaticBinder = struct {
    ptr: *anyopaque,
    tag: []const u8,
};

pub const Resolved = union(enum) {
    ctx: u8,
    static_ctx: u64,
    resolver: struct {
        ctx: u8,
        offset: usize,
        isPtr: bool = false,
    },
    static: struct {
        ctx: usize,
        offset: usize,
        isPtr: bool = false,
    },
    factory: struct {
        ctx: u8,
        fac: *const fn (*DepCtx, ?*anyopaque) anyerror!*anyopaque,
    },
    static_factory: struct {
        ctx: usize,
        fac: *const fn (*DepCtx, ?*anyopaque) anyerror!*anyopaque,
    },
};

pub const TidHashContext = struct {
    pub fn hash(self: @This(), key: klib.meta.TypeId) u32 {
        _ = self;
        const res: u32 = @truncate(@intFromPtr(key));
        return res;
    }

    pub fn eql(self: @This(), a: klib.meta.TypeId, b: klib.meta.TypeId) bool {
        _ = self;
        return a == b;
    }
};

pub const TidArrayHashContext = struct {
    pub fn hash(self: @This(), key: klib.meta.TypeId) u32 {
        _ = self;
        const res: u32 = @truncate(@intFromPtr(key));
        return res;
    }

    pub fn eql(self: @This(), a: klib.meta.TypeId, b: klib.meta.TypeId, _: usize) bool {
        _ = self;
        return a == b;
    }
};

pub const DepCtx = struct {
    parent: ?*DepCtx = null,
    /// Current dispatch identity for direct pool leases; scoped leases retain their first owner.
    operation: if (pool.metrics_enabled) ?pool.PoolAllocator.Operation else void = if (pool.metrics_enabled) null else {},
    cache: Cache,
    static: []StaticBinder,
    value: []*anyopaque,

    pub fn call_first(self: *DepCtx, comptime fun: anytype, extra_args: anytype) anyerror!klib.meta.Result(fun) {
        if (comptime @typeInfo(@TypeOf(extra_args)) != .@"struct") {
            @compileError("Expected a tuple of arguments");
        }

        const params = metac.params(klib.meta.Fn(@TypeOf(fun)));

        const types = comptime brk: {
            var types: [params.len]type = undefined;
            for (0..extra_args.len) |i| types[i] = @TypeOf(extra_args[i]);
            for (extra_args.len..params.len) |i| types[i] = params[i].type orelse @compileError("reached anytype");
            break :brk &types;
        };

        var args: @Tuple(types) = undefined;
        inline for (0..args.len) |i| args[i] = if (i >= extra_args.len) try self.require(@TypeOf(args[i])) else extra_args[i];

        return @call(.auto, fun, args);
    }

    pub fn call(self: *DepCtx, comptime fun: anytype, extra_args: anytype) anyerror!klib.meta.Result(fun) {
        if (comptime @typeInfo(@TypeOf(extra_args)) != .@"struct") {
            @compileError("Expected a tuple of arguments");
        }

        const params = metac.params(klib.meta.Fn(@TypeOf(fun)));
        const fill_len = params.len - extra_args.len;

        const types = comptime brk: {
            var types: [params.len]type = undefined;
            for (0..fill_len) |i| types[i] = params[i].type orelse @compileError("reached anytype");
            for (fill_len..params.len) |i| types[i] = @TypeOf(extra_args[i - fill_len]);
            break :brk &types;
        };

        var args: @Tuple(types) = undefined;
        inline for (0..args.len) |i| args[i] = if (i >= fill_len) try self.require(@TypeOf(args[i])) else extra_args[i - fill_len];

        return @call(.auto, fun, args);
    }

    pub fn clearOperation(self: *DepCtx) void {
        if (pool.metrics_enabled) self.operation = null;
    }

    /// Probe optional dependencies without logging a missing-dependency error.
    pub fn contains(self: *const DepCtx, comptime T: type) bool {
        if (T == *DepCtx or self.cache.contains(klib.meta.typeId(T))) return true;
        return if (self.parent) |parent| parent.contains(T) else false;
    }

    pub fn require(self: *DepCtx, comptime T: type) !T {
        // std.log.info("Getting {s}.", .{@typeName(T)});
        if (T == *DepCtx) return self;

        const tid = comptime klib.meta.typeId(T);
        const res = self.cache.get(tid);
        if (res == null) {
            if (self.parent) |p| {
                return try p.require(T);
            } else {
                // FIXME: Oh, how I long for any sort of idea on how to make this impossible at comptime.
                std.log.err("Dependency not found: {s}", .{@typeName(T)});
                return error.DependencyNotFound;
            }
        }

        return switch (res.?) {
            .ctx => |c| {
                if (comptime klib.meta.isValuePointer(T)) {
                    return @ptrCast(@alignCast(self.value[c]));
                } else {
                    return @as(*T, @ptrCast(@alignCast(self.value[c]))).*;
                }
            },
            .static_ctx => |c| {
                if (comptime klib.meta.isValuePointer(T)) {
                    // std.log.info("{x}: Found static_ctx(*) at {x} with tag: {s}", .{
                    //     @intFromPtr(tid),
                    //     @intFromPtr(self.static[c].ptr),
                    //     self.static[c].tag,
                    // });
                    return @ptrCast(@alignCast(self.static[c].ptr));
                } else {
                    return @as(*T, @ptrCast(@alignCast(self.static[c].ptr))).*;
                }
            },
            .resolver => |r| {
                if (comptime klib.meta.isValuePointer(T)) {
                    const base = @intFromPtr(self.value[r.ctx]) + r.offset;
                    const v: T = if (r.isPtr) @as(*T, @ptrFromInt(base)).* else @ptrFromInt(base);
                    // std.log.info("{x}: Found resolver(*) at {x} (from {x}+{d}: {d})", .{
                    //     @intFromPtr(tid),
                    //     @intFromPtr(v),
                    //     @intFromPtr(self.value[r.ctx]),
                    //     r.offset,
                    //     r.ctx,
                    // });
                    return v;
                } else {
                    const v: *T = @ptrFromInt(@intFromPtr(self.value[r.ctx]) + r.offset);
                    // std.log.info("{x}: Found resolver at {x} (from {x}+{d}: {d})", .{
                    //     @intFromPtr(tid),
                    //     @intFromPtr(v),
                    //     @intFromPtr(self.value[r.ctx]),
                    //     r.offset,
                    //     r.ctx,
                    // });
                    return v.*;
                }
            },
            .static => |s| {
                if (comptime klib.meta.isValuePointer(T)) {
                    const base = @intFromPtr(self.static[s.ctx].ptr) + s.offset;
                    const v: T = if (s.isPtr) @as(*T, @ptrFromInt(base)).* else @ptrFromInt(base);
                    // std.log.info("[{s}]{x}: Found static(*) at {x} (from {x}+{d}: {d})", .{
                    //     @typeName(T),
                    //     @intFromPtr(tid),
                    //     @intFromPtr(v),
                    //     @intFromPtr(self.static[s.ctx].ptr),
                    //     s.offset,
                    //     s.ctx,
                    // });
                    return v;
                } else {
                    const v: *T = @ptrFromInt(@intFromPtr(self.static[s.ctx].ptr) + s.offset);
                    // std.log.info("{x}: Found static at {x} (from {x}+{d}: {d})", .{
                    //     @intFromPtr(tid),
                    //     @intFromPtr(v),
                    //     @intFromPtr(self.static[s.ctx].ptr),
                    //     s.offset,
                    //     s.ctx,
                    // });
                    return v.*;
                }
            },
            .factory => |f| {
                //TODO: If a cache is present we need to return that instead.
                if (comptime klib.meta.isValuePointer(T)) {
                    return @ptrCast(@alignCast(try f.fac(self, null)));
                } else {
                    var val: T = undefined;
                    _ = try f.fac(self, @ptrCast(@alignCast(&val)));
                    return val;
                }
            },
            .static_factory => |f| {
                //TODO: If a cache is present we need to return that instead.
                if (comptime klib.meta.isValuePointer(T)) {
                    return @ptrCast(@alignCast(try f.fac(self, null)));
                } else {
                    var val: T = undefined;
                    _ = try f.fac(self, @ptrCast(@alignCast(&val)));
                    return val;
                }
            },
        };
    }
};

/// TODO: Surely there is a better way to do this than a hash map.
pub const Cache = std.ArrayHashMapUnmanaged(klib.meta.TypeId, Resolved, TidArrayHashContext, false);

comptime {
    std.testing.refAllDecls(@This());
}
