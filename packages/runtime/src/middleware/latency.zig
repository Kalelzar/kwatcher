// This file is part of the kwatcher project.
// Copyright (C) 2025-2026 Borislav Atanasov
// SPDX-License-Identifier: GPL-3.0-only

const std = @import("std");
const metrics = @import("kw-core").route_metrics;

pub const HandlerDuration = struct {
    pub const definition: metrics.Definition = .{
        .name = "kwatcher_route_handler_duration_nanoseconds",
        .help = "Time spent invoking a route handler, including handlers that return errors.",
        .kind = .histogram,
        .unit = "nanoseconds",
        .upper_bounds = &.{
            10 * std.time.ns_per_us,
            100 * std.time.ns_per_us,
            1 * std.time.ns_per_ms,
            5 * std.time.ns_per_ms,
            10 * std.time.ns_per_ms,
            50 * std.time.ns_per_ms,
            100 * std.time.ns_per_ms,
            500 * std.time.ns_per_ms,
            1 * std.time.ns_per_s,
            5 * std.time.ns_per_s,
        },
    };
    pub const State = metrics.Histogram(definition.upper_bounds);

    pub fn invoke(state: *State, io: std.Io, next: anytype, args: anytype) @TypeOf(next.call(args)) {
        const start = std.Io.Clock.awake.now(io);
        defer {
            const elapsed = start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
            state.observe(@intCast(std.math.clamp(elapsed, 0, std.math.maxInt(u64))));
        }
        return next.call(args);
    }
};

pub fn WithLatency(comptime routes: []const type) []const type {
    return metrics.Attach(routes, HandlerDuration);
}

test "handler latency composes with downstream metrics and preserves function-pointer errors" {
    const TestRoute = struct {
        fn WithMeta(comptime entries: anytype) type {
            return struct {
                pub const id = "probe";
                pub const supports_route_metrics = true;
                pub const metadata = entries;
                pub const withMeta = WithMeta;

                pub fn getMeta(comptime T: type) ?T {
                    inline for (metadata) |entry| {
                        if (@TypeOf(entry) == T) return entry;
                    }
                    return null;
                }
            };
        }

        fn invoke(fail: bool) error{Expected}!u64 {
            if (fail) return error.Expected;
            return 42;
        }
    };
    const Failures = struct {
        pub const definition: metrics.Definition = .{
            .name = "test_handler_errors_total",
            .help = "Test handler errors.",
            .kind = .counter,
            .unit = "errors",
        };
        pub const State = metrics.Counter;

        pub fn invoke(state: *State, _: std.Io, next: anytype, args: anytype) @TypeOf(next.call(args)) {
            errdefer state.add(1);
            return next.call(args);
        }
    };
    const Routes = comptime WithLatency(metrics.Attach(&.{TestRoute.WithMeta(.{})}, Failures));
    const Binding = metrics.Bindings(Routes, "test", &.{});
    var binding: Binding = .{};
    try std.testing.expectEqualStrings(Failures.definition.name, Binding.catalog[0].metrics[0].name);
    try std.testing.expectEqualStrings(HandlerDuration.definition.name, Binding.catalog[0].metrics[1].name);
    try std.testing.expectEqual(@as(u64, 42), try binding.call(0, std.testing.io, &TestRoute.invoke, .{false}));
    try std.testing.expectError(error.Expected, binding.call(0, std.testing.io, &TestRoute.invoke, .{true}));
    if (metrics.enabled) {
        const samples = binding.snapshot().?;
        try std.testing.expectEqual(@as(u64, 2), samples[0].get(HandlerDuration).count);
        try std.testing.expectEqual(@as(u64, 1), samples[0].get(Failures));
    } else {
        try std.testing.expectEqual(null, binding.snapshot());
    }
}
