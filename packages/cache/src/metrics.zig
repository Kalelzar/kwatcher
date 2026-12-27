// This file is part of the kwatcher project.
// Copyright (C) 2025-2026 Borislav Atanasov
// SPDX-License-Identifier: GPL-3.0-only

const std = @import("std");
const core = @import("kw-core");
const metrics = core.route_metrics;
const sources = core.metric_sources;
pub const enabled = metrics.enabled;

const bounds: []const u64 = &.{ 100, 1_000, 10_000, 100_000, 1_000_000, 10_000_000, 100_000_000, 1_000_000_000 };
const Duration = metrics.Histogram(bounds);

pub const definitions = .{
    .hits = metrics.Definition{ .name = "kwatcher_cache_hits_total", .help = "Cache tier lookups returning an entry.", .kind = .counter, .unit = "lookups" },
    .misses = metrics.Definition{ .name = "kwatcher_cache_misses_total", .help = "Cache tier lookups returning no entry; does not count errors.", .kind = .counter, .unit = "lookups" },
    .entries = metrics.Definition{ .name = "kwatcher_cache_size", .help = "Resident entries in the cache tier, including expired entries pending removal.", .kind = .gauge, .unit = "entries" },
    .duration = metrics.Definition{ .name = "kwatcher_cache_lookup_duration_nanoseconds", .help = "Time spent looking up an entry in this cache tier, including errors but excluding cold computation and promotion.", .kind = .histogram, .unit = "nanoseconds", .upper_bounds = bounds },
};

pub const Snapshot = struct {
    hits: u64,
    misses: u64,
    entries: ?u64,
    lookup_duration: Duration.Value,

    fn group(self: Snapshot, scratch: std.mem.Allocator, labels: []const sources.Label) !sources.Group {
        var buffer: [4]sources.Sample = undefined;
        var samples = std.ArrayList(sources.Sample).initBuffer(&buffer);
        samples.appendAssumeCapacity(.{ .definition = definitions.hits, .value = .{ .unsigned = self.hits } });
        samples.appendAssumeCapacity(.{ .definition = definitions.misses, .value = .{ .unsigned = self.misses } });
        if (self.entries) |entries| samples.appendAssumeCapacity(.{ .definition = definitions.entries, .value = .{ .unsigned = entries } });
        samples.appendAssumeCapacity(.{ .definition = definitions.duration, .value = .{ .histogram = .{
            .buckets = try scratch.dupe(u64, &self.lookup_duration.buckets),
            .count = self.lookup_duration.count,
            .sum = self.lookup_duration.sum,
        } } });
        return .{ .labels = labels, .samples = try scratch.dupe(sources.Sample, samples.items) };
    }
};

pub const State = struct {
    const Cells = struct {
        hits: metrics.Counter = .{},
        misses: metrics.Counter = .{},
        entries: std.atomic.Value(u64) = .init(0),
        duration: Duration = .{},
    };
    cells: if (enabled) Cells else void = if (enabled) .{} else {},

    pub inline fn observe(self: *State, hit: ?bool, elapsed: u64) void {
        if (enabled) {
            if (hit) |found| {
                if (found) self.cells.hits.add(1) else self.cells.misses.add(1);
            }
            self.cells.duration.observe(elapsed);
        }
    }

    pub inline fn setEntries(self: *State, count: u64) void {
        if (enabled) self.cells.entries.store(count, .monotonic);
    }

    pub inline fn entryCount(self: *const State) u64 {
        return if (enabled) self.cells.entries.load(.monotonic) else 0;
    }

    pub fn snapshot(self: *const State) Snapshot {
        if (!enabled) return .{ .hits = 0, .misses = 0, .entries = 0, .lookup_duration = .{} };
        return .{
            .hits = self.cells.hits.snapshot(),
            .misses = self.cells.misses.snapshot(),
            .entries = self.entryCount(),
            .lookup_duration = self.cells.duration.snapshot(),
        };
    }
};

/// The owner's context pointer is published after initialization. Scrapes
/// never instantiate a cache or inspect a live map or directory.
pub fn Source(comptime Owner: type, comptime Context: type, comptime key: []const u8, comptime tag: []const u8) type {
    return struct {
        const labels: []const sources.Label = &.{
            .{ .key = "cache_key", .value = key },
            .{ .key = "cache_type", .value = Context.id },
            .{ .key = "cache_owner", .value = tag },
        };

        pub fn bind(owner: *Owner) sources.Source {
            return .{ .owner = owner, .read = read, .identity = .{ .namespace = "kwatcher_cache", .labels = labels } };
        }

        fn read(ptr: *const anyopaque, scratch: std.mem.Allocator) std.mem.Allocator.Error!?sources.Group {
            const owner: *const Owner = @ptrCast(@alignCast(ptr));
            const ctx = owner.context.load(.acquire) orelse return null;
            const snapshot = if (@hasDecl(Context, "metricsSnapshot")) ctx.metricsSnapshot() else ctx.cacheMetrics().snapshot();
            return try snapshot.group(scratch, labels);
        }
    };
}
