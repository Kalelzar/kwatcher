//! Queue benchmark: `core.queue.StaticStrictWith` at three knob settings,
//! `std.Io.Queue` (mutex + per-waiter conditions) and `core.queue.StaticLenient`
//! (mutex + Io.Semaphore, clobbering push).
//!
//!     zig build-exe packages/core/src/queue_bench.zig -OReleaseFast -femit-bin=queue_bench
//!     ./queue_bench [scenario]      scenario: all | matrix | capacity | opmode | steady | wake | cancel
//!
//! Every run checks that the sum of sequence numbers matches (no loss, no
//! duplication). Latency is enqueue->dequeue on the `.awake` clock.
const std = @import("std");
const Io = std.Io;
var skip_lenient = false;
const queue = @import("utils/queue.zig");

fn Item(comptime payload: usize) type {
    return extern struct {
        seq: u64,
        ts: i64,
        pad: [payload]u8 = undefined,
        pub const sentinel: u64 = std.math.maxInt(u64);
    };
}

// ---------------------------------------------------------------- adapters

fn Strict(comptime T: type, comptime o: queue.StrictOptions, comptime label: []const u8) type {
    return struct {
        q: queue.StaticStrictWith(T, o),
        buf: []T,
        occ: []u32,
        pub const name = label;
        pub const has_timed = true;
        pub fn init(gpa: std.mem.Allocator, cap: usize) !@This() {
            const buf = try gpa.alloc(T, cap);
            const occ = try gpa.alloc(u32, cap);
            return .{ .q = .init(buf, occ), .buf = buf, .occ = occ };
        }
        pub fn deinit(self: *@This(), gpa: std.mem.Allocator) void {
            gpa.free(self.buf);
            gpa.free(self.occ);
        }
        pub fn push(self: *@This(), io: Io, v: T) !void {
            _ = try self.q.push(io, v);
        }
        pub fn tryPush(self: *@This(), io: Io, v: T, ns: u64) !bool {
            _ = self.q.tryPush(io, v, ns) catch |e| switch (e) {
                error.WouldBlock => return false,
                else => return e,
            };
            return true;
        }
        pub fn pop(self: *@This(), io: Io) !?T {
            return try self.q.pop(io);
        }
        pub fn tryPop(self: *@This(), io: Io, ns: u64) ?T {
            return self.q.tryPop(io, ns);
        }
    };
}

fn IoQ(comptime T: type) type {
    return struct {
        q: Io.Queue(T),
        buf: []T,
        pub const name = "Io.Queue";
        pub const has_timed = false;
        pub fn init(gpa: std.mem.Allocator, cap: usize) !@This() {
            const buf = try gpa.alloc(T, cap);
            return .{ .q = .init(buf), .buf = buf };
        }
        pub fn deinit(self: *@This(), gpa: std.mem.Allocator) void {
            gpa.free(self.buf);
        }
        pub fn push(self: *@This(), io: Io, v: T) !void {
            try self.q.putOne(io, v);
        }
        pub fn tryPush(_: *@This(), _: Io, _: T, _: u64) !bool {
            return error.Unsupported;
        }
        pub fn pop(self: *@This(), io: Io) !?T {
            return try self.q.getOne(io);
        }
        pub fn tryPop(_: *@This(), _: Io, _: u64) ?T {
            return null;
        }
    };
}

fn Lenient(comptime T: type) type {
    return struct {
        q: queue.StaticLenient(T),
        buf: []T,
        pub const name = "StaticLenient";
        pub const has_timed = false;
        pub fn init(gpa: std.mem.Allocator, cap: usize) !@This() {
            _ = gpa;
            _ = cap;
            return .{ .q = undefined, .buf = &.{} };
        }
        pub fn initIo(self: *@This(), io: Io, gpa: std.mem.Allocator, cap: usize) !void {
            self.buf = try gpa.alloc(T, cap);
            self.q = .init(io, self.buf);
        }
        pub fn deinit(self: *@This(), gpa: std.mem.Allocator) void {
            gpa.free(self.buf);
        }
        /// No blocking push exists: spin on `pushNoClobber`, backing off to a
        /// 1us sleep after a few spins (the clobbering `push` would lose items).
        pub fn push(self: *@This(), io: Io, v: T) !void {
            var spins: u32 = 0;
            while (true) {
                self.q.pushNoClobber(v) catch {
                    spins += 1;
                    if (spins < 64) {
                        std.atomic.spinLoopHint();
                    } else {
                        try io.sleep(.fromNanoseconds(1000), .awake);
                    }
                    continue;
                };
                return;
            }
        }
        pub fn tryPush(_: *@This(), _: Io, _: T, _: u64) !bool {
            return error.Unsupported;
        }
        pub fn pop(self: *@This(), _: Io) !?T {
            return self.q.pop(); // null = spurious wake, caller retries
        }
        pub fn tryPop(self: *@This(), _: Io, _: u64) ?T {
            return self.q.drain();
        }
    };
}

