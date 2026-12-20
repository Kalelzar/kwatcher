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

//! Default DI wiring for an egress driver instance:
//!
//! ```zig
//! .with(.github, client.defaultFor(drivers.drivers, RouteContext), allocator)
//! ```
//!
//! Registers, in the driver's own category: the narrowed driver config (the
//! path is recovered from the driver itself — no repetition), the shared
//! base transport behind the `Transport` vtable (built lazily, torn down at
//! deconstruct; behind a `RecordingTransport` when the config sets
//! `recording_dir`), and the app RouteContext instance used by `[param]`
//! segments.
//!
//! The base transport is `StdTransport`, or with `-Dtest-client` the KWSPEC
//! test client `TestTransport` (`test_transport.zig`). `base_transport.zig`
//! is the only file of the package that reads the build option, and a
//! comptime assertion here keeps it so (see "The test-client build" below).

const std = @import("std");
const PersistentAllocator = @import("kw-core").mem.PersistentAllocator;
const TaggedAllocator = @import("kw-core").mem.TaggedAllocator;

const dep = @import("kw-core").deps;
const meta = @import("kw-core").meta;
const DriverRegistry = @import("kw-core").driver.Drivers;
const Resolver = @import("kw-core").resolver.Resolver;

const config_mod = @import("config.zig");
const transport_mod = @import("transport.zig");
const StdTransport = @import("std_transport.zig").StdTransport;
const TestTransport = @import("test_transport.zig").TestTransport;
const RecordingTransport = @import("recording_transport.zig").RecordingTransport;
const engine = @import("engine.zig");

/// The transport every mount constructs at the bottom of its stack: the KWSPEC
/// test client in a `-Dtest-client` build, the real one otherwise
/// (`base_transport.zig`).
pub const BaseTransport = @import("base_transport.zig").BaseTransport;

/// The static dependency context for one egress driver instance.
pub fn Static(comptime Context: type, comptime Config: type, comptime subpath: []const u8, comptime key_name: []const u8) type {
    return StaticOver(BaseTransport, Context, Config, subpath, key_name);
}

/// `Static` over a given base transport: `StdTransport` or `TestTransport`
/// (anything with their `forMount`, `transport` and `deinit`).
pub fn StaticOver(comptime Base: type, comptime Context: type, comptime Config: type, comptime subpath: []const u8, comptime key_name: []const u8) type {
    const OurConfig = Resolver(Config).resolveType(subpath);
    if (OurConfig != config_mod.Config) {
        @compileError("Config mismatch: the '" ++ subpath ++
            "' section of the app config must be kw-http-client's Config struct");
    }
    return struct {
        const Lock = struct { mutex: std.Io.Mutex = .init };
        lock: Lock = .{},
        /// The base transport, once built.
        base: ?Base = null,
        /// In front of `base` when the config sets `recording_dir`.
        recording: ?*RecordingTransport = null,
        /// What `transportFac` hands out; set last, once the above are built.
        ready: ?transport_mod.Transport = null,
        context: Context = .{},

        /// A factory producing a narrowed view into the config matching just
        /// this driver's config section.
        /// @lifetime transient
        pub fn ourConfig(inj: *dep.DepCtx, config: *Config) !*OurConfig {
            return Resolver(Config).resolveRef(inj, subpath, config);
        }

        /// The shared transport: one per driver instance, threadsafe — the
        /// request pool's workers and sync invoke all go through it. The
        /// real one is a keep-alive pooled std.http.Client; the test
        /// client finds its fds in `environ` (`test_transport.zig`). With
        /// `recording_dir` set, a `RecordingTransport` in front of it
        /// records every call (the file is created here: a directory it
        /// can't create fails the driver).
        /// @lifetime static
        pub fn transportFac(self: *@This(), io: std.Io, persistent_owner: *PersistentAllocator, config: *OurConfig, environ: *const std.process.Environ.Map) !transport_mod.Transport {
            if (self.ready) |tp| {
                @branchHint(.likely);
                return tp;
            }

            try self.lock.mutex.lock(io);
            defer self.lock.mutex.unlock(io);

            if (self.ready) |tp| {
                @branchHint(.cold);
                return tp;
            }

            const allocator = try persistent_owner.allocatorFor("http_client:" ++ key_name ++ ":transport");
            self.base = try Base.forMount(io, allocator, config, .{ .key = key_name, .environ = environ });
            errdefer {
                self.base.?.deinit();
                self.base = null;
            }
            var tp = self.base.?.transport();
            if (config.recording_dir) |dir| {
                self.recording = try RecordingTransport.create(io, allocator, tp, dir, key_name);
                tp = self.recording.?.transport();
            }
            self.ready = tp;
            return tp;
        }

        pub fn deconstruct(self: *@This()) void {
            if (self.recording) |rec| rec.destroy();
            if (self.base) |*tp| tp.deinit();
        }
    };
}

