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
const PersistentAllocator = @import("kw-core").mem.PersistentAllocator;
const klib = @import("klib");
const cache = @import("cache.zig");
const serializer = @import("byte_serializer.zig");
const eviction = @import("eviction.zig");
const dep = @import("kw-core").deps;

pub fn Resolver(
    comptime Data: type,
    comptime Eviction: cache.EvictionStrategy,
    comptime Limit: cache.Residency,
    comptime Expiration: cache.Expiration,
) type {
    const WithExpiration = switch (Expiration) {
        .unlimited => Context,
        .absolute, .sliding => @compileError("File cache does not support TTL eviction yet."),
    };

    const WithEviction = switch (Eviction) {
        .none => WithExpiration,
        .lru => eviction.lru.Context(WithExpiration, Limit),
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

        pub fn contextFactory(self: *@This(), io: std.Io, environ: *const std.process.Environ.Map, persistent_owner: *PersistentAllocator) !*ContextType {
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
                    ptr.* = try .init(io, environ, persistent, key);
                } else {
                    ptr.* = .init(io, environ, persistent, key);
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
                const alloc = c.allocator;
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

/// A backing directory can be opened through more than one typed context.
/// Share its residency cells and mutation lock, but not the lookup metrics.
/// This list is used only to attach/detach handles, never for writes or reads
/// of metrics. The gauge describes mutations made through this process.
const Residency = struct {
    const unknown = std.math.maxInt(u64);
    const storage = std.heap.page_allocator;
    var mutex: std.Io.Mutex = .init;
    var head: ?*Residency = null;

    path: []const u8,
    next: ?*Residency = null,
    refs: usize = 1,
    mutations: std.Io.Mutex = .init,
    initialized: bool = false,
    entries: std.atomic.Value(u64) = .init(unknown),

    fn attach(io: std.Io, dir: std.Io.Dir) !*Residency {
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = buffer[0..try dir.realPath(io, &buffer)];
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        var node = head;
        while (node) |existing| : (node = existing.next) {
            if (std.mem.eql(u8, path, existing.path)) {
                existing.refs += 1;
                return existing;
            }
        }
        const result = try storage.create(Residency);
        errdefer storage.destroy(result);
        result.* = .{ .path = try storage.dupe(u8, path), .next = head };
        head = result;
        return result;
    }

    fn detach(self: *Residency, io: std.Io) void {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        self.refs -= 1;
        if (self.refs != 0) return;
        var link = &head;
        while (link.*.? != self) link = &link.*.?.next;
        link.* = self.next;
        storage.free(self.path);
        storage.destroy(self);
    }

    fn count(self: *const Residency) ?u64 {
        const value = self.entries.load(.monotonic);
        return if (value == unknown) null else value;
    }
};

/// A simple filesystem backed cache.
/// NOTE: This should be converted to a vtable so that the implementation can be swapped by the user.
pub fn Context(comptime Data: type) type {
    return struct {
        pub const id = "file";
        pub const data_ownership = .transient;
        pub const key_type = .hash;
        name: []const u8,
        dir: std.Io.Dir,
        io: std.Io,
        allocator: std.mem.Allocator,
        metric_state: cache.metrics.State = .{},
        residency: if (cache.metrics.enabled) ?*Residency else void = if (cache.metrics.enabled) null else {},

        pub fn cacheMetrics(self: *@This()) *cache.metrics.State {
            return &self.metric_state;
        }

        pub fn metricsSnapshot(self: *const @This()) cache.metrics.Snapshot {
            var sample = self.metric_state.snapshot();
            sample.entries = if (cache.metrics.enabled) if (self.residency) |shared| shared.count() else null else null;
            return sample;
        }

        fn createEntry(self: *@This(), dir: std.Io.Dir, name: []const u8) !std.Io.File {
            const shared = (if (cache.metrics.enabled) self.residency else null) orelse return dir.createFile(self.io, name, .{});
            shared.mutations.lockUncancelable(self.io);
            defer shared.mutations.unlock(self.io);
            const count = shared.count() orelse return dir.createFile(self.io, name, .{});
            // Count residency, not write calls. Even a failed serialization
            // leaves a resident file until the cache overwrites or removes it.
            const file = dir.createFile(self.io, name, .{ .exclusive = true }) catch |err| switch (err) {
                error.PathAlreadyExists => return dir.createFile(self.io, name, .{}),
                else => return err,
            };
            shared.entries.store(count + 1, .monotonic);
            return file;
        }

        pub fn get(self: *@This(), ikey: u64) !?Data {
            const key = std.fmt.hex(ikey); // should be 16 bytes
            const pre = key[0..2];
            const post = key[2..4];
            const rest = key[4..];
            var buf: [8]u8 = undefined;
            const path = try std.fmt.bufPrint(&buf, "{s}/{s}/", .{ pre, post });
            var low = try self.dir.createDirPathOpen(self.io, path, .{});
            defer low.close(self.io);
            var file = low.openFile(self.io, rest, .{ .mode = .read_only }) catch |e| switch (e) {
                error.FileNotFound => return null,
                else => return e,
            };
            defer file.close(self.io);
            var rbuf: [@sizeOf(Data)]u8 = undefined;
            var r = file.reader(self.io, &rbuf);
            const reader = &r.interface;
            return try serializer.deserialize(reader, Data, self.allocator, 1);
        }

        pub fn put(self: *@This(), ikey: u64, data: Data) !void {
            const key = std.fmt.hex(ikey); // should be 16 bytes
            const pre = key[0..2];
            const post = key[2..4];
            const rest = key[4..];
            var buf: [8]u8 = undefined;
            const path = try std.fmt.bufPrint(&buf, "{s}/{s}/", .{ pre, post });
            var low = try self.dir.createDirPathOpen(self.io, path, .{});
            defer low.close(self.io);
            var file = try self.createEntry(low, rest);
            defer file.close(self.io);
            var wbuf: [@sizeOf(Data)]u8 = undefined;
            var w = file.writer(self.io, &wbuf);
            const writer = &w.interface;
            try serializer.serialize(writer, data, 1);
            try writer.flush();
        }

        pub const putBorrowed = put;

        pub fn remove(self: *@This(), ikey: u64) bool {
            const key = std.fmt.hex(ikey); // should be 16 bytes
            const pre = key[0..2];
            const post = key[2..4];
            const rest = key[4..];
            var buf: [8]u8 = undefined;
            const path = std.fmt.bufPrint(&buf, "{s}/{s}/", .{ pre, post }) catch unreachable;
            var low = self.dir.createDirPathOpen(self.io, path, .{}) catch return false;
            defer low.close(self.io);
            const shared = if (cache.metrics.enabled) self.residency else null;
            if (shared) |tracker| tracker.mutations.lockUncancelable(self.io);
            defer if (shared) |tracker| tracker.mutations.unlock(self.io);
            low.deleteFile(self.io, rest) catch return false;
            if (shared) |tracker| if (tracker.count()) |count| tracker.entries.store(count -| 1, .monotonic);
            return true;
        }

        pub inline fn ensure(self: *@This(), max_size: usize) !void {
            // NOOP for this cache but the contract requires it.
            _ = self;
            _ = max_size;
            return;
        }

        pub fn init(io: std.Io, environ: *const std.process.Environ.Map, allocator: std.mem.Allocator, name: []const u8) !@This() {
            // XDG_CACHE_HOME, else $HOME/.cache; the environment is no longer
            // process-global on 0.17, it arrives through DI.
            const env: []const u8 = environ.get("XDG_CACHE_HOME") orelse blk: {
                const home = environ.get("HOME") orelse return error.EnvironmentVariableNotFound;
                break :blk try std.fs.path.join(allocator, &.{ home, ".cache" });
            };
            defer if (environ.get("XDG_CACHE_HOME") == null) allocator.free(env);
            const dir = try std.fs.path.join(allocator, &.{ env, name });
            defer allocator.free(dir);

            const cache_dir = try std.Io.Dir.cwd().createDirPathOpen(io, dir, .{});
            var result: @This() = .{
                .name = name,
                .dir = cache_dir,
                .io = io,
                .allocator = allocator,
            };
            if (cache.metrics.enabled) {
                // Discovery is best-effort. In particular, permission to use
                // a key does not imply permission to enumerate every shard.
                if (Residency.attach(io, cache_dir)) |shared| {
                    result.residency = shared;
                    shared.mutations.lockUncancelable(io);
                    defer shared.mutations.unlock(io);
                    if (!shared.initialized) {
                        shared.initialized = true;
                        if (countEntries(io, cache_dir)) |count| shared.entries.store(count, .monotonic) else |_| {}
                    }
                } else |_| {}
            }
            return result;
        }

        fn countEntries(io: std.Io, cache_dir: std.Io.Dir) !u64 {
            const dir = try cache_dir.openDir(io, ".", .{ .iterate = true });
            defer dir.close(io);
            var count: u64 = 0;
            var prefixes = dir.iterate();
            while (try prefixes.next(io)) |prefix| {
                if (prefix.kind != .directory or !isKeyPart(prefix.name, 2)) continue;
                const mid = try dir.openDir(io, prefix.name, .{ .iterate = true });
                defer mid.close(io);
                var suffixes = mid.iterate();
                while (try suffixes.next(io)) |suffix| {
                    if (suffix.kind != .directory or !isKeyPart(suffix.name, 2)) continue;
                    const low = try mid.openDir(io, suffix.name, .{ .iterate = true });
                    defer low.close(io);
                    var entries = low.iterate();
                    while (try entries.next(io)) |entry| {
                        if (entry.kind == .file and isKeyPart(entry.name, 12)) count += 1;
                    }
                }
            }
            return count;
        }

        fn isKeyPart(part: []const u8, len: usize) bool {
            if (part.len != len) return false;
            for (part) |c| if (!std.ascii.isHex(c)) return false;
            return true;
        }

        pub fn deinit(self: *@This()) void {
            if (cache.metrics.enabled) if (self.residency) |shared| shared.detach(self.io);
            self.dir.close(self.io);
        }
    };
}

pub fn Cache(comptime Data: type, comptime Invariant: anytype) SetBuilder(Data, Invariant) {
    return .{
        .builder = .new(),
    };
}
