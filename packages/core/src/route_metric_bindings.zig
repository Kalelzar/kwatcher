// This file is part of the kwatcher project.
// Copyright (C) 2025-2026 Borislav Atanasov
// SPDX-License-Identifier: GPL-3.0-only

const std = @import("std");

pub const enabled = @import("build_config").enable_metrics;

pub const Definition = struct {
    name: []const u8,
    help: []const u8,
    unit: []const u8,
    kind: enum { counter, gauge, histogram, summary },
    label: ?struct { name: []const u8, values: []const []const u8 } = null,
    upper_bounds: []const u64 = &.{},
};

pub const Counter = struct {
    pub const Value = u64;
    count: std.atomic.Value(u64) = .init(0),

    pub fn add(self: *Counter, count: u64) void {
        _ = self.count.fetchAdd(count, .monotonic);
    }

    pub fn snapshot(self: *const Counter) Value {
        return self.count.load(.monotonic);
    }
};

pub const Gauge = struct {
    pub const Value = f64;
    value: std.atomic.Value(f64) = .init(0),

    pub fn set(self: *Gauge, value: f64) void {
        self.value.store(value, .monotonic);
    }

    pub fn add(self: *Gauge, delta: f64) void {
        _ = self.value.fetchAdd(delta, .monotonic);
    }

    pub fn sub(self: *Gauge, delta: f64) void {
        self.add(-delta);
    }

    pub fn snapshot(self: *const Gauge) Value {
        return self.value.load(.monotonic);
    }
};

/// A summary with no precomputed quantiles. The count is cumulative; the sum
/// only behaves like a counter when observations are non-negative.
pub const Summary = struct {
    pub const Value = struct { count: u64, sum: f64 };
    count: Counter = .{},
    sum: std.atomic.Value(f64) = .init(0),

    pub fn observe(self: *Summary, value: f64) void {
        _ = self.sum.fetchAdd(value, .monotonic);
        self.count.add(1);
    }

    /// Independent reads; count and sum can reflect different instants.
    pub fn snapshot(self: *const Summary) Value {
        const count = self.count.snapshot();
        return .{ .count = count, .sum = self.sum.load(.monotonic) };
    }
};

pub fn Histogram(comptime bounds: []const u64) type {
    comptime {
        for (bounds, 0..) |bound, i| {
            if (i != 0 and bounds[i - 1] >= bound) @compileError("Histogram bounds must strictly increase");
        }
    }
    return struct {
        pub const Value = struct {
            /// Disjoint counts; bound i is inclusive, and the final slot is overflow.
            buckets: [bounds.len + 1]u64 = @splat(0),
            count: u64 = 0,
            sum: u64 = 0,
        };

        buckets: [bounds.len + 1]std.atomic.Value(u64) = @splat(.init(0)),
        sum: std.atomic.Value(u64) = .init(0),

        pub fn observe(self: *@This(), value: u64) void {
            const bucket = for (bounds, 0..) |bound, i| {
                if (value <= bound) break i;
            } else bounds.len;
            _ = self.sum.fetchAdd(value, .monotonic);
            _ = self.buckets[bucket].fetchAdd(1, .monotonic);
        }

        pub fn snapshot(self: *const @This()) Value {
            var sample: Value = .{};
            for (&sample.buckets, &self.buckets) |*count, *value| {
                count.* = value.load(.monotonic);
                sample.count +%= count.*;
            }
            // Count matches the returned buckets, but the independently loaded
            // sum can include observations in flight.
            sample.sum = self.sum.load(.monotonic);
            return sample;
        }
    };
}

/// Typed marker for the final route's metadata tuple. M supplies `definition`,
/// `State` (initializable via .{}, with Value and snapshot), and optionally
/// `invoke(state, io, next, args)`. Hooks run in metadata order, must call
/// next once and preserve its result, and compile out with metrics disabled.
/// A metric without invoke is recorded explicitly through its bound slot.
pub fn Entry(comptime M: type) type {
    return struct {
        pub const route_metric = M;
    };
}