// ---------------------------------------------------------------- harness

fn nowNs(io: Io) i64 {
    return @intCast(Io.Clock.awake.now(io).toNanoseconds());
}

fn cpuNs() u64 {
    var ru: std.os.linux.rusage = undefined;
    _ = std.os.linux.getrusage(std.os.linux.rusage.SELF, &ru);
    const u: u64 = @intCast(ru.utime.sec * 1_000_000 + ru.utime.usec);
    const s: u64 = @intCast(ru.stime.sec * 1_000_000 + ru.stime.usec);
    return (u + s) * 1000;
}

const Samples = struct {
    const cap = 65536;
    buf: [cap]u32 = undefined,
    len: usize = 0,
    every: u32 = 1,
    tick: u32 = 0,
    fn add(s: *Samples, ns: i64) void {
        s.tick +%= 1;
        if (s.tick % s.every != 0) return;
        if (s.len == cap) return;
        s.buf[s.len] = @intCast(@min(ns, std.math.maxInt(u32)));
        s.len += 1;
    }
};

const Stats = struct {
    ops: u64,
    wall_ns: u64,
    cpu_ns: u64,
    p50: u32,
    p99: u32,
    p999: u32,
    max: u32,
    per_consumer: [64]u64,
    consumers: usize,
    ok: bool,
    timeouts: u64,
};

const Config = struct {
    producers: usize,
    consumers: usize,
    capacity: usize,
    ops_per_producer: u64,
    burst: u64 = 0, // 0 = continuous; else items per burst
    burst_gap_ns: u64 = 0,
    consumer_work_ns: u64 = 0,
    producer_gap_ns: u64 = 0, // sleep between single items (wake test)
    timed_push_ns: u64 = 0, // >0: producers use tryPush with this timeout, retrying
};

fn spinFor(io: Io, ns: u64) void {
    if (ns == 0) return;
    const t0 = nowNs(io);
    while (nowNs(io) - t0 < @as(i64, @intCast(ns))) std.atomic.spinLoopHint();
}