/// The standard DepHub extension for one egress driver: the category IS the
/// driver key, and the config path is recovered from the driver itself.
pub fn defaultFor(comptime drv: DriverRegistry, comptime Context: type) type {
    return struct {
        pub fn apply(
            dephub: anytype,
            comptime category: anytype,
            allocator: TaggedAllocator,
            comptime Config: type,
        ) Return(category, Config, @TypeOf(dephub)) {
            _ = allocator;
            const Us = drv.get(category);
            const S = Static(Context, Config, Us.config_path, @tagName(category));
            const H = struct {
                var s = S{};
            };
            return dephub
                .static(category, &H.s)
                .scoped(category, engine.RequestArena);
        }

        pub fn Return(comptime category: anytype, comptime Config: type, comptime DH: type) type {
            const Us = drv.get(category);
            return DH
                .Static(category, *Static(Context, Config, Us.config_path, @tagName(category)))
                .Scoped(category, engine.RequestArena);
        }
    };
}

// ---------------------------------------------------------------------------
// The test-client build
//
// KWSPEC (design §8.1) requires the test build to differ from production
// only in which client or transport is constructed: no branch on the build
// option above that point. The option is its own module, which only
// `base_transport.zig` imports, and three comptime checks hold this package
// to it, in both builds:
//
// 1. `wiringDifference`: the wiring over the test client and over the real
//    transport are the same type but for the base transport they hold. Their
//    fields (names and types; `base` excepted), their public declarations
//    and the declarations' signatures must match, and both base transports
//    must have the same `forMount`, `transport` and `deinit`
//    (`baseDifference`). A factory, a field or a parameter that one build
//    has and the other lacks, or that has another type there, fails the
//    build with the difference named.
// 2. `readsTestOption`: no source file of the package but
//    `base_transport.zig` names the build option or its module (named after
//    it, and `@import` takes only a literal), so no code above
//    the transport (this file's factories, routes, engine, middleware,
//    recording) can branch on it, not even inside a function body, where
//    (1) can't see. The build lists the package's source files
//    (`build_config.sources`), so a new file is checked too.
// 3. `swapDifference`: `base_transport.zig` holds the swap and nothing else
//    (comments aside), so nothing can branch on the option there either.

/// The build option's identifier, spelled so that finding it in a file means
/// the file reads it (the option's module is named after it too).
const option_identifier = "test" ++ "_client";

/// Whether `source` names the build option.
fn readsTestOption(source: []const u8) bool {
    return std.mem.find(u8, source, option_identifier) != null;
}

/// The one file that may read the build option.
const swap_file = "base_transport.zig";

/// `swap_file`'s code: the swap, and nothing else.
const swap_code = "pub const BaseTransport = if (@import(\"" ++ option_identifier ++ "_option\")." ++ option_identifier ++ ")" ++
    " @import(\"test_transport.zig\").TestTransport else @import(\"std_transport.zig\").StdTransport;";

/// How `source`, the swap file, holds more than the swap; null when it
/// doesn't. Comment lines and blank lines are skipped, and whitespace runs
/// count as one space, so only the code is compared.
fn swapDifference(comptime source: []const u8) ?[]const u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        var code: []const u8 = "";
        var lines = std.mem.splitScalar(u8, source, '\n');
        while (lines.next()) |line| {
            const l = std.mem.trim(u8, line, " \t\r");
            if (l.len == 0 or std.mem.startsWith(u8, l, "//")) continue;
            var words = std.mem.tokenizeAny(u8, l, " \t");
            while (words.next()) |w| code = if (code.len == 0) w else code ++ " " ++ w;
        }
        if (std.mem.eql(u8, code, swap_code)) return null;
        return "src/" ++ swap_file ++ " must hold only the swap, `" ++ swap_code ++ "`, but its code is `" ++ code ++ "`";
    }
}

