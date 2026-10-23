//! No-op stand-in for `utils/metrics.zig`, selected when the build is
//! configured without `-Dmetrics`. The metrics module is deprecated (V1-era);
//! this keeps every public entry point callable so the rest of the framework
//! compiles without the `metrics` package in the dependency graph.
const std = @import("std");
const klib = @import("klib");
const mem = klib.mem;

const schema = @import("../schema_companion.zig");

pub fn deinitialize() void {}

pub fn setClientId(id: []const u8) void {
    _ = id;
}

pub fn initialize(
    allocator: std.mem.Allocator,
    io: std.Io,
    client_name: []const u8,
    client_version: []const u8,
    client_host: []const u8,
    comptime opts: anytype,
) !void {
    _ = allocator;
    _ = io;
    _ = client_name;
    _ = client_version;
    _ = client_host;
    _ = opts;
}

pub fn publish(queue: []const u8, exchange: []const u8) !void {
    _ = queue;
    _ = exchange;
}

pub fn consume(queue: []const u8) !void {
    _ = queue;
}

pub fn resetCycle() !void {}

pub fn latency(action: []const u8, value: i64) !void {
    _ = action;
    _ = value;
}

pub fn ack(queue: []const u8) !void {
    _ = queue;
}

pub fn reject(queue: []const u8) !void {
    _ = queue;
}

pub fn addChannel() !void {}

pub fn addQueue() !void {}

pub fn publishError(queue: []const u8, exchange: []const u8) !void {
    _ = queue;
    _ = exchange;
}

pub fn consumeError(queue: []const u8) !void {
    _ = queue;
}

pub fn cycle(timestamp_us: u64) !void {
    _ = timestamp_us;
}

pub fn publishQueue(queue: []const u8, exchange: []const u8) !void {
    _ = queue;
    _ = exchange;
}

pub fn consumeQueue(queue: []const u8) !void {
    _ = queue;
}

pub fn alloc(size: usize) void {
    _ = size;
}

pub fn free(size: usize) void {
    _ = size;
}

pub fn cacheHit(cache: []const u8, cache_type: []const u8) !void {
    _ = cache;
    _ = cache_type;
}

pub fn cacheMiss(cache: []const u8, cache_type: []const u8) !void {
    _ = cache;
    _ = cache_type;
}

pub fn cacheGrow(cache: []const u8, cache_type: []const u8) !void {
    _ = cache;
    _ = cache_type;
}

pub fn cacheShrink(cache: []const u8, cache_type: []const u8) !void {
    _ = cache;
    _ = cache_type;
}

pub fn write(writer: *std.Io.Writer) !void {
    _ = writer;
}

pub fn v1(io: std.Io, arena_allocator: std.mem.Allocator, client_info: schema.Client.V1, user_info: schema.User.V1) !schema.Metrics.V1() {
    _ = io;
    _ = arena_allocator;
    return .{
        .timestamp = 0,
        .client = client_info,
        .user = user_info,
        .metrics = "",
    };
}

pub const shim: mem.MemMetricsShim = .{
    .free = &free,
    .alloc = &alloc,
};

pub fn instrumentAllocator(allocator: std.mem.Allocator) mem.InstrumentedAllocator {
    return mem.InstrumentedAllocator.init(allocator, shim);
}

pub fn recordingCreated() !void {}

pub fn recordingReplayed() !void {}

pub fn recordingFailure() !void {}

pub fn replayFailure() !void {}

pub fn replayResumption() !void {}

pub fn recordingFileSize(size_bytes: u64) !void {
    _ = size_bytes;
}

pub fn replayDuration(duration_us: u64) !void {
    _ = duration_us;
}

pub fn recordedOperation(operation: []const u8) !void {
    _ = operation;
}