fn run(comptime A: type, comptime T: type, io: Io, gpa: std.mem.Allocator, cfg: Config) !Stats {
    var a = try A.init(gpa, cfg.capacity);
    if (@hasDecl(A, "initIo")) try a.initIo(io, gpa, cfg.capacity);
    defer a.deinit(gpa);

    const Shared = struct {
        a: *A,
        cfg: Config,
        sums: [64]u64 = @splat(0),
        counts: [64]u64 = @splat(0),
        samples: []Samples,
        timeouts: std.atomic.Value(u64) = .init(0),
        fail: std.atomic.Value(bool) = .init(false),

        fn producer(s: *@This(), io_: Io, id: usize) void {
            const c = s.cfg;
            var i: u64 = 0;
            var in_burst: u64 = 0;
            while (i < c.ops_per_producer) : (i += 1) {
                const item: T = .{ .seq = id * c.ops_per_producer + i + 1, .ts = nowNs(io_) };
                if (c.timed_push_ns != 0) {
                    while (true) {
                        const ok = s.a.tryPush(io_, item, c.timed_push_ns) catch {
                            s.fail.store(true, .release);
                            return;
                        };
                        if (ok) break;
                        _ = s.timeouts.fetchAdd(1, .monotonic);
                    }
                } else {
                    s.a.push(io_, item) catch {
                        s.fail.store(true, .release);
                        return;
                    };
                }
                if (c.producer_gap_ns != 0) io_.sleep(.fromNanoseconds(@intCast(c.producer_gap_ns)), .awake) catch return;
                if (c.burst != 0) {
                    in_burst += 1;
                    if (in_burst == c.burst) {
                        in_burst = 0;
                        io_.sleep(.fromNanoseconds(@intCast(c.burst_gap_ns)), .awake) catch return;
                    }
                }
            }
        }

        fn consumer(s: *@This(), io_: Io, id: usize) void {
            var sum: u64 = 0;
            var n: u64 = 0;
            while (true) {
                const maybe = s.a.pop(io_) catch {
                    s.fail.store(true, .release);
                    break;
                };
                const item = maybe orelse continue;
                if (item.seq == T.sentinel) break;
                s.samples[id].add(nowNs(io_) - item.ts);
                sum +%= item.seq;
                n += 1;
                spinFor(io_, s.cfg.consumer_work_ns);
            }
            s.sums[id] = sum;
            s.counts[id] = n;
        }
    };

    const samples = try gpa.alloc(Samples, cfg.consumers);
    defer gpa.free(samples);
    const total_ops = cfg.ops_per_producer * cfg.producers;
    for (samples) |*smp| smp.* = .{ .every = @intCast(@max(1, total_ops / cfg.consumers / Samples.cap)) };
    var sh: Shared = .{ .a = &a, .cfg = cfg, .samples = samples };

    const cpu0 = cpuNs();
    const t0 = nowNs(io);
    var consumers: Io.Group = .init;
    var producers: Io.Group = .init;
    for (0..cfg.consumers) |i| try consumers.concurrent(io, Shared.consumer, .{ &sh, io, i });
    for (0..cfg.producers) |i| try producers.concurrent(io, Shared.producer, .{ &sh, io, i });
    try producers.await(io);
    const t_prod = nowNs(io);
    for (0..cfg.consumers) |_| try a.push(io, .{ .seq = T.sentinel, .ts = 0 });
    try consumers.await(io);
    const t1 = nowNs(io);
    const cpu1 = cpuNs();

    var sum: u64 = 0;
    var cnt: u64 = 0;
    for (0..cfg.consumers) |i| {
        sum +%= sh.sums[i];
        cnt += sh.counts[i];
    }
    // sum of 1..N over all producers' id-offset ranges
    var expected: u64 = 0;
    for (0..cfg.producers) |id| {
        const base: u64 = id * cfg.ops_per_producer;
        var k: u64 = 1;
        while (k <= cfg.ops_per_producer) : (k += 1) expected +%= base + k;
    }
    // merge samples
    var all: std.ArrayList(u32) = .empty;
    defer all.deinit(gpa);
    for (samples) |*smp| try all.appendSlice(gpa, smp.buf[0..smp.len]);
    std.mem.sort(u32, all.items, {}, std.sort.asc(u32));
    const pct = struct {
        fn at(items: []const u32, p: f64) u32 {
            if (items.len == 0) return 0;
            const idx: usize = @intFromFloat(@as(f64, @floatFromInt(items.len - 1)) * p);
            return items[idx];
        }
    };
    _ = t_prod;
    return .{
        .ops = cnt,
        .wall_ns = @intCast(t1 - t0),
        .cpu_ns = cpu1 - cpu0,
        .p50 = pct.at(all.items, 0.50),
        .p99 = pct.at(all.items, 0.99),
        .p999 = pct.at(all.items, 0.999),
        .max = if (all.items.len == 0) 0 else all.items[all.items.len - 1],
        .per_consumer = sh.counts,
        .consumers = cfg.consumers,
        .ok = !sh.fail.load(.acquire) and cnt == total_ops and sum == expected,
        .timeouts = sh.timeouts.load(.monotonic),
    };
}

