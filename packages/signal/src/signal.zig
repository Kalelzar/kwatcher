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
const metac = @import("kw-core").meta;
const PersistentAllocator = @import("kw-core").mem.PersistentAllocator;
const TaggedAllocator = @import("kw-core").mem.TaggedAllocator;
const builtin = @import("builtin");
const klib = @import("klib");

const log = std.log.scoped(.signal);

const dep = @import("kw-core").deps;
const server = @import("kw-core");
const Event = @import("kw-core").event.Event;
const EventProperties = @import("kw-core").event.Properties;

const meta = @import("kw-core").meta;
const shared = @import("kw-core").shared;
const MPMCQueue = @import("kw-core").queue.StaticStrict;

pub const kind = .signal;
const Root = @This();

pub const Driver = shared.DriverBuilder(DriverBuilder, false);

/// Whether this target can run the signal driver. The listener is a linux
/// `rt_sigtimedwait` loop, so this is linux only for now. Registering the
/// driver anywhere else is a compile error; gate `registerHandler` on this.
pub const supported = builtin.os.tag == .linux;

// TODO: This file is large and unfocused. It can really use tightening up and factoring out some parts into other files.

// TODO: Support other os-es
const SIG = std.os.linux.SIG;

// TODO: Auto-generate from SIG so it matches on all archs
// TODO: Add RT signals.
// TODO: We should forbid handlers for signals that are unblockable and/or used by pthread on glibc/musl
pub const Signal = enum(u32) {
    HUP = @backingInt(SIG.HUP),
    INT = @backingInt(SIG.INT),
    QUIT = @backingInt(SIG.QUIT),
    ILL = @backingInt(SIG.ILL),
    TRAP = @backingInt(SIG.TRAP),
    ABRT = @backingInt(SIG.ABRT),
    FPE = @backingInt(SIG.FPE),
    KILL = @backingInt(SIG.KILL),
    BUS = @backingInt(SIG.BUS),
    SEGV = @backingInt(SIG.SEGV),
    SYS = @backingInt(SIG.SYS),
    PIPE = @backingInt(SIG.PIPE),
    ALRM = @backingInt(SIG.ALRM),
    TERM = @backingInt(SIG.TERM),
    USR1 = @backingInt(SIG.USR1),
    USR2 = @backingInt(SIG.USR2),
    CHLD = @backingInt(SIG.CHLD),
    PWR = @backingInt(SIG.PWR),
    STKFLT = @backingInt(SIG.STKFLT),
    CONT = @backingInt(SIG.CONT),
    STOP = @backingInt(SIG.STOP),
    TSTP = @backingInt(SIG.TSTP),
    TTIN = @backingInt(SIG.TTIN),
    TTOU = @backingInt(SIG.TTOU),
    URG = @backingInt(SIG.URG),
    XCPU = @backingInt(SIG.XCPU),
    XFSZ = @backingInt(SIG.XFSZ),
    VTALRM = @backingInt(SIG.VTALRM),
    PROF = @backingInt(SIG.PROF),
    WINCH = @backingInt(SIG.WINCH),
    POLL = @backingInt(SIG.POLL),
};

/// The kernel signal enum for one of ours (same numbering; `Signal` is the
/// subset we allow routes on).
pub fn toSig(s: Signal) SIG {
    return @fromBackingInt(@as(@typeInfo(SIG).@"enum".tag_type, @intCast(@backingInt(s))));
}

/// TODO: Support other OS's
pub const SignalInfo = std.os.linux.siginfo_t;

/// Pre-built signal route containers users can include (e.g. `default.Shutdown`).
pub const default = @import("default.zig");

pub fn ForSignal(comptime signum: Signal, comptime Rs: []const type) []const type {
    const count = comptime blk: {
        var count = 0;
        for (Rs) |R| {
            if (R.signum == signum) count += 1;
        }
        break :blk count;
    };

    const Nrs = comptime blk: {
        var Nrs: [count]type = undefined;
        var i = 0;
        for (Rs) |R| {
            if (R.signum == signum) {
                Nrs[i] = R;
                i += 1;
            }
        }

        break :blk Nrs;
    };

    return &Nrs;
}

