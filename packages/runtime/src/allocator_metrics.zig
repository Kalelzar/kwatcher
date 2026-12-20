// This file is part of the kwatcher project.
// Copyright (C) 2025-2026 Borislav Atanasov
// SPDX-License-Identifier: GPL-3.0-only

const std = @import("std");
const core = @import("kw-core");
const Persistent = core.mem.PersistentAllocator;
const Pool = core.mem.PoolAllocator;

pub const Kind = enum { persistent, pooled };

pub const Labels = struct {
    allocator: []const u8,
    type: Kind,
    tag: ?[]const u8 = null,

    pub fn withTag(self: Labels, tag: ?[]const u8) Labels {
        var labels = self;
        labels.tag = tag;
        return labels;
    }
};

pub const Source = struct {
    name: []const u8,
    owner: union(Kind) { persistent: *Persistent, pooled: *Pool },
};

pub const Snapshot = struct {
    pub const Owner = struct {
        labels: Labels,
        values: union(Kind) {
            persistent: []Persistent.MetricsRow,
            pooled: Pool.MetricsSnapshot,
        },

        fn deinit(self: *Owner, scratch: std.mem.Allocator) void {
            switch (self.values) {
                .persistent => |rows| scratch.free(rows),
                .pooled => |*pool| pool.deinit(scratch),
            }
        }
    };

    owners: []Owner = &.{},

    pub fn deinit(self: *Snapshot, scratch: std.mem.Allocator) void {
        for (self.owners) |*owner| owner.deinit(scratch);
        scratch.free(self.owners);
        self.owners = &.{};
    }
};

/// Bind this list once at startup. The slice, names and allocators must stay
/// alive and unchanged until collection stops. The list doesn't own them.
pub const Sources = struct {
    items: []const Source = &.{},

    pub fn init(items: []const Source) !Sources {
        for (items, 0..) |source, i| {
            if (source.name.len == 0) return error.EmptyAllocatorName;
            for (items[0..i]) |earlier| {
                if (std.meta.activeTag(source.owner) != std.meta.activeTag(earlier.owner)) continue;
                if (switch (source.owner) {
                    .persistent => |owner| owner == earlier.owner.persistent,
                    .pooled => |owner| owner == earlier.owner.pooled,
                }) return error.DuplicateAllocatorOwner;
                if (std.mem.eql(u8, source.name, earlier.name)) return error.DuplicateAllocatorName;
            }
        }
        return .{ .items = items };
    }

    /// Copies values without draining counters. Captures borrow label strings;
    /// release the capture before tearing down the owners. Use untracked scratch.
    pub fn capture(self: Sources, scratch: std.mem.Allocator) !Snapshot {
        if (!core.route_metrics.enabled) return .{};
        const owners = try scratch.alloc(Snapshot.Owner, self.items.len);
        errdefer scratch.free(owners);
        var filled: usize = 0;
        errdefer for (owners[0..filled]) |*owner| owner.deinit(scratch);
        for (self.items, owners) |source, *out| {
            out.* = .{
                .labels = .{ .allocator = source.name, .type = std.meta.activeTag(source.owner) },
                .values = switch (source.owner) {
                    .persistent => |owner| .{ .persistent = try owner.snapshotMetrics(scratch) },
                    .pooled => |owner| .{ .pooled = try owner.snapshotMetrics(scratch) },
                },
            };
            filled += 1;
        }
        return .{ .owners = owners };
    }
};

test "allocator captures retain full tags and separate owners of either type" {
    const a = std.testing.allocator;
    var persistent = Persistent.init(std.testing.io, a);
    defer persistent.deinit();
    var foreground = Pool.init(std.testing.io, a);
    defer foreground.deinit();
    var background = Pool.init(std.testing.io, a);
    defer background.deinit();
    const tag = "action:worker:job";
    const allocator = try persistent.allocatorFor(tag);
    const mem = try allocator.alloc(u8, 3);
    defer allocator.free(mem);
    for ([_]*Pool{ &foreground, &background }, [_]usize{ 5, 11 }) |pool, size| {
        const lease = try pool.suballocator();
        try pool.identify(lease, .{ .id = 42, .tag = tag });
        _ = try lease.alloc(u8, size);
        try pool.reset(lease);
    }

    const sources = try Sources.init(&.{
        .{ .name = "foreground", .owner = .{ .persistent = &persistent } },
        .{ .name = "foreground", .owner = .{ .pooled = &foreground } },
        .{ .name = "background", .owner = .{ .pooled = &background } },
    });
    var captures = try sources.capture(a);
    defer captures.deinit(a);
    if (!core.route_metrics.enabled) {
        try std.testing.expectEqual(@as(usize, 0), captures.owners.len);
        return;
    }
    try std.testing.expectEqual(@as(usize, 3), captures.owners.len);
    const p = captures.owners[0];
    try std.testing.expectEqualDeep(Labels{ .allocator = "foreground", .type = .persistent, .tag = tag }, p.labels.withTag(p.values.persistent[0].tag));
    try std.testing.expectEqual(@as(i64, 3), p.values.persistent[0].stats.current_bytes);
    const f = captures.owners[1];
    const b = captures.owners[2];
    try std.testing.expectEqualDeep(Labels{ .allocator = "foreground", .type = .pooled }, f.labels);
    try std.testing.expectEqualDeep(Labels{ .allocator = "background", .type = .pooled, .tag = tag }, b.labels.withTag(b.values.pooled.rows[0].tag));
    try std.testing.expectEqualStrings(tag, f.values.pooled.rows[0].tag.?);
    try std.testing.expectEqual(@as(u64, 5), f.values.pooled.rows[0].usage.total_bytes);
    try std.testing.expectEqual(@as(u64, 11), b.values.pooled.rows[0].usage.total_bytes);
}

test "allocator source list rejects duplicate labels and repeated owner pointers" {
    var a = Pool.init(std.testing.io, std.testing.allocator);
    var b = Pool.init(std.testing.io, std.testing.allocator);
    defer a.deinit();
    defer b.deinit();
    try std.testing.expectError(error.DuplicateAllocatorName, Sources.init(&.{
        .{ .name = "main", .owner = .{ .pooled = &a } },
        .{ .name = "main", .owner = .{ .pooled = &b } },
    }));
    try std.testing.expectError(error.DuplicateAllocatorOwner, Sources.init(&.{
        .{ .name = "main", .owner = .{ .pooled = &a } },
        .{ .name = "alias", .owner = .{ .pooled = &a } },
    }));
}