pub fn Attach(comptime routes: []const type, comptime M: type) []const type {
    comptime {
        @setEvalBranchQuota(1000 + routes.len * 100);
        var result: [routes.len]type = undefined;
        for (routes, 0..) |R, i| {
            if (!@hasDecl(R, "supports_route_metrics") or !R.supports_route_metrics) {
                @compileError("Route '" ++ R.id ++ "' does not support route metrics");
            }
            result[i] = if (R.getMeta(Entry(M)) != null) R else R.withMeta(R.metadata ++ .{Entry(M){}});
        }
        const out = result;
        return &out;
    }
}

fn metricsFor(comptime R: type, comptime native: []const type) []const type {
    comptime {
        var types = native;
        if (@hasDecl(R, "metadata")) {
            for (R.metadata) |entry| {
                const T = @TypeOf(entry);
                if (@typeInfo(T) == .@"struct" and @hasDecl(T, "route_metric")) {
                    types = types ++ &[_]type{T.route_metric};
                }
            }
        }
        for (types, 0..) |M, i| {
            if (M.definition.label) |label| {
                if (@hasField(@import("metric_identity.zig").Labels, label.name)) {
                    @compileError("Metric '" ++ M.definition.name ++ "' uses reserved label '" ++ label.name ++ "'");
                }
            }
            for (types[0..i]) |Prev| {
                if (std.mem.eql(u8, Prev.definition.name, M.definition.name)) {
                    @compileError("Duplicate metric '" ++ M.definition.name ++ "' on route '" ++ R.id ++ "'");
                }
            }
        }
        return types;
    }
}

fn indexOf(comptime types: []const type, comptime M: type) usize {
    comptime {
        for (types, 0..) |T, i| {
            if (T == M) return i;
        }
        @compileError("Metric '" ++ M.definition.name ++ "' is not bound on this route");
    }
}

pub const Route = struct {
    driver_key: []const u8,
    route_id: []const u8,
    metrics: []const Definition,
};

fn Values(comptime types: []const type) type {
    var values: [types.len]type = undefined;
    for (types, 0..) |M, i| values[i] = M.State.Value;
    const ValueTuple = @Tuple(&values);
    return struct {
        route: Route,
        values: ValueTuple,

        pub fn get(self: @This(), comptime M: type) M.State.Value {
            return self.values[comptime indexOf(types, M)];
        }
    };
}

/// A driver owns one binding per mount. Route and metric slots are resolved at
/// comptime; only enabled, declared metrics have live state.
pub fn Bindings(comptime routes: []const type, comptime driver_key: []const u8, comptime native: []const type) type {
    @setEvalBranchQuota(1000 + routes.len * 300);
    const layout = comptime blk: {
        var types: [routes.len][]const type = undefined;
        var states: [routes.len]type = undefined;
        var snapshots: [routes.len]type = undefined;
        var descriptors: [routes.len]Route = undefined;
        for (routes, 0..) |R, i| {
            const metrics = metricsFor(R, native);
            var state_types: [metrics.len]type = undefined;
            var definitions: [metrics.len]Definition = undefined;
            for (metrics, 0..) |M, j| {
                state_types[j] = M.State;
                definitions[j] = M.definition;
            }
            const defs = definitions;
            types[i] = metrics;
            states[i] = @Tuple(&state_types);
            snapshots[i] = Values(metrics);
            descriptors[i] = .{ .driver_key = driver_key, .route_id = R.id, .metrics = &defs };
        }
        break :blk .{ .types = types, .state = @Tuple(&states), .snapshot = @Tuple(&snapshots), .catalog = descriptors };
    };

    return struct {
        const Self = @This();
        pub const Snapshot = layout.snapshot;
        pub const catalog = layout.catalog;

        state: if (enabled) layout.state else void = if (enabled) initialState() else {},

        fn initialState() layout.state {
            var state: layout.state = undefined;
            inline for (layout.types, 0..) |types, i| {
                inline for (types, 0..) |_, j| state[i][j] = .{};
            }
            return state;
        }

        pub inline fn slot(self: *Self, comptime route: usize, comptime M: type) *M.State {
            return &self.state[route][comptime indexOf(layout.types[route], M)];
        }

        pub inline fn call(self: *Self, comptime route: usize, io: std.Io, comptime handler: anytype, args: anytype) @TypeOf(@call(.auto, handler, args)) {
            if (!enabled) return @call(.auto, handler, args);
            return self.callAt(route, 0, io, handler, args);
        }

        inline fn callAt(self: *Self, comptime route: usize, comptime i: usize, io: std.Io, comptime handler: anytype, args: anytype) @TypeOf(@call(.auto, handler, args)) {
            const types = comptime layout.types[route];
            if (comptime i == types.len) return @call(.auto, handler, args);
            const M = types[i];
            if (comptime !@hasDecl(M, "invoke")) return self.callAt(route, i + 1, io, handler, args);
            const Args = @TypeOf(args);
            const Result = @TypeOf(@call(.auto, handler, args));
            const Next = struct {
                binding: *Self,
                io: std.Io,

                pub inline fn call(next: @This(), inner_args: Args) Result {
                    return next.binding.callAt(route, i + 1, next.io, handler, inner_args);
                }
            };
            return M.invoke(self.slot(route, M), io, Next{ .binding = self, .io = io }, args);
        }

        /// Non-destructive, typed samples in catalog order. This isn't an
        /// atomic cut across metrics or across all fields of a distribution.
        pub fn snapshot(self: *const Self) ?Snapshot {
            if (!enabled) return null;
            var samples: Snapshot = undefined;
            inline for (layout.types, 0..) |types, i| {
                samples[i].route = catalog[i];
                inline for (types, 0..) |_, j| samples[i].values[j] = self.state[i][j].snapshot();
            }
            return samples;
        }
    };
}

