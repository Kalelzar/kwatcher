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
//! The base transport is the real one (`std_transport.zig`), or with
//! `-Dtest-client` the KWSPEC test client (`test_transport.zig`).
//! `base_transport.zig` picks which one a mount constructs, and a comptime
//! assertion here keeps that the only difference between the builds (see
//! "The test-client build" below).

const std = @import("std");
const PersistentAllocator = @import("kw-core").mem.PersistentAllocator;
const TaggedAllocator = @import("kw-core").mem.TaggedAllocator;

const dep = @import("kw-core").deps;
const meta = @import("kw-core").meta;
const DriverRegistry = @import("kw-core").driver.Drivers;
const Resolver = @import("kw-core").resolver.Resolver;

const config_mod = @import("config.zig");
const transport_mod = @import("transport.zig");
const base_transport = @import("base_transport.zig");
const RecordingTransport = @import("recording_transport.zig").RecordingTransport;
const engine = @import("engine.zig");

/// The static dependency context for one egress driver instance.
pub fn Static(comptime Context: type, comptime Config: type, comptime subpath: []const u8, comptime key_name: []const u8) type {
    return StaticOver(base_transport.forMount, Context, Config, subpath, key_name);
}

/// `Static` over a given constructor of the base transport: this build's
/// (`base_transport.zig`), or one picked explicitly (tests).
pub fn StaticOver(comptime forMount: transport_mod.ForMount, comptime Context: type, comptime Config: type, comptime subpath: []const u8, comptime key_name: []const u8) type {
    const OurConfig = Resolver(Config).resolveType(subpath);
    if (OurConfig != config_mod.Config) {
        @compileError("Config mismatch: the '" ++ subpath ++
            "' section of the app config must be kw-http-client's Config struct");
    }
    return struct {
        const Lock = struct { mutex: std.Io.Mutex = .init };
        lock: Lock = .{},
        /// The base transport, once built.
        base: ?transport_mod.Owned = null,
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
            self.base = try forMount(io, allocator, config, .{ .key = key_name, .environ = environ });
            errdefer {
                self.base.?.deinit();
                self.base = null;
            }
            var tp = self.base.?.transport;
            if (config.recording_dir) |dir| {
                self.recording = try RecordingTransport.create(io, allocator, tp, dir, key_name);
                tp = self.recording.?.transport();
            }
            self.ready = tp;
            return tp;
        }

        pub fn deconstruct(self: *@This()) void {
            if (self.recording) |rec| rec.destroy();
            if (self.base) |b| b.deinit();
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
// only in which client or transport is constructed: nothing above that point
// may depend on the build. `base_transport.zig` picks the transport inside
// the body of its `forMount`, as it constructs. Everything the wiring above
// can reach is the same in both builds: the constructor it gets is
// `base_transport.forMount` itself, not either transport's, so comparing it
// with one (`if (&forMount == &<a transport>.forMount)`) gives the same
// answer in both; both transports' constructors have the type
// `transport.ForMount` and return a `transport.Owned`, so reflecting on what
// the wiring holds (`@TypeOf`, `@hasDecl`, `@sizeOf`) gives the same answer
// too. The only build-dependent things left are the option's module and that
// function body, and code above the transport can reach neither: the first
// only by naming it, the second only by calling it, which is constructing.
// Five comptime checks hold the package to this, in both builds:
//
// 0. The constructor the wiring gets is neither transport's own
//    `forMount`: the swap is made in a function body, not by picking one.
// 1. `wiringDifference`: the wiring over either constructor has the same
//    fields (names and types), public declarations and signatures. A
//    factory, a field or a parameter that one build has and the other lacks,
//    or that has another type there, fails the build with the difference
//    named.
// 2. `readsTestOption`: no source file of the package but
//    `base_transport.zig` names the build option or its module (named after
//    it, and `@import` takes only a literal), not even inside a function
//    body, where (1) can't see. The build lists the package's source files
//    (`build_config.sources`), so a new file is checked too.
// 3. `swapDifference`: `base_transport.zig` holds the swap and nothing else
//    (comments aside), so nothing can branch on the option there either.
// 4. `namesTransport`: no code above the transport names one of the two
//    transports, by type (`StdTransport`, `TestTransport`) or by file. With
//    (0) a comparison with one can't depend on the build anyway; this keeps
//    the code above the transport from being written against one of them
//    (`if (forMount == ...)`, `if (BaseTransport == TestTransport)`). Every
//    source file is checked but
//    the transports' own and the swap. Comments, tests and top-level
//    `comptime` blocks (checks like these) run nothing above the transport,
//    and a re-export of a transport under its own name,
//    `[pub ]const <name> = @import("<file>")[.<name>];`, decides nothing:
//    its uses are checked where they are. The check reads `zig fmt`'s layout
//    (the package's `check` step enforces it): a top-level block ends at the
//    first `}` in column 0. It finds the names as written: one assembled from
//    pieces (`@field(x, "Test" ++ "Transport")`) escapes it.
//
// (2) and (4) read every source file, seconds of comptime per compile, so
// they run in this package's own tests, both builds (`zig build test`, which
// `check` runs too: `build_config.check_sources`); the module that consumers
// compile, from the same sources, skips them. (0), (1) and (3) run
// everywhere.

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
const swap_code = "const std = @import(\"std\"); const transport = @import(\"transport.zig\");" ++
    " pub fn forMount(io: std.Io, allocator: std.mem.Allocator, conf: *const @import(\"config.zig\").Config," ++
    " mount: transport.Mount) anyerror!transport.Owned {" ++
    " const chosen = if (@import(\"" ++ option_identifier ++ "_option\")." ++ option_identifier ++ ")" ++
    " @import(\"" ++ transport_names[3] ++ ".zig\") else @import(\"" ++ transport_names[2] ++ ".zig\");" ++
    " return chosen.forMount(io, allocator, conf, mount); }";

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

/// The names that pick out one transport: its type and its file (4). Built
/// from pieces, so that this file's code doesn't name them itself.
const transport_names = [_][]const u8{ "Std" ++ "Transport", "Test" ++ "Transport", "std" ++ "_transport", "test" ++ "_transport" };

/// Whether `file` may name the transports: theirs, and the swap.
fn isTransportFile(file: []const u8) bool {
    for ([_][]const u8{ swap_file, transport_names[2] ++ ".zig", transport_names[3] ++ ".zig" }) |f| {
        if (std.mem.eql(u8, file, f)) return true;
    }
    return false;
}

/// Where `source`, the file `src/<file>`, names a transport in code above the
/// transport, described; null when it doesn't (4).
fn namesTransport(comptime file: []const u8, comptime source: []const u8) ?[]const u8 {
    comptime {
        @setEvalBranchQuota(10_000_000);
        for (transport_names) |name| {
            var from: usize = 0;
            while (std.mem.findPos(u8, source, from, name)) |at| : (from = at + name.len) {
                if (inComment(source, at) or inTopLevelBlock(source, at) or reExport(source, at)) continue;
                const line = std.mem.count(u8, source[0..at], "\n") + 1;
                return std.fmt.comptimePrint("src/{s}:{d} names {s}", .{ file, line, name });
            }
        }
        return null;
    }
}

/// The start of the line holding `at`.
fn lineStart(source: []const u8, at: usize) usize {
    return if (std.mem.findScalarLast(u8, source[0..at], '\n')) |nl| nl + 1 else 0;
}

/// Whether `at` is in a comment: after `//` on its line, outside a string
/// or a character literal.
fn inComment(source: []const u8, at: usize) bool {
    const before = source[lineStart(source, at)..at];
    // A multiline string's line is string to its end.
    if (std.mem.startsWith(u8, std.mem.trimStart(u8, before, " \t"), "\\\\")) return false;
    var quote: ?u8 = null;
    var i: usize = 0;
    while (i < before.len) : (i += 1) {
        const c = before[i];
        if (quote) |q| {
            if (c == '\\') {
                i += 1;
            } else if (c == q) {
                quote = null;
            }
        } else if (c == '"' or c == '\'') {
            quote = c;
        } else if (c == '/' and i + 1 < before.len and before[i + 1] == '/') {
            return true;
        }
    }
    return false;
}

/// Whether `at` is in a top-level `test` or `comptime` block. Under `zig
/// fmt` such a block starts in column 0 and ends at the next `}` in column 0,
/// or with its first line when it is a one-line block.
fn inTopLevelBlock(source: []const u8, at: usize) bool {
    for ([_][]const u8{ "\ntest ", "\ncomptime {" }) |header| {
        const start = (std.mem.findLast(u8, source[0..at], header) orelse continue) + 1;
        const first_end = std.mem.findScalarPos(u8, source, start, '\n') orelse source.len;
        const end = if (std.mem.endsWith(u8, std.mem.trimEnd(u8, source[start..first_end], " \t\r"), "}"))
            first_end
        else
            std.mem.findPos(u8, source, start, "\n}") orelse source.len;
        if (at < end) return true;
    }
    return false;
}

/// Whether the line holding `at` re-exports a transport under its own name:
/// `[pub ]const <name> = @import("<name>.zig");` or
/// `[pub ]const <name> = @import("<file>").<name>;`.
fn reExport(source: []const u8, at: usize) bool {
    const end = std.mem.findScalarPos(u8, source, at, '\n') orelse source.len;
    var rest = std.mem.trimEnd(u8, source[lineStart(source, at)..end], " \t\r");
    if (std.mem.startsWith(u8, rest, "pub ")) rest = rest["pub ".len..];
    if (!std.mem.startsWith(u8, rest, "const ")) return false;
    rest = rest["const ".len..];
    const import_open = " = @import(\"";
    const eq = std.mem.find(u8, rest, import_open) orelse return false;
    const name = rest[0..eq];
    rest = rest[eq + import_open.len ..];
    const close = std.mem.find(u8, rest, "\")") orelse return false;
    const file = rest[0..close];
    rest = rest[close + "\")".len ..];
    if (!std.mem.endsWith(u8, rest, ";")) return false;
    const member = rest[0 .. rest.len - 1];

    const named = for (transport_names) |n| {
        if (std.mem.eql(u8, name, n)) break true;
    } else false;
    if (!named) return false;
    if (member.len == 0) return std.mem.startsWith(u8, file, name) and std.mem.eql(u8, file[name.len..], ".zig");
    return member[0] == '.' and std.mem.eql(u8, member[1..], name);
}

/// The first way `Test` differs from `Prod`, described; null when there is
/// none.
fn wiringDifference(comptime Prod: type, comptime Test: type) ?[]const u8 {
    comptime {
        const pf = meta.fields(Prod);
        const tf = meta.fields(Test);
        if (pf.len != tf.len) return "a field exists in one build only";
        for (pf, tf) |p, t| {
            if (!std.mem.eql(u8, p.name, t.name)) return "field '" ++ p.name ++ "' is '" ++ t.name ++ "' in the test build";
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
    const Prod = StaticOver(@import("std_transport.zig").forMount, Context, AppConfig, "driver.http_client", "http_client");
    const Test = StaticOver(@import("test_transport.zig").forMount, Context, AppConfig, "driver.http_client", "http_client");
    if (&base_transport.forMount == &@import("std_transport.zig").forMount or
        &base_transport.forMount == &@import("test_transport.zig").forMount)
        @compileError("src/" ++ swap_file ++ " hands the wiring a transport's own constructor, which tells the builds apart;" ++
            " it must choose inside its own forMount");
    if (wiringDifference(Prod, Test)) |d| @compileError("the test-client wiring differs from production: " ++ d);
    if (swapDifference(@embedFile(swap_file))) |d| @compileError(d);

    // The source scans: this package's own tests, in both builds (see
    // "The test-client build" above).
    if (@import("build_config").check_sources) {
        @setEvalBranchQuota(10_000_000);
        for (@import("build_config").sources) |file| {
            if (std.mem.eql(u8, file, swap_file)) continue;
            if (readsTestOption(@embedFile(file)))
                @compileError("src/" ++ file ++ " names the -Dtest-client build option; only src/" ++ swap_file ++ " may" ++
                    " (the test build must differ from production only in the transport it constructs)");
        }
        for (@import("build_config").sources) |file| {
            if (isTransportFile(file)) continue;
            if (namesTransport(file, @embedFile(file))) |d|
                @compileError(d ++ "; only the transports' own files and src/" ++ swap_file ++ " may name a transport" ++
                    " (the test build must differ from production only in the transport it constructs)");
        }
    }
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

test "the wiring check names what differs between builds" {
    const S = struct {
        fn Wiring(comptime id: u8, comptime extra: bool) type {
            return struct {
                comptime {
                    _ = id;
                }
                base: ?transport_mod.Owned = null,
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
                base: ?transport_mod.Owned = null,
                pub fn transportFac(self: *@This(), arg: Arg) !transport_mod.Transport {
                    _ = self;
                    _ = arg;
                    return error.Unused;
                }
            };
        }
        fn Holding(comptime Base: type) type {
            return struct { base: ?Base = null };
        }
    };
    // Two instances of the same wiring: no difference.
    try testing.expectEqual(@as(?[]const u8, null), comptime wiringDifference(S.Wiring(1, false), S.Wiring(2, false)));
    // A declaration that is something else in the test build (an
    // `if (test_build)` above the transport) is a difference.
    try testing.expectEqualStrings(
        "declaration 'control' has another type in the test build",
        comptime wiringDifference(S.Wiring(1, false), S.Wiring(2, true)).?,
    );
    // So is a factory that takes another parameter.
    try testing.expectEqualStrings(
        "declaration 'transportFac' has another type in the test build",
        comptime wiringDifference(S.Factory(u8), S.Factory(u16)).?,
    );
    // And wiring that holds the transport itself rather than an `Owned`.
    try testing.expectEqualStrings(
        "field 'base' has another type in the test build",
        comptime wiringDifference(S.Holding(u8), S.Holding(u16)).?,
    );
}

test "the source check finds the build option wherever it is named" {
    try testing.expect(readsTestOption("if (@import(\"" ++ option_identifier ++ "_option\")." ++ option_identifier ++ ") retry();"));
    try testing.expect(readsTestOption("const t = default." ++ option_identifier ++ ";"));
    try testing.expect(!readsTestOption("const x = 1; // -Dtest-client"));
    // The build lists this package's sources, this file, the swap and the
    // test client's among them, and its tests run the scans.
    try testing.expect(@import("build_config").check_sources);
    var found: usize = 0;
    for (@import("build_config").sources) |file| {
        for ([_][]const u8{ "default.zig", swap_file, "test_transport.zig" }) |want| {
            if (std.mem.eql(u8, file, want)) found += 1;
        }
    }
    try testing.expectEqual(@as(usize, 3), found);
}

test "the swap check takes the swap, however it is laid out, and nothing more" {
    const swap = "const std = @import(\"std\");\nconst transport = @import(\"transport.zig\");\n\n" ++
        "pub fn forMount(io: std.Io, allocator: std.mem.Allocator, conf: *const @import(\"config.zig\").Config, mount: transport.Mount) anyerror!transport.Owned {\n" ++
        "    const chosen = if (@import(\"" ++ option_identifier ++ "_option\")." ++ option_identifier ++ ") @import(\"test_transport.zig\") else @import(\"std_transport.zig\");\n" ++
        "    return chosen.forMount(io, allocator, conf, mount);\n}\n";
    try testing.expectEqual(@as(?[]const u8, null), comptime swapDifference("//! The swap.\r\n\r\n" ++ swap));
    try testing.expectEqual(@as(?[]const u8, null), comptime swapDifference(swap_code));
    // A branch on the option beside the swap is a difference.
    try testing.expect(comptime swapDifference(swap ++ "pub const retries = if (@import(\"" ++ option_identifier ++ "_option\")." ++
        option_identifier ++ ") 0 else 3;\n") != null);
    // So is a swap that picks something else.
    try testing.expect(comptime swapDifference("pub const forMount = @import(\"std_transport.zig\").forMount;") != null);
    // And a swap that hands the wiring one transport's own constructor,
    // which the wiring could compare with the transports'.
    try testing.expect(comptime swapDifference("pub const forMount = if (@import(\"" ++ option_identifier ++ "_option\")." ++
        option_identifier ++ ") @import(\"test_transport.zig\").forMount else @import(\"std_transport.zig\").forMount;") != null);
}

test "the wiring's constructor is the same function in both builds: comparing it with a transport's tells nothing" {
    // The last review's probe compared it with the test client's, reached
    // through the package root by an assembled name; with the swap inside
    // `base_transport.forMount`, that is false in both builds, as is the
    // comparison with the real transport's.
    try testing.expect(&base_transport.forMount != &@field(@import("driver.zig"), "test" ++ "_transport").forMount);
    try testing.expect(&base_transport.forMount != &@import("std_transport.zig").forMount);
    try testing.expect(&base_transport.forMount != &@import("test_transport.zig").forMount);
}

test "the transport check finds a transport named in code above it, and only there" {
    const fn_head = "pub fn transportFac(self: *@This()) !void {\n";
    // The type comparison of the last review, and comparisons with this
    // build's constructor.
    try testing.expectEqualStrings("src/x.zig:3 names TestTransport", comptime namesTransport("x.zig", "const a = 1;\n" ++ fn_head ++
        "    if (BaseTransport == TestTransport and std.mem.eql(u8, config.base_uri, \"http://probe.test\")) return error.Probe;\n}\n").?);
    try testing.expectEqualStrings("src/x.zig:2 names test_transport", comptime namesTransport("x.zig", fn_head ++
        "    if (forMount == @import(\"test_transport.zig\").forMount) return error.Probe;\n}\n").?);
    // The real one is as telling as the test client.
    try testing.expectEqualStrings("src/x.zig:2 names std_transport", comptime namesTransport("x.zig", fn_head ++
        "    if (forMount != @import(\"std_transport.zig\").forMount) return error.Probe;\n}\n").?);
    // Under another name, a re-export is an alias that hides the transport.
    try testing.expect(comptime namesTransport("x.zig", "const Q = @import(\"test_transport.zig\").TestTransport;\n") != null);
    try testing.expect(comptime namesTransport("x.zig", "const X = @import(\"driver.zig\").StdTransport;\n") != null);
    // A `//` in a string doesn't make the rest of its line a comment.
    try testing.expect(comptime namesTransport("x.zig", fn_head ++
        "    if (eql(u8, uri, \"http://a\") and forMount == test_transport.forMount) return;\n}\n") != null);
    try testing.expect(comptime namesTransport("x.zig", "const s =\n    \\\\// TestTransport\n;\n") != null);
    // A one-line test block ends with its line.
    try testing.expect(comptime namesTransport("x.zig", "const a = 1;\ntest { _ = 1; }\nconst Q = StdTransport;\n") != null);

    // Comments, tests, top-level `comptime` blocks and re-exports under the
    // transport's own name are not code above the transport.
    try testing.expectEqual(@as(?[]const u8, null), comptime namesTransport("x.zig",
        \\//! Over `StdTransport` or `TestTransport`.
        \\/// The real one: `std_transport.zig`.
        \\pub const StdTransport = @import("std_transport.zig").StdTransport;
        \\pub const test_transport = @import("test_transport.zig");
        \\const x = 1; // not TestTransport
        \\comptime {
        \\    _ = @import("test_transport.zig").TestTransport;
        \\}
        \\test "over TestTransport" {
        \\    const S = StaticOver(@import("std_transport.zig").forMount);
        \\    _ = S;
        \\}
        \\test { _ = test_transport; }
        \\const char = 'T'; // StdTransport
        \\
    ));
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
    // pins `base_transport.zig`'s code, and the test step builds both. The
    // wiring can't tell which from here, so the test tells by what a mount
    // without the harness's fds gets: the real transport needs none.
    const test_transport = @import("test_transport.zig");
    {
        var s = S{};
        defer s.deconstruct();
        if (s.transportFac(io, &persistent, &conf, &environ)) |tp| {
            try testing.expectEqual(s.base.?.transport.ptr, tp.ptr);
            return;
        } else |err| {
            // The test client: no fds, no mount.
            try testing.expectEqual(error.TestClientFdsMissing, err);
            try testing.expect(s.ready == null and s.base == null);
        }
    }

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
    try testing.expectEqual(s.base.?.transport.ptr, tp.ptr);
    try testing.expectEqual(tp.ptr, (try s.transportFac(io, &persistent, &conf, &environ)).ptr);
}