/// The first way `Test` differs from `Prod` other than in the base transport
/// it holds (`base`), described; null when there is none.
fn wiringDifference(comptime Prod: type, comptime Test: type) ?[]const u8 {
    comptime {
        const pf = meta.fields(Prod);
        const tf = meta.fields(Test);
        if (pf.len != tf.len) return "a field exists in one build only";
        for (pf, tf) |p, t| {
            if (!std.mem.eql(u8, p.name, t.name)) return "field '" ++ p.name ++ "' is '" ++ t.name ++ "' in the test build";
            if (std.mem.eql(u8, p.name, "base")) continue;
            if (p.type != t.type) return "field '" ++ p.name ++ "' has another type in the test build";
        }
        const pd = meta.declNames(Prod);
        const td = meta.declNames(Test);
        if (pd.len != td.len) return "a public declaration exists in one build only";
        for (pd, td) |pn, tn| {
            if (!std.mem.eql(u8, pn, tn)) return "declaration '" ++ pn ++ "' is '" ++ tn ++ "' in the test build";
            if (!sameSignature(@TypeOf(@field(Prod, pn)), @TypeOf(@field(Test, tn)), Prod, Test))
                return "declaration '" ++ pn ++ "' has another type in the test build";
        }
        return null;
    }
}

/// The first way the two base transports' constructor or use differ.
fn baseDifference(comptime Prod: type, comptime Test: type) ?[]const u8 {
    comptime {
        for ([_][]const u8{ "forMount", "transport", "deinit" }) |name| {
            if (!@hasDecl(Prod, name) or !@hasDecl(Test, name)) return "a base transport lacks '" ++ name ++ "'";
            if (!sameSignature(@TypeOf(@field(Prod, name)), @TypeOf(@field(Test, name)), Prod, Test))
                return "the base transports' '" ++ name ++ "' differ";
        }
        return null;
    }
}

/// `A` and `B` are the same type, or functions whose parameters and result
/// are, taking `SelfA` in `A` for `SelfB` in `B` (the receiver, the
/// constructed value) and comparing results by their payload (inferred
/// error sets differ by construction).
fn sameSignature(comptime A: type, comptime B: type, comptime SelfA: type, comptime SelfB: type) bool {
    if (A == B) return true;
    if (@typeInfo(A) != .@"fn" or @typeInfo(B) != .@"fn") return false;
    const pa = meta.params(A);
    const pb = meta.params(B);
    if (pa.len != pb.len) return false;
    for (pa, pb) |x, y| {
        if (!sameUpToSelf(x.type orelse return false, y.type orelse return false, SelfA, SelfB)) return false;
    }
    const ra = @typeInfo(A).@"fn".return_type orelse return false;
    const rb = @typeInfo(B).@"fn".return_type orelse return false;
    return sameUpToSelf(payloadOf(ra), payloadOf(rb), SelfA, SelfB);
}

fn sameUpToSelf(comptime X: type, comptime Y: type, comptime SelfA: type, comptime SelfB: type) bool {
    return X == Y or (X == SelfA and Y == SelfB) or (X == *SelfA and Y == *SelfB);
}

fn payloadOf(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .error_union => |eu| eu.payload,
        else => T,
    };
}