test "histogram includes exact bounds and overflow without draining" {
    var histogram: Histogram(&.{ 10, 100 }) = .{};
    histogram.observe(10);
    histogram.observe(11);
    histogram.observe(101);
    const sample = histogram.snapshot();
    try std.testing.expectEqual(@as(u64, 3), sample.count);
    try std.testing.expectEqual([_]u64{ 1, 1, 1 }, sample.buckets);
    try std.testing.expectEqual(@as(u64, 122), sample.sum);
    try std.testing.expectEqual(sample, histogram.snapshot());
}

test "gauge can be set and moved in either direction" {
    var gauge: Gauge = .{};
    try std.testing.expectEqual(@as(f64, 0), gauge.snapshot());
    gauge.set(-2.5);
    gauge.add(3);
    gauge.sub(1.25);
    try std.testing.expectEqual(@as(f64, -0.75), gauge.snapshot());
}

test "summary and gauge bind to the same route without sharing mount state" {
    const Work = struct {
        pub const definition: Definition = .{
            .name = "test_handler_work",
            .help = "Observed work per call.",
            .unit = "units",
            .kind = .summary,
        };
        pub const State = Summary;
    };
    const Pending = struct {
        pub const definition: Definition = .{
            .name = "test_pending_work",
            .help = "Currently pending work.",
            .unit = "units",
            .kind = .gauge,
        };
        pub const State = Gauge;
    };
    const R = struct {
        pub const id = "work";
        pub const metadata = .{ Entry(Work){}, Entry(Pending){} };
    };
    const Mount = Bindings(&.{R}, "action", &.{});
    var first: Mount = .{};
    const second: Mount = .{};
    try std.testing.expectEqual(.summary, Mount.catalog[0].metrics[0].kind);
    try std.testing.expectEqual(.gauge, Mount.catalog[0].metrics[1].kind);
    if (!enabled) {
        try std.testing.expectEqual(@as(usize, 0), @sizeOf(Mount));
        try std.testing.expectEqual(null, first.snapshot());
        return;
    }

    first.slot(0, Work).observe(1.5);
    first.slot(0, Work).observe(-0.25);
    first.slot(0, Pending).set(3);
    const samples = first.snapshot().?;
    try std.testing.expectEqual(Summary.Value{ .count = 2, .sum = 1.25 }, samples[0].get(Work));
    try std.testing.expectEqual(@as(f64, 3), samples[0].get(Pending));
    try std.testing.expectEqual(samples[0].values, first.snapshot().?[0].values);
    try std.testing.expectEqual(Summary.Value{ .count = 0, .sum = 0 }, second.snapshot().?[0].get(Work));
    try std.testing.expectEqual(@as(f64, 0), second.snapshot().?[0].get(Pending));
}
