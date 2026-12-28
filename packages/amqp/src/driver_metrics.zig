// This file is part of the kwatcher project.
// Copyright (C) 2025-2026 Borislav Atanasov
// SPDX-License-Identifier: GPL-3.0-only

const std = @import("std");
const metrics = @import("kw-core").route_metrics;
const Ops = @import("recording/ops.zig").Ops;
pub const enabled = metrics.enabled;

pub const Counter = enum {
    publish_errors,
    broker_publishes,
    broker_publish_errors,
    returned,
    delivered,
    admitted,
    acked,
    rejected,
    ack_errors,
    reject_errors,
    consume_errors,
    channels_opened,
    channels_closed,
    exchanges_declared,
    queues_declared,
    consumer_bindings,
    consumer_unbindings,
    redelivered,
    admission_failures,
    consumer_routes_completed,
    consumer_route_errors,
    consumer_routes_canceled,
    recordings_created,
    recording_failures,
    recordings_replayed,
    replay_failures,
    replay_resumptions,

    pub fn definition(comptime self: Counter) metrics.Definition {
        return .{
            .name = "kwatcher_amqp_" ++ @tagName(self) ++ "_total",
            .kind = .counter,
            .unit = "operations",
            .help = switch (self) {
                .publish_errors => "Publish calls that returned an error from the configured client.",
                .broker_publish_errors => "Failed publish calls on the broker transport client, including replay attempts.",
                .broker_publishes => "Successful sends through the broker transport, including replays; not broker confirmations.",
                .returned => "Unrouted returns observed by this driver.",
                .delivered => "Incoming deliveries observed before event queue admission.",
                .redelivered => "Incoming deliveries marked as redeliveries by the broker.",
                .admission_failures => "Incoming deliveries not admitted to the event queue.",
                .consumer_routes_completed => "Successful consume, provide and reply route calls after input decoding, before any reply publish.",
                .consumer_route_errors => "Consume, provide and reply route calls returning errors other than cancellation; excludes input decoding and reply publish.",
                .consumer_routes_canceled => "Consume, provide and reply route calls returning cancellation, including declined replies.",
                .admitted => "Incoming deliveries admitted to the event queue.",
                .acked => "Acknowledgements successfully sent through the broker transport, not handler success.",
                .rejected => "Rejects successfully sent through the broker transport, including requeue requests.",
                .ack_errors => "Failed acknowledgement calls on the broker transport client.",
                .reject_errors => "Failed reject calls on the broker transport client.",
                .consume_errors => "Errors polling the transport for deliveries, excluding empty polls.",
                .channels_opened => "Channels opened and installed on broker connections.",
                .channels_closed => "Channels explicitly closed on broker connections.",
                .exchanges_declared => "Successful exchange declarations on the broker, including repeat declarations.",
                .consumer_unbindings => "Successful broker consumer unbindings.",
                .queues_declared => "Successful queue declarations on the broker, including repeat declarations.",
                .consumer_bindings => "Successful broker consumer bindings, including rebinds.",
                .recordings_created => "Durable recording files initialized and flushed.",
                .recording_failures => "Failed recording initialization, write or finalization operations.",
                .recordings_replayed => "Recording files successfully replayed.",
                .replay_failures => "Failed attempts to replay claimed files, including disconnects and quarantined files.",
                .replay_resumptions => "Replay attempts using a nonzero checkpoint.",
            },
        };
    }
};
const counter_count = std.enums.values(Counter).len;
const op_count = std.enums.values(Ops).len;