/// Comptime sigset covering every routed signal. KILL/STOP are excluded — they
/// are unblockable and uncatchable, so they can never reach the driver's
/// sigtimedwait thread anyway.
pub fn routedSigset(comptime Rs: []const type) std.posix.sigset_t {
    var mask = std.posix.sigemptyset();
    inline for (Rs) |R| switch (R.signum) {
        // TODO: Trying to handle these should be a compile error IMO, maybe even the signals used by pthread on glibc/musl even if
        // don't link with libc.
        .KILL, .STOP => {},
        else => |s| std.posix.sigaddset(&mask, toSig(s)),
    };
    return mask;
}

/// Block every routed signal process-wide.
/// TODO: We should figure out a way to have this automatically applied somehow. Maybe the DriverRegistry has a .init() we have to call.
/// It wouldn't initialize anything per se but it would call into some prepare function on each comptime driver (at runtime) and we make
/// it a compile error to pass a driver registry that hasn't been returned by init() to anywhere.
pub fn blockRouted(comptime Rs: []const type) void {
    if (comptime builtin.os.tag != .linux) return;
    var mask = routedSigset(Rs);
    std.posix.sigprocmask(std.posix.SIG.BLOCK, &mask, null);
}

pub fn DriverBuilder(
    comptime driver_key: anytype,
    comptime listen: bool,
    comptime _jobs: comptime_int,
    comptime _Routes: []const type,
    comptime ErrorHandler: type,
) *const fn (comptime u12) type {
    _ = ErrorHandler;
    if (comptime _jobs != 1) @compileError(std.fmt.comptimePrint(
        "Signal driver '{t}' expects exactly 1 job, found: {d}",
        .{ driver_key, _jobs },
    ));
    if (comptime !listen) @compileError(
        "Signal driver '" ++ @tagName(driver_key) ++ "' must be listening.",
    );
    const H = struct {
        pub fn SignalHandler(comptime block_start: u12) type {
            if (comptime !supported) @compileError(
                "Signal driver '" ++ @tagName(driver_key) ++ "' is not supported on " ++
                    @tagName(builtin.os.tag) ++ ": gate its registerHandler on `signal.supported`.",
            );
            return struct {
                // FIXME: We should apply AMQP's comments to this file too.
                // FIXME: This file needs a bit of sorting.
                pub const jobs = _jobs;
                pub const key = driver_key;
                pub const kind = Root.kind;
                pub const Routes = _Routes;
                pub const RouteKeys = shared.EnumerateRoutes(Routes);
                pub const CallContext = shared.UniteCallContext(Routes);
                pub const Dependencies = shared.MergeDeps(Routes, &.{*PersistentAllocator});
                pub const map = shared.RouteMap(Routes);

                const SignalData = struct {
                    signal_info: SignalInfo,
                    signum: Signal,

                    pub fn write(self: SignalData, w: *std.Io.Writer) !void {
                        switch (self.signum) {
                            inline else => |s| try w.print(".{{.signame = \"{t}\", .signum = {d}}}", .{ s, @backingInt(s) }),
                        }
                    }
                };

                pub const EventType = enum(u12) {
                    signal = block_start,
                };

                pub const EventValues = union(EventType) {
                    signal: SignalData,
                };

                pub inline fn __block_end() u12 {
                    comptime {
                        return block_start + meta.count(EventType);
                    }
                }

                pub fn Yield(comptime ET: type, comptime EV: type, comptime client_name: []const u8) type {
                    const E = Event(ET, EV);
                    return struct {
                        const Self = @This();

                        queue: ?*MPMCQueue(E) = null,
                        io: std.Io,
                        should_run: bool = true,

                        pub const accepts = server.genAccepts(ET, EventType);

                        pub const Scheduler = struct {
                            parent: *Self,
                        };

                        /// One signal fans out to every matching route; each route
                        /// is stamped as its own trace (the pre-dispatch correlation
                        /// is restored before every stamp so siblings never chain).
                        /// The queue event is recorded once with the LAST stamp, so
                        /// every earlier stamp is relayed as a `.record` copy —
                        /// otherwise sibling spans would have no backing record.
                        fn dispatch(data: SignalData, ev: E, inj: *dep.DepCtx) anyerror!void {
                            switch (data.signum) {
                                inline else => |rctx| {
                                    const R = comptime ForSignal(rctx, Routes);
                                    if (comptime R.len == 0) return;
                                    const props = try inj.require(*server.event.Properties);
                                    const io = try inj.require(std.Io);
                                    const origin = props.correlation_id;
                                    inline for (R, 0..) |Route, ri| {
                                        props.correlation_id = origin;
                                        // Every route is timed on its own. Only the
                                        // first one waited in the queue and nowhere else.
                                        if (comptime ri != 0) props.beginDirect(io);
                                        _ = try server.event.stampRoute(inj, client_name, @tagName(Root.kind), @tagName(key), Route.id);
                                        try Route.call(inj, data.signal_info);
                                        props.finish(io, null);
                                        if (comptime ri != R.len - 1) {
                                            const allocator = try (try inj.require(TaggedAllocator)).allocatorFor("signal");
                                            const shim = try inj.require(server.scheduler.InternalSchedulerShim);
                                            const heap = try allocator.create(E);
                                            heap.* = ev;
                                            heap.properties = props.*;
                                            shim.recordIndirect(@ptrCast(heap), .{ .allocator = allocator });
                                        }
                                    }
                                },
                            }
                        }

                        pub fn init(io: std.Io) @This() {
                            return .{ .io = io };
                        }

                        pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
                            _ = allocator;
                            _ = self;
                        }

                        pub fn bind(self: *@This(), queue: *MPMCQueue(E)) void {
                            self.queue = queue;
                        }

                        pub fn scheduler(self: *@This()) Scheduler {
                            return .{
                                .parent = self,
                            };
                        }

                        pub fn watch(
                            self: *@This(),
                            io: std.Io,
                            group: *std.Io.Group,
                            deps: anytype,
                            allocator: TaggedAllocator,
                        ) anyerror!void {
                            _ = deps;
                            _ = allocator;
                            try group.concurrent(io, watch_inner, .{self});
                        }

                        // TODO: This should be in a linux.zig helper file with a platform.zig exporting a
                        // os-agnostic version. (Probably just sigtimedwait for BSD/MacOS. Windows gets a compile error lol)
                        fn rt_sigtimedwait(
                            set: *const std.posix.sigset_t,
                            info: ?*std.os.linux.siginfo_t,
                            timeout: *const std.os.linux.timespec,
                        ) error{ WouldBlock, Invalid, Interrupted, Unexpected }!u64 {
                            const res = std.os.linux.syscall4(
                                .rt_sigtimedwait,
                                @intFromPtr(set),
                                if (info) |i| @intFromPtr(i) else 0,
                                @intFromPtr(timeout),
                                // libc's sigset_t can be larger; the kernel reads
                                // only its own sigset_t-sized prefix.
                                @sizeOf(std.os.linux.sigset_t),
                            );

                            const err = std.os.linux.errno(res);
                            return switch (err) {
                                .SUCCESS => res,
                                .INVAL => error.Invalid,
                                .INTR => error.Interrupted,
                                .AGAIN => error.WouldBlock,
                                else => error.Unexpected,
                            };
                        }

                        pub fn watch_inner(self: *@This()) void {
                            // TODO: Cross-platform
                            const sigmask = routedSigset(Routes);
                            var siginfo: std.os.linux.siginfo_t = undefined;
                            const timeout: std.os.linux.timespec = .{ .sec = 2, .nsec = 0 };

                            log.info("Starting signal listener...", .{});

                            while (@atomicLoad(bool, &self.should_run, .acquire)) {
                                const res = rt_sigtimedwait(
                                    &sigmask,
                                    &siginfo,
                                    &timeout,
                                ) catch |e| switch (e) {
                                    error.Invalid => @panic("BUG: Bad timespec for rt_sigtimedwait."),
                                    error.Interrupted, error.WouldBlock => continue,
                                    error.Unexpected => unreachable,
                                };

                                const signal: Signal = @fromBackingInt(@intCast(res));

                                const data: SignalData = .{
                                    .signal_info = siginfo, // Deliberate copy
                                    .signum = signal,
                                };

                                const val = @unionInit(
                                    EV,
                                    @tagName(key),
                                    .{ .signal = data },
                                );

                                log.info("Got: {t}({d})", .{ signal, res });

                                _ = self.queue.?.push(self.io, .{
                                    .event_type = @field(ET, @tagName(key) ++ "_signal"),
                                    .event_data = val,
                                    .properties = .{
                                        .correlation_id = .unset,
                                    },
                                }) catch |e| switch (e) {
                                    error.Canceled => return,
                                };
                            }
                        }

                        pub fn stop(self: *@This()) void {
                            @atomicStore(bool, &self.should_run, false, .release);
                        }

                        pub fn handle(self: *@This(), comptime ehint: ET, event: E, inj: *dep.DepCtx) anyerror!void {
                            const et: EventType = comptime @fromBackingInt(@intCast(@backingInt(ehint)));
                            const ev: EventValues = @field(event.event_data, @tagName(key));
                            _ = self;

                            switch (et) {
                                inline .signal => try dispatch(ev.signal, event, inj),
                            }
                        }
                    };
                }
            };
        }
    };

    return H.SignalHandler;
}

