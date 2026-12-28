// This file is part of the kwatcher project.
// Copyright (C) 2025-2026 Borislav Atanasov
// SPDX-License-Identifier: GPL-3.0-only

const std = @import("std");
const shared_metrics = @import("kw-core").route_metrics;

pub const StatusClass = enum {
    @"1xx",
    @"2xx",
    @"3xx",
    @"4xx",
    @"5xx",
    other,

    pub fn fromStatus(status: u16) StatusClass {
        return switch (status / 100) {
            1 => .@"1xx",
            2 => .@"2xx",
            3 => .@"3xx",
            4 => .@"4xx",
            5 => .@"5xx",
            else => .other,
        };
    }
};

const classes = std.enums.values(StatusClass);

pub const Responses = struct {
    pub const definition: shared_metrics.Definition = .{
        .name = "kwatcher_http_route_responses_total",
        .help = "Matched HTTP route responses prepared by the driver, before transport.",
        .kind = .counter,
        .unit = "responses",
        .label = .{ .name = "status_class", .values = &class_names },
    };
    pub const State = ResponseState;
};

const class_names = blk: {
    var names: [classes.len][]const u8 = undefined;
    for (classes, 0..) |class, i| names[i] = @tagName(class);
    break :blk names;
};

pub const ResponseCounts = struct {
    counts: [classes.len]u64 = @splat(0),

    pub fn get(self: ResponseCounts, class: StatusClass) u64 {
        return self.counts[@backingInt(class)];
    }
};

const ResponseState = struct {
    pub const Value = ResponseCounts;
    responses: [classes.len]std.atomic.Value(u64) = @splat(.init(0)),

    pub fn record(self: *ResponseState, class: StatusClass) void {
        _ = self.responses[@backingInt(class)].fetchAdd(1, .monotonic);
    }

    pub fn snapshot(self: *const ResponseState) Value {
        var counts: ResponseCounts = .{};
        for (&counts.counts, &self.responses) |*count, *value| count.* = value.load(.monotonic);
        return counts;
    }
};