fn report(label: []const u8, impl: []const u8, cfg: Config, st: Stats) void {
    const secs = @as(f64, @floatFromInt(st.wall_ns)) / 1e9;
    const mops = @as(f64, @floatFromInt(st.ops)) / secs / 1e6;
    const cpu_per_op = if (st.ops == 0) 0 else @as(f64, @floatFromInt(st.cpu_ns)) / @as(f64, @floatFromInt(st.ops));
    var fair_min: u64 = std.math.maxInt(u64);
    var fair_max: u64 = 0;
    for (st.per_consumer[0..st.consumers]) |c| {
        fair_min = @min(fair_min, c);
        fair_max = @max(fair_max, c);
    }
    std.debug.print(
        "{s:<9} {s:<13} P={d:<2} C={d:<2} cap={d:<6} {d:>7.2} Mops/s  p50={d:>7} p99={d:>8} p999={d:>8} max={d:>9} ns  cpu/op={d:>6.0} ns  fair={d}..{d}{s}{s}\n",
        .{
            label,      impl,     cfg.producers, cfg.consumers,                               cfg.capacity,
            mops,       st.p50,   st.p99,        st.p999,                                     st.max,
            cpu_per_op, fair_min, fair_max,      if (st.timeouts != 0) "  timeouts=" else "", if (st.timeouts != 0) "*" else "",
        },
    );
    if (st.timeouts != 0) std.debug.print("          ({d} tryPush timeouts)\n", .{st.timeouts});
    if (!st.ok) std.debug.print("          !!! CORRECTNESS CHECK FAILED (ops={d})\n", .{st.ops});
}

fn scenarioAll(comptime T: type, io: Io, gpa: std.mem.Allocator, label: []const u8, cfg: Config) !void {
    const S = Strict(T, .{}, "Strict(default)");
    const S0 = Strict(T, .{ .consumer_spin = 0, .lazy_wake = false }, "Strict(nospin,eager)");
    const S256 = Strict(T, .{ .consumer_spin = 256 }, "Strict(cspin256)");
    const Q = IoQ(T);
    const L = Lenient(T);
    report(label, S.name, cfg, try run(S, T, io, gpa, cfg));
    report(label, S0.name, cfg, try run(S0, T, io, gpa, cfg));
    report(label, S256.name, cfg, try run(S256, T, io, gpa, cfg));
    report(label, Q.name, cfg, try run(Q, T, io, gpa, cfg));
    if (!skip_lenient) report(label, L.name, cfg, try run(L, T, io, gpa, cfg));
}