pub fn From(comptime Container: type) []type {
    comptime {
        var rp = RouteParser(){ .routes = &.{} };
        for (std.meta.declarations(Container)) |d| {
            if (@typeInfo(@TypeOf(@field(Container, d))) != .@"fn") continue;
            rp = rp.parse(Container, d);
        }
        return rp.routes;
    }
}

pub const CapabilityType = enum { name, signal };

pub const Capability = union(CapabilityType) { name: []const u8, signal: Signal };

pub const Meta = struct { raw: []const u8 };

pub fn RouteBase(
    comptime HandlerFac: anytype,
    comptime parsed_id: []const u8,
    comptime _signum: Signal,
    comptime route_meta: Meta,
) type {
    return struct {
        pub const Handler = HandlerFac(@This());
        /// FIXME: This needs to be a capability
        pub const id = parsed_id;
        /// FIXME: This needs to be a capability
        pub const meta = route_meta;

        pub const CallContext = Handler.CallContext;
        pub const Dependencies = Handler.Dependencies;
        pub const call = Handler.call;
        pub const name = Handler.name;
        pub const signum: Signal = _signum;

        pub fn swap(comptime NextHandler: anytype) type {
            return RouteBase(NextHandler, parsed_id, signum, route_meta);
        }

        pub fn wrap(comptime NextHandlerFac: anytype) type {
            return RouteBase(NextHandlerFac(HandlerFac).make, parsed_id, signum, route_meta);
        }

        pub fn requires(comptime ct: anytype) void {
            if (comptime !server.meta.hasKey(CapabilityType, ct)) {
                @compileError(
                    "Required capability '" ++ @tagName(ct) ++ "' is not supported by SIGNAL routes.",
                );
            }
        }

        pub fn satisfies(comptime ct: anytype) bool {
            return server.meta.hasKey(CapabilityType, ct);
        }

        pub fn mod(
            comptime capability: Capability,
        ) type {
            return switch (capability) {
                inline .name => |n| RouteBase(HandlerFac, n, signum, route_meta),
                inline .signal => |n| RouteBase(HandlerFac, parsed_id, n, route_meta),
            };
        }

        pub fn query(comptime ct: anytype) @FieldType(
            Capability,
            @tagName(ct),
        ) {
            requires(ct);
            return switch (ct) {
                .name => parsed_id,
                .signal => signum,
                else => unreachable,
            };
        }
    };
}