pub const Snapshot = struct {
    publishes_accepted: u64,
    counters: [counter_count]u64,
    recorded_operations: [op_count]u64,
    replayed_operations: [op_count]u64,
    active_recording_bytes: u64,
    last_replay_duration_nanoseconds: u64,

    pub const definitions = .{
        .publishes_accepted = metrics.Definition{
            .name = "kwatcher_amqp_publish_accepted_total",
            .help = "Publish calls that returned success from the configured AMQP client; does not imply broker delivery or durable recording.",
            .kind = .counter,
            .unit = "messages",
        },
        .recorded_operations = metrics.Definition{
            .name = "kwatcher_amqp_recorded_operations_total",
            .help = "Operations successfully flushed to durable recording files.",
            .kind = .counter,
            .unit = "operations",
            .label = .{ .name = "operation", .values = &operation_names },
        },
        .replayed_operations = metrics.Definition{
            .name = "kwatcher_amqp_replayed_operations_total",
            .help = "Operations successfully executed during replay, including topology rebuilt on resume; excludes skipped publishes.",
            .kind = .counter,
            .unit = "operations",
            .label = .{ .name = "operation", .values = &operation_names },
        },
        .active_recording_bytes = metrics.Definition{
            .name = "kwatcher_amqp_active_recording_bytes",
            .help = "Sum of flushed bytes in all active recording files for this driver.",
            .kind = .gauge,
            .unit = "bytes",
        },
        .last_replay_duration_nanoseconds = metrics.Definition{
            .name = "kwatcher_amqp_last_replay_duration_nanoseconds",
            .help = "Duration of the last successful file replay on this driver.",
            .kind = .gauge,
            .unit = "nanoseconds",
        },
    };

    pub fn get(self: Snapshot, kind: Counter) u64 {
        return self.counters[@backingInt(kind)];
    }
};

const operation_names = blk: {
    var names: [op_count][]const u8 = undefined;
    for (std.enums.values(Ops), 0..) |op, i| names[i] = @tagName(op);
    break :blk names;
};

pub const State = struct {
    const Cells = struct {
        publishes_accepted: metrics.Counter = .{},
        counters: [counter_count]metrics.Counter = @splat(.{}),
        recorded_operations: [op_count]metrics.Counter = @splat(.{}),
        replayed_operations: [op_count]metrics.Counter = @splat(.{}),
        active_recording_bytes: std.atomic.Value(u64) = .init(0),
        replay_duration: std.atomic.Value(u64) = .init(0),
    };
    cells: if (enabled) Cells else void = if (enabled) .{} else {},

    pub inline fn increment(self: *State, kind: Counter) void {
        if (enabled) self.cells.counters[@backingInt(kind)].add(1);
    }

    pub inline fn count(self: ?*State, kind: Counter) void {
        if (enabled) if (self) |state| state.increment(kind);
    }

    pub inline fn recordOperation(self: ?*State, op: Ops) void {
        if (enabled) if (self) |state| state.cells.recorded_operations[@backingInt(op)].add(1);
    }

    pub inline fn replayOperation(self: ?*State, op: Ops) void {
        if (enabled) if (self) |state| state.cells.replayed_operations[@backingInt(op)].add(1);
    }

    pub inline fn replaceRecordingBytes(self: *State, before: u64, after: u64) void {
        if (enabled) _ = self.cells.active_recording_bytes.fetchAdd(after -% before, .monotonic);
    }

    pub inline fn replayCompleted(self: *State, elapsed_ns: u64) void {
        if (enabled) self.cells.replay_duration.store(elapsed_ns, .monotonic);
    }

    pub inline fn publishAccepted(self: *State) void {
        if (enabled) self.cells.publishes_accepted.add(1);
    }

    pub fn snapshot(self: *const State) ?Snapshot {
        if (!enabled) return null;
        var result: Snapshot = .{
            .publishes_accepted = self.cells.publishes_accepted.snapshot(),
            .counters = undefined,
            .recorded_operations = undefined,
            .replayed_operations = undefined,
            .active_recording_bytes = self.cells.active_recording_bytes.load(.monotonic),
            .last_replay_duration_nanoseconds = self.cells.replay_duration.load(.monotonic),
        };
        for (&result.counters, &self.cells.counters) |*value, *cell| value.* = cell.snapshot();
        for (&result.recorded_operations, &self.cells.recorded_operations) |*value, *cell| value.* = cell.snapshot();
        for (&result.replayed_operations, &self.cells.replayed_operations) |*value, *cell| value.* = cell.snapshot();
        return result;
    }
};