fn cancelTest(comptime A: type, io: Io, gpa: std.mem.Allocator) !void {
    var a = try A.init(gpa, 16);
    if (@hasDecl(A, "initIo")) try a.initIo(io, gpa, 16);
    defer a.deinit(gpa);
    const Ctx = struct {
        a: *A,
        outcome: []const u8 = "still blocked",
        fn blockedPop(c: *@This(), io_: Io) void {
            const r = c.a.pop(io_);
            if (r) |v| {
                c.outcome = if (v == null) "returned null" else "returned item";
            } else |e| {
                c.outcome = if (e == error.Canceled) "error.Canceled" else "other error";
            }
        }
    };
    var ctx: Ctx = .{ .a = &a };
    var g: Io.Group = .init;
    try g.concurrent(io, Ctx.blockedPop, .{ &ctx, io });
    try io.sleep(.fromMilliseconds(20), .awake);
    const t0 = nowNs(io);
    g.cancel(io);
    const dt = nowNs(io) - t0;
    std.debug.print("cancel    {s:<13} blocked pop after group.cancel: {s} ({d} us)\n", .{ A.name, ctx.outcome, @divTrunc(dt, 1000) });
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const which: []const u8 = if (args.len > 1) args[1] else "all";
    std.debug.print("sizes: StaticStrict(Event)={d}B Io.Queue(Event)={d}B StaticLenient(Event)={d}B (plus buffer; strict adds 4B/slot)\n", .{ @sizeOf(queue.StaticStrict(Item(304))), @sizeOf(Io.Queue(Item(304))), @sizeOf(queue.StaticLenient(Item(304))) });
    skip_lenient = args.len > 2 and std.mem.eql(u8, args[2], "nolenient");
    const all = std.mem.eql(u8, which, "all");
    const Small = Item(48); // 64-byte item
    const Event = Item(304); // 320-byte item, ~a runtime Event

    if (all or std.mem.eql(u8, which, "matrix")) {
        std.debug.print("== throughput matrix, 64B items, continuous producers, 2M items/run\n", .{});
        const grid = [_][2]usize{ .{ 1, 1 }, .{ 4, 2 }, .{ 16, 2 }, .{ 32, 2 }, .{ 16, 16 } };
        for (grid) |pc| {
            try scenarioAll(Small, io, gpa, "matrix", .{ .producers = pc[0], .consumers = pc[1], .capacity = 1024, .ops_per_producer = 2_000_000 / pc[0] });
        }
    }
    if (all or std.mem.eql(u8, which, "capacity")) {
        std.debug.print("== capacity sweep, 32 producers / 2 consumers, 64B items\n", .{});
        for ([_]usize{ 64, 1024, 65536 }) |cap| {
            try scenarioAll(Small, io, gpa, "capacity", .{ .producers = 32, .consumers = 2, .capacity = cap, .ops_per_producer = 50_000 });
        }
    }
    if (all or std.mem.eql(u8, which, "opmode")) {
        std.debug.print("== operating mode: 32 bursty producers (64-item bursts, 500us gaps), 2 consumers with 2us work, 320B items, cap 4096\n", .{});
        try scenarioAll(Event, io, gpa, "opmode", .{ .producers = 32, .consumers = 2, .capacity = 4096, .ops_per_producer = 20_000, .burst = 64, .burst_gap_ns = 500_000, .consumer_work_ns = 2_000 });
        std.debug.print("== operating mode with timed pushes (tryPush 1ms, retry), StaticStrict only\n", .{});
        const timed_cfg: Config = .{ .producers = 32, .consumers = 2, .capacity = 4096, .ops_per_producer = 20_000, .burst = 64, .burst_gap_ns = 500_000, .consumer_work_ns = 2_000, .timed_push_ns = 1_000_000 };
        report("opmode", "Strict(default)", timed_cfg, try run(Strict(Event, .{}, "Strict(default)"), Event, io, gpa, timed_cfg));
        std.debug.print("== overload: 32 continuous producers, 2 consumers with 2us work, 320B items, cap 4096 (backpressure)\n", .{});
        try scenarioAll(Event, io, gpa, "overload", .{ .producers = 32, .consumers = 2, .capacity = 4096, .ops_per_producer = 20_000, .consumer_work_ns = 2_000 });
    }
    if (all or std.mem.eql(u8, which, "steady")) {
        std.debug.print("== steady state (unsaturated): 32 producers, one 320B item per 100us each (~320k/s offered), 2 consumers with 1us work, cap 1024\n", .{});
        try scenarioAll(Event, io, gpa, "steady", .{ .producers = 32, .consumers = 2, .capacity = 1024, .ops_per_producer = 10_000, .producer_gap_ns = 100_000, .consumer_work_ns = 1_000 });
        std.debug.print("== steady state, lighter: 8 producers, one item per 50us each (~160k/s), 2 consumers, cap 1024\n", .{});
        try scenarioAll(Event, io, gpa, "steady", .{ .producers = 8, .consumers = 2, .capacity = 1024, .ops_per_producer = 20_000, .producer_gap_ns = 50_000, .consumer_work_ns = 1_000 });
    }
    if (all or std.mem.eql(u8, which, "stress")) {
        std.debug.print("== stress: tiny rings, every item accounted (hang = livelock, mismatch = dup/loss)\n", .{});
        const cases = [_][3]usize{ .{ 2, 2, 4 }, .{ 8, 8, 4 }, .{ 16, 4, 8 }, .{ 4, 16, 8 }, .{ 32, 32, 16 } };
        for (cases) |c| {
            try scenarioAll(Small, io, gpa, "stress", .{ .producers = c[0], .consumers = c[1], .capacity = c[2], .ops_per_producer = 3_000_000 / c[0] });
        }
    }
    if (all or std.mem.eql(u8, which, "wake")) {
        std.debug.print("== idle wake latency: 1 producer, one item per 1ms, 2 idle consumers, 2000 items\n", .{});
        try scenarioAll(Small, io, gpa, "wake", .{ .producers = 1, .consumers = 2, .capacity = 1024, .ops_per_producer = 2000, .producer_gap_ns = 1_000_000 });
    }
    if (all or std.mem.eql(u8, which, "cancel")) {
        std.debug.print("== cancellation of a blocked consumer\n", .{});
        try cancelTest(Strict(Small, .{}, "Strict(default)"), io, gpa);
        try cancelTest(IoQ(Small), io, gpa);
        try cancelTest(Lenient(Small), io, gpa);
    }
}