// TODO: This can probably be extracted out.
pub fn RouteParser() type {
    return struct {
        routes: []type,

        fn extend(comptime self: @This(), comptime Other: type) @This() {
            comptime {
                const routes = blk: {
                    var routes: [self.routes.len + 1]type = undefined;
                    for (self.routes, 0..) |o, i| {
                        routes[i] = o;
                    }
                    routes[self.routes.len] = Other;
                    break :blk routes;
                };
                return .{
                    .routes = @constCast(&routes),
                };
            }
        }

        pub fn parse(
            comptime self: @This(),
            comptime Container: type,
            comptime fnname: []const u8,
        ) @This() {
            comptime {
                const f = @field(Container, fnname);

                var it = std.mem.splitScalar(u8, fnname, ' ');

                const signame = it.next() orelse @compileError("signal: Malformed signal handler name. Expected 'SIG @identifier', found ''");

                const raw_identifier = it.next() orelse @compileError("signal: Malformed signal handler name. Expected 'SIG @identifier', found 'SIG'");

                if (it.next() != null) {
                    @compileError("signal: Malformed signal handler name. Expected 'SIG @identifier', found 'SIG @identifer EXTRA...");
                }

                if (!@hasField(Signal, signame)) {
                    @compileError("signal: Expected SIG to be a signal name: Found " ++ signame);
                }

                const signal: Signal = @fromBackingInt(@as(u32, @intCast(@backingInt(@field(SIG, signame)))));

                const identifier = blk: {
                    if (raw_identifier.len == 0) {
                        @compileError("signal: Empty identifier in route '" ++ fnname ++ "'");
                    }
                    if (!std.mem.startsWith(u8, raw_identifier, "@")) {
                        @compileError("signal: Expected identifier to begin with '@'. Found: " ++ raw_identifier[0..1]);
                    }

                    if (raw_identifier.len == 1) {
                        @compileError("signal: Empty identifier");
                    }

                    break :blk raw_identifier[1..];
                };

                const fargs = metac.params(@TypeOf(f));
                for (fargs, 0..) |arg, i| {
                    if (arg.type == null) @compileError(std.fmt.comptimePrint(
                        "signal: Route '{s}' parameter {d} must have an explicit type; anytype is not supported",
                        .{ fnname, i + 1 },
                    ));
                }

                if (fargs.len == 0) {
                    @compileError("signal: Expected first parameter to be SignalInfo");
                }

                if (fargs[0].type.? != SignalInfo) {
                    @compileError("signal: Expected first parameter to be SignalInfo");
                }

                const di_start_idx = 1;
                const __CallContext = fargs[0].type.?;

                const __Dependencies = blk: {
                    var deps: [fargs.len - di_start_idx]type = undefined;
                    for (fargs[di_start_idx..fargs.len], 0..) |a, i| {
                        deps[i] = a.type.?;
                    }
                    break :blk deps;
                };

                const H = struct {
                    pub fn make(comptime Base: type) type {
                        _ = Base;
                        return struct {
                            pub const CallContext = __CallContext;
                            pub const Dependencies = __Dependencies;

                            pub fn name(inj: *dep.DepCtx) ![]const u8 {
                                const allocator = (try inj.require(TaggedAllocator)).allocator();
                                return allocator.print("signal: {s}", .{fnname});
                            }

                            pub fn call(inj: *dep.DepCtx, context: CallContext) anyerror!void {
                                var args: std.meta.ArgsTuple(@TypeOf(f)) = undefined;

                                inline for (0..di_start_idx) |i| {
                                    args[i] = context;
                                }

                                inline for (di_start_idx..args.len) |i| {
                                    args[i] = try inj.require(@TypeOf(args[i]));
                                }
                                const maybe_result = @call(.auto, f, args);

                                switch (comptime @typeInfo(klib.meta.Return(f))) {
                                    .error_union => try maybe_result,
                                    else => {},
                                }
                            }
                        };
                    }
                };

                const RB = RouteBase(H.make, identifier, signal, .{ .raw = fnname });

                return self.extend(RB);
            }
        }
    };
}