comptime {
    const AppConfig = struct { driver: struct { http_client: config_mod.Config } };
    const Context = struct {};
    const Prod = StaticOver(StdTransport, Context, AppConfig, "driver.http_client", "http_client");
    const Test = StaticOver(TestTransport, Context, AppConfig, "driver.http_client", "http_client");
    if (wiringDifference(Prod, Test)) |d| @compileError("the test-client wiring differs from production: " ++ d);
    if (baseDifference(StdTransport, TestTransport)) |d| @compileError("the test client can't replace the real transport: " ++ d);

    @setEvalBranchQuota(1_000_000);
    for (@import("build_config").sources) |file| {
        if (std.mem.eql(u8, file, swap_file)) continue;
        if (readsTestOption(@embedFile(file)))
            @compileError("src/" ++ file ++ " names the -Dtest-client build option; only src/" ++ swap_file ++ " may" ++
                " (the test build must differ from production only in the transport it constructs)");
    }
    if (swapDifference(@embedFile(swap_file))) |d| @compileError(d);
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;
const test_transport = @import("test_transport.zig");

test "the wiring check names what differs between builds, beyond the base transport" {
    const S = struct {
        fn Wiring(comptime Base: type, comptime extra: bool) type {
            return struct {
                base: ?Base = null,
                ready: ?transport_mod.Transport = null,
                pub fn transportFac(self: *@This(), environ: *const std.process.Environ.Map) !transport_mod.Transport {
                    _ = self;
                    _ = environ;
                    return error.Unused;
                }
                pub const control = if (extra) struct {} else {};
            };
        }
        fn Factory(comptime Arg: type) type {
            return struct {
                base: ?u8 = null,
                pub fn transportFac(self: *@This(), arg: Arg) !transport_mod.Transport {
                    _ = self;
                    _ = arg;
                    return error.Unused;
                }
            };
        }
    };
    // Only the base transport differs: no difference.
    try testing.expectEqual(@as(?[]const u8, null), comptime wiringDifference(S.Wiring(u8, false), S.Wiring(u16, false)));
    // A declaration that is something else in the test build (an
    // `if (test_build)` above the transport) is a difference.
    try testing.expectEqualStrings(
        "declaration 'control' has another type in the test build",
        comptime wiringDifference(S.Wiring(u8, false), S.Wiring(u16, true)).?,
    );
    // So is a factory that takes another parameter.
    try testing.expectEqualStrings(
        "declaration 'transportFac' has another type in the test build",
        comptime wiringDifference(S.Factory(u8), S.Factory(u16)).?,
    );
    try testing.expectEqual(@as(?[]const u8, null), comptime baseDifference(StdTransport, TestTransport));
}

test "the source check finds the build option wherever it is named" {
    try testing.expect(readsTestOption("if (@import(\"" ++ option_identifier ++ "_option\")." ++ option_identifier ++ ") retry();"));
    try testing.expect(readsTestOption("const t = default." ++ option_identifier ++ ";"));
    try testing.expect(!readsTestOption("const x = 1; // -Dtest-client"));
    // The build lists this package's sources, this file, the swap and the
    // test client's among them.
    var found: usize = 0;
    for (@import("build_config").sources) |file| {
        for ([_][]const u8{ "default.zig", swap_file, "test_transport.zig" }) |want| {
            if (std.mem.eql(u8, file, want)) found += 1;
        }
    }
    try testing.expectEqual(@as(usize, 3), found);
}

test "the swap check takes the swap, however it is laid out, and nothing more" {
    const swap = "pub const BaseTransport = if (@import(\"" ++ option_identifier ++ "_option\")." ++ option_identifier ++ ")\n" ++
        "    @import(\"test_transport.zig\").TestTransport\nelse\n    @import(\"std_transport.zig\").StdTransport;\n";
    try testing.expectEqual(@as(?[]const u8, null), comptime swapDifference("//! The swap.\r\n\r\n" ++ swap));
    try testing.expectEqual(@as(?[]const u8, null), comptime swapDifference(swap_code));
    // A branch on the option beside the swap is a difference.
    try testing.expect(comptime swapDifference(swap ++ "pub const retries = if (@import(\"" ++ option_identifier ++ "_option\")." ++
        option_identifier ++ ") 0 else 3;\n") != null);
    // So is a swap that picks something else.
    try testing.expect(comptime swapDifference("pub const BaseTransport = @import(\"std_transport.zig\").StdTransport;") != null);
}

test "the default wiring constructs this build's base transport" {
    const io = testing.io;
    const AppConfig = struct { driver: struct { http_client: config_mod.Config } };
    const S = Static(struct {}, AppConfig, "driver.http_client", "http_client");
    var persistent = PersistentAllocator.init(io, std.heap.page_allocator);
    var conf: config_mod.Config = .{ .base_uri = "http://upstream.test" };
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();

    // Which one this build has is the option's choice: `swapDifference`
    // pins `base_transport.zig`'s code, and the test step builds both.
    if (BaseTransport == StdTransport) {
        var s = S{};
        defer s.deconstruct();
        const tp = try s.transportFac(io, &persistent, &conf, &environ);
        try testing.expectEqual(@as(*anyopaque, &s.base.?), tp.ptr);
        return;
    }

    // The test client: no fds, no mount.
    try testing.expect(BaseTransport == TestTransport);
    var bare = S{};
    try testing.expectError(error.TestClientFdsMissing, bare.transportFac(io, &persistent, &conf, &environ));
    try testing.expect(bare.ready == null and bare.base == null);

    // With the harness's fds named, the mount's transport is the test client
    // on them.
    var h: test_transport.TestHarness = undefined;
    try h.init(io, testing.allocator);
    defer h.deinit();
    var buf: [64]u8 = undefined;
    try environ.put("KW_TEST_CLIENT_HTTP_CLIENT", try h.fdsValue(&buf));
    var s = S{};
    defer s.deconstruct();
    const tp = try s.transportFac(io, &persistent, &conf, &environ);
    try testing.expectEqual(@as(*anyopaque, s.base.?.peer), tp.ptr);
    try testing.expectEqual(tp.ptr, (try s.transportFac(io, &persistent, &conf, &environ)).ptr);
}