comptime {
    if (supported) {
        const Drv = Driver
            .new(.signal)
            .listen(true)
            .jobs(1)
            .routes(&.{})
            .build();

        @import("kw-core").driver.AssertDriver(Drv, .signal);
    }
}

test "listener leaves unrelated standard and real-time signals pending" {
    if (comptime !supported) return error.SkipZigTest;

    const Rs = struct {
        pub fn @"USR1 @routed"(info: SignalInfo) void {
            _ = info;
        }
    };
    const Drv = comptime Driver.new(.signal).listen(true).jobs(1).routes(From(Rs)).build();
    const Ds = comptime server.driver.Drivers.new().client(.{ .name = "test" }).registerHandler(Drv);
    const ET = Ds.EventList();
    const EV = Ds.EventValues();
    const E = Event(ET, EV);
    const Handler = Ds.Handlers(ET, EV)[1];
    const Queue = MPMCQueue(E);
    var buffer: [4]E = undefined;
    var occupancy: [4]Queue.Occupancy = undefined;
    var queue = Queue.init(&buffer, &occupancy);
    var handler = Handler.init(std.testing.io);
    handler.bind(&queue);

    const Worker = struct {
        handler: *Handler,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.check() catch |err| {
                self.failure = err;
            };
        }

        fn check(self: *@This()) !void {
            // Keep the signals thread-local so neither the test runner nor
            // other tests can receive them. Pending signals die with this thread.
            // 32 to 34 belong to the C library's threads: glibc has two, musl three.
            const unrelated = [_]SIG{ .USR2, @fromBackingInt(40) };
            var mask = std.posix.sigemptyset();
            std.posix.sigaddset(&mask, SIG.USR1);
            for (unrelated) |sig| std.posix.sigaddset(&mask, sig);
            std.posix.sigprocmask(SIG.BLOCK, &mask, null);
            for (unrelated) |sig| {
                try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(
                    std.os.linux.tkill(std.os.linux.gettid(), sig),
                ));
            }
            try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(
                std.os.linux.tkill(std.os.linux.gettid(), SIG.USR1),
            ));

            self.handler.watch_inner();

            // A zero timeout proves each unrelated signal is still pending;
            // the listener must not consume it or convert it to Signal.
            const timeout: std.os.linux.timespec = .{ .sec = 0, .nsec = 0 };
            for (unrelated) |sig| {
                var pending = std.posix.sigemptyset();
                std.posix.sigaddset(&pending, sig);
                try std.testing.expectEqual(@as(u64, @backingInt(sig)), try Handler.rt_sigtimedwait(&pending, null, &timeout));
            }
        }
    };
    var worker = Worker{ .handler = &handler };
    {
        const thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
        defer thread.join();
        defer handler.stop();

        const event = queue.tryPop(std.testing.io, 5 * std.time.ns_per_s) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(ET.signal_signal, event.event_type);
        try std.testing.expectEqual(Signal.USR1, event.event_data.signal.signal.signum);
        // Leave the listener running long enough to attempt another wait.
        try std.testing.expect(queue.tryPop(std.testing.io, 50 * std.time.ns_per_ms) == null);
    }
    if (worker.failure) |err| return err;
}

test routedSigset {
    if (comptime !supported) return error.SkipZigTest;
    const Rs = struct {
        pub fn @"TERM @term"(info: SignalInfo) void {
            _ = info;
        }
        pub fn @"KILL @kill"(info: SignalInfo) void {
            _ = info;
        }
    };
    const Rts = comptime From(Rs);

    const mask = routedSigset(Rts);
    try std.testing.expect(std.posix.sigismember(&mask, toSig(.TERM)));
    try std.testing.expect(!std.posix.sigismember(&mask, toSig(.KILL)));
    try std.testing.expect(!std.posix.sigismember(&mask, toSig(.INT)));
}

// Ref all decls
comptime {
    const core = @import("kw-core");

    const Rs = struct {
        pub fn @"TERM @term"(info: SignalInfo) void {
            _ = info;
        }
        pub fn @"INT @int"(info: SignalInfo, dependency: i64) void {
            _ = info;
            _ = dependency;
        }
    };

    const Rts = From(Rs);

    const R1 = Rts[0];
    R1.requires(.name);
    R1.requires(.signal);
    if (R1.satisfies(.nothing)) @compileError("BUG: Incorrect constraint return");
    if (!std.mem.eql(u8, R1.meta.raw, "TERM @term")) @compileError("BUG: Wrong meta.raw - " ++ R1.meta.raw);
    const R2 = R1.mod(.{ .name = "new" });
    if (!std.mem.eql(u8, R2.query(.name), "new")) @compileError("BUG: Wrong name - " ++ R2.query(.name));
    const R3 = R2.mod(.{ .signal = .HUP });
    if (R3.query(.signal) != .HUP) @compileError("BUG: Wrong signal");
    if (!std.mem.eql(u8, R3.meta.raw, "TERM @term")) @compileError("BUG: meta.raw lost through mod - " ++ R3.meta.raw);

    _ = &routedSigset;
    _ = &blockRouted;

    if (supported) {
        const Drv = Driver
            .new(.signal)
            .listen(true)
            .jobs(1)
            .routes(Rts)
            .build();

        if (Drv(0).Routes.len != Rts.len) @compileError("BUG: Routes re-export lost routes");

        const Ds = core.driver.Drivers.new().client(.{ .name = "test" }).registerHandler(Drv);

        const ET = Ds.EventList();
        const EV = Ds.EventValues();
        const E = Event(ET, EV);

        _ = Ds.Handlers(ET, EV)[0];
        const Sch = Ds.SchedulerMap();
        _ = Sch(.signal);

        _ = E;
    }
}
