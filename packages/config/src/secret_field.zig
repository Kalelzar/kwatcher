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

//! The `Secret(T)` config field marker and its comptime type machinery.
//!
//! A config schema declares a secret-backed value as `Secret(T)`. The JSON
//! file supplies only a reference — a string `"@<identifier>"` naming the
//! secret to fetch from a SECRET-protocol store — parsed by the field's own
//! `jsonParse` hook, so the schema type IS the runtime type and the ordinary
//! config loader works unchanged. Anything that is not an `@` reference is a
//! config error at load time.
//!
//! At runtime the field is a write-once slot: empty until a store's answer
//! is decrypted and parsed, then permanently holding the typed value (v0 of
//! the protocol has no rotation, so re-deliveries after the first resolution
//! are deliberately ignored). Handlers never touch the slot API — they
//! consume `Resolved(T)` snapshots (plain structs where every `Secret(U)`
//! collapsed to `?U`) or, for driver-owned config types, fully materialized
//! plain values (see `resolver.zig`).

const std = @import("std");
const metac = @import("kw-core").meta;
const log = std.log.scoped(.kw_config);

/// A typed, write-once, secret-backed config slot.
///
/// In JSON the field is a string reference: `"@api/token"`. The leading `@`
/// is mandatory; `@@` is reserved for a future escape; anything else fails
/// the config load. The identifier is exactly what goes on the wire in
/// `secret-get` — namespacing is application business.
///
/// Concurrency: `set` is a write-once compare-and-swap; the value is
/// published with a release store and read with an acquire load, so a
/// resolved value observed through `get` is fully written. Losers of the
/// race (and post-resolution re-deliveries) are told so and must dispose of
/// their own copy.
pub fn Secret(comptime T: type) type {
    return struct {
        const Self = @This();

        /// Detection sentinel for the comptime walks. Do not remove.
        pub const kw_config_secret = {};
        pub const Value = T;
        pub const State = enum(u8) { empty, writing, ready };

        /// The wire identifier (leading `@` stripped). Points into the
        /// config arena, which outlives the run — the same lifetime
        /// contract `secret-get` scheduling requires.
        identifier: []const u8 = "",
        state: std.atomic.Value(u8) = std.atomic.Value(u8).init(@backingInt(State.empty)),
        value: T = undefined,

        /// Backing read: the resolved value, or null while unresolved.
        /// Requestor-facing code should consume `Resolved`/`snapshot`
        /// projections instead of calling this directly.
        pub fn get(self: *const Self) ?T {
            if (self.state.load(.acquire) != @backingInt(State.ready)) return null;
            return self.value;
        }

        pub fn isResolved(self: *const Self) bool {
            return self.state.load(.acquire) == @backingInt(State.ready);
        }

        /// Write-once publish. Returns false when the slot was already
        /// claimed (resolved or mid-write) — the caller keeps ownership of
        /// `v` and should free it if it owns allocations.
        pub fn set(self: *Self, v: T) bool {
            if (self.state.cmpxchgStrong(
                @backingInt(State.empty),
                @backingInt(State.writing),
                .acq_rel,
                .acquire,
            ) != null) return false;
            self.value = v;
            self.state.store(@backingInt(State.ready), .release);
            return true;
        }

        /// Build a slot from a raw reference string (`"@identifier"`).
        /// Split out of `jsonParse` so the validation is reusable and the
        /// future "either a reference or an inline typed value" parser can
        /// swap in around it.
        pub fn fromRef(ref: []const u8) error{InvalidSecretReference}!Self {
            if (ref.len < 2 or ref[0] != '@') return error.InvalidSecretReference;
            const identifier = ref[1..];
            // '@@' is reserved for a future literal escape.
            if (identifier[0] == '@') return error.InvalidSecretReference;
            // Keep identifiers JSON- and log-safe: they are re-emitted
            // verbatim by jsonStringify.
            for (identifier) |c| {
                if (c < 0x20 or c == '"' or c == '\\') return error.InvalidSecretReference;
            }
            return .{ .identifier = identifier };
        }

        /// std.json hook: the JSON side of a secret field is a plain string
        /// reference. The identifier is allocated by the parser (the config
        /// arena in practice).
        pub fn jsonParse(
            allocator: std.mem.Allocator,
            source: anytype,
            options: std.json.ParseOptions,
        ) !Self {
            const ref = try std.json.innerParse([]const u8, allocator, source, options);
            return fromRef(ref) catch {
                // warn, not err: the parse error this returns already fails
                // the startup hard — this line only names the culprit.
                log.warn(
                    "invalid secret reference '{s}' for a Secret(" ++ @typeName(T) ++
                        ") config field: expected \"@<identifier>\"",
                    .{ref},
                );
                return error.UnexpectedToken;
            };
        }

        /// std.json hook: serialize as the reference, never the value — any
        /// surface that dumps the config (docgen, debug output) sees
        /// `"@identifier"` and cannot leak the secret.
        pub fn jsonStringify(self: *const Self, jws: anytype) !void {
            try jws.print("\"@{s}\"", .{self.identifier});
        }
    };
}

/// Whether `T` is a `Secret(...)` slot type.
pub fn isSecret(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "kw_config_secret");
}

/// Whether `T` transitively contains a `Secret(...)` anywhere — including
/// places the walk cannot address (slices, unions, optionals), which
/// `bindings` rejects with a compile error.
pub fn containsSecret(comptime T: type) bool {
    comptime {
        // Real-world config graphs (driver configs, auth settings, ...) are
        // large; the default quota is far too small for the walks.
        @setEvalBranchQuota(1_000_000);
        if (isSecret(T)) return true;
        return switch (@typeInfo(T)) {
            .@"struct" => |s| for (metac.fieldsOf(s)) |f| {
                if (containsSecret(f.type)) break true;
            } else false,
            .optional => |o| containsSecret(o.child),
            .array => |a| containsSecret(a.child),
            .pointer => |p| containsSecret(p.child),
            .@"union" => |u| for (metac.fieldsOf(u)) |f| {
                if (containsSecret(f.type)) break true;
            } else false,
            else => false,
        };
    }
}

/// One secret-backed field of a config schema.
pub const Binding = struct {
    /// Dotted field path from the config root, e.g. "app.api_token".
    path: []const u8,
    /// The declared value type (the `T` of `Secret(T)`).
    Value: type,
};

/// Every secret-backed field of `Config`, in declaration order, with the
/// structural rules enforced: secrets may only live on plain-struct paths —
/// not under optionals, slices, arrays, unions, tuples, packed/extern
/// structs, or structs with their own `jsonParse` (which would bypass the
/// reference parsing).
pub fn bindings(comptime Config: type) []const Binding {
    comptime {
        @setEvalBranchQuota(1_000_000);
        if (@typeInfo(Config) != .@"struct")
            @compileError("kw-config: the config schema must be a struct, got " ++ @typeName(Config));
        return walk("", Config);
    }
}

fn walk(comptime prefix: []const u8, comptime T: type) []const Binding {
    comptime {
        var out: []const Binding = &.{};
        for (metac.fields(T)) |f| {
            const path = if (prefix.len == 0) f.name else prefix ++ "." ++ f.name;
            if (isSecret(f.type)) {
                out = out ++ &[_]Binding{.{ .path = path, .Value = f.type.Value }};
            } else switch (@typeInfo(f.type)) {
                .@"struct" => |s| {
                    if (!containsSecret(f.type)) continue;
                    if (s.is_tuple)
                        @compileError("kw-config: Secret fields inside tuples are not supported (at '" ++ path ++ "')");
                    if (s.layout != .auto)
                        @compileError("kw-config: Secret fields inside packed/extern structs are not supported (at '" ++ path ++ "')");
                    if (@hasDecl(f.type, "jsonParse"))
                        @compileError("kw-config: '" ++ path ++ "' has a custom jsonParse that would bypass the Secret reference parsing");
                    out = out ++ walk(path, f.type);
                },
                .optional, .array, .pointer, .@"union" => {
                    if (containsSecret(f.type))
                        @compileError("kw-config: Secret fields under optionals/slices/arrays/unions are not supported (at '" ++ path ++ "')");
                },
                else => {},
            }
        }
        return out;
    }
}

/// The type at a dotted field path ("" resolves to `T` itself).
pub fn FieldAt(comptime T: type, comptime path: []const u8) type {
    if (path.len == 0) return T;
    if (std.mem.findScalar(u8, path, '.')) |i| {
        return FieldAt(@FieldType(T, path[0..i]), path[i + 1 ..]);
    }
    return @FieldType(T, path);
}

/// A pointer to the value at a dotted field path.
pub fn fieldAt(comptime T: type, comptime path: []const u8, ptr: *T) *FieldAt(T, path) {
    if (comptime path.len == 0) return ptr;
    if (comptime std.mem.findScalar(u8, path, '.')) |i| {
        return fieldAt(
            @FieldType(T, path[0..i]),
            path[i + 1 ..],
            &@field(ptr, path[0..i]),
        );
    }
    return &@field(ptr, path);
}

/// `fieldAt` over a const pointer.
pub fn fieldAtConst(comptime T: type, comptime path: []const u8, ptr: *const T) *const FieldAt(T, path) {
    if (comptime path.len == 0) return ptr;
    if (comptime std.mem.findScalar(u8, path, '.')) |i| {
        return fieldAtConst(
            @FieldType(T, path[0..i]),
            path[i + 1 ..],
            &@field(ptr, path[0..i]),
        );
    }
    return &@field(ptr, path);
}

/// The requestor-facing projection of a slot-bearing type: every
/// `Secret(U)` collapses to a plain `?U` (null until resolved), untouched
/// subtrees keep their original types (and thus their decls). A type with
/// no secrets projects to itself — `Resolved(T) == T`.
pub fn Resolved(comptime T: type) type {
    comptime {
        @setEvalBranchQuota(1_000_000);
        if (isSecret(T)) return ?T.Value;
        if (!containsSecret(T)) return T;
        const s = @typeInfo(T).@"struct";
        const n = metac.fieldsOf(s).len;
        var names: [n][:0]const u8 = undefined;
        var types: [n]type = undefined;
        var attrs: [n]std.lang.Type.Struct.FieldAttributes = undefined;
        for (metac.fieldsOf(s), 0..) |f, i| {
            const FT = Resolved(f.type);
            names[i] = f.name;
            types[i] = FT;
            attrs[i] = .{
                // Types that survive untouched keep their defaults; secret
                // fields default to null; rebuilt subtrees lose theirs (a
                // snapshot always assigns every field anyway).
                .default_value_ptr = if (FT == f.type)
                    f.default_value_ptr
                else if (isSecret(f.type))
                    @ptrCast(&@as(?f.type.Value, null))
                else
                    null,
            };
        }
        const field_names = names;
        const field_types = types;
        const field_attrs = attrs;
        return @Struct(.auto, null, &field_names, &field_types, &field_attrs);
    }
}

/// A point-in-time copy of `src` with every slot collapsed to `?U`.
/// Write-once semantics make the copy permanently safe: a resolved value is
/// never freed or replaced, so the snapshot's slices stay valid.
pub fn snapshot(comptime T: type, src: *const T) Resolved(T) {
    if (comptime isSecret(T)) return src.get();
    if (comptime Resolved(T) == T) return src.*;
    var out: Resolved(T) = undefined;
    inline for (metac.fields(T)) |f| {
        @field(out, f.name) = snapshot(f.type, &@field(src, f.name));
    }
    return out;
}

/// Rebuild a *driver's* plain config type with the named field paths
/// secretized: the field's `U` becomes `Secret(U)`. Used only in the app
/// schema — the driver package never sees the transformed type; the
/// completing factory (`resolver.Provide`) materializes the plain type back
/// for it. Secretized fields and their ancestor structs lose their defaults
/// (the reference must come from the JSON).
pub fn Secretize(comptime T: type, comptime paths: []const []const u8) type {
    comptime {
        @setEvalBranchQuota(1_000_000);
        if (paths.len == 0) return T;
        if (@typeInfo(T) != .@"struct")
            @compileError("kw-config: Secretize target must be a struct, got " ++ @typeName(T));
        const s = @typeInfo(T).@"struct";
        if (s.is_tuple or s.layout != .auto)
            @compileError("kw-config: Secretize target must be a plain struct, got " ++ @typeName(T));

        // Every path must land on a real field.
        for (paths) |p| {
            const head = if (std.mem.findScalar(u8, p, '.')) |i| p[0..i] else p;
            if (!@hasField(T, head))
                @compileError("kw-config: Secretize path '" ++ p ++ "' does not exist in " ++ @typeName(T));
        }

        const n = metac.fieldsOf(s).len;
        var names: [n][:0]const u8 = undefined;
        var types: [n]type = undefined;
        var attrs: [n]std.lang.Type.Struct.FieldAttributes = undefined;
        for (metac.fieldsOf(s), 0..) |f, i| {
            var leaf = false;
            var tails: []const []const u8 = &.{};
            for (paths) |p| {
                if (std.mem.findScalar(u8, p, '.')) |idx| {
                    if (std.mem.eql(u8, p[0..idx], f.name)) tails = tails ++ &[_][]const u8{p[idx + 1 ..]};
                } else if (std.mem.eql(u8, p, f.name)) {
                    leaf = true;
                }
            }
            if (leaf and tails.len > 0)
                @compileError("kw-config: Secretize path '" ++ f.name ++ "' is both a leaf and a prefix");
            const FT = if (leaf) Secret(f.type) else Secretize(f.type, tails);
            names[i] = f.name;
            types[i] = FT;
            attrs[i] = .{ .default_value_ptr = if (FT == f.type) f.default_value_ptr else null };
        }
        const field_names = names;
        const field_types = types;
        const field_attrs = attrs;
        return @Struct(.auto, null, &field_names, &field_types, &field_attrs);
    }
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "fromRef accepts @refs and rejects everything else" {
    const S = Secret([]const u8);
    const slot = try S.fromRef("@api/token");
    try testing.expectEqualStrings("api/token", slot.identifier);
    try testing.expect(slot.get() == null);

    try testing.expectError(error.InvalidSecretReference, S.fromRef("api/token"));
    try testing.expectError(error.InvalidSecretReference, S.fromRef("@"));
    try testing.expectError(error.InvalidSecretReference, S.fromRef(""));
    try testing.expectError(error.InvalidSecretReference, S.fromRef("@@escaped"));
    try testing.expectError(error.InvalidSecretReference, S.fromRef("@bad\"quote"));
    try testing.expectError(error.InvalidSecretReference, S.fromRef("@bad\nline"));
}

test "slot is write-once and reads back what was written" {
    var slot = try Secret(u32).fromRef("@n");
    try testing.expect(!slot.isResolved());
    try testing.expect(slot.get() == null);

    try testing.expect(slot.set(17));
    try testing.expect(slot.isResolved());
    try testing.expectEqual(@as(?u32, 17), slot.get());

    // Re-delivery loses.
    try testing.expect(!slot.set(99));
    try testing.expectEqual(@as(?u32, 17), slot.get());
}

const TestConfig = struct {
    name: []const u8 = "plain",
    app: struct {
        token: Secret([]const u8),
        pin: Secret(u32),
        greeting: []const u8 = "hi",
    },
    nested: struct {
        inner: struct {
            key: Secret([]const u8),
        },
        depth: u8 = 3,
    },
};

test "jsonParse builds slots from @refs through the ordinary config parse" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const parsed = try std.json.parseFromSliceLeaky(TestConfig, arena.allocator(),
        \\{
        \\  "app": { "token": "@api/token", "pin": "@api/pin" },
        \\  "nested": { "inner": { "key": "@deep/key" } }
        \\}
    , .{ .allocate = .alloc_always });

    try testing.expectEqualStrings("api/token", parsed.app.token.identifier);
    try testing.expectEqualStrings("api/pin", parsed.app.pin.identifier);
    try testing.expectEqualStrings("deep/key", parsed.nested.inner.key.identifier);
    try testing.expect(parsed.app.token.get() == null);
    try testing.expectEqualStrings("hi", parsed.app.greeting);
}

test "jsonParse rejects non-reference values as a config error" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    try testing.expectError(error.UnexpectedToken, std.json.parseFromSliceLeaky(
        TestConfig,
        arena.allocator(),
        \\{
        \\  "app": { "token": "hunter2", "pin": "@api/pin" },
        \\  "nested": { "inner": { "key": "@deep/key" } }
        \\}
    ,
        .{ .allocate = .alloc_always },
    ));
}

test "jsonStringify emits the reference and never the value" {
    var slot = try Secret([]const u8).fromRef("@api/token");
    try testing.expect(slot.set("hunter2"));

    var buf: [128]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    var json = std.json.fmt(slot, .{});
    try json.format(&w);
    const out = w.buffered();

    try testing.expectEqualStrings("\"@api/token\"", out);
    try testing.expect(std.mem.find(u8, out, "hunter2") == null);
}

test "bindings walks every secret path in order" {
    const bs = comptime bindings(TestConfig);
    comptime std.debug.assert(bs.len == 3);
    try testing.expectEqualStrings("app.token", bs[0].path);
    comptime std.debug.assert(bs[0].Value == []const u8);
    try testing.expectEqualStrings("app.pin", bs[1].path);
    comptime std.debug.assert(bs[1].Value == u32);
    try testing.expectEqualStrings("nested.inner.key", bs[2].path);
}

test "Resolved is identity for secret-free types and ?T for slots" {
    const Plain = struct { a: u32, b: []const u8 };
    comptime std.debug.assert(Resolved(Plain) == Plain);
    comptime std.debug.assert(Resolved(Secret(u32)) == ?u32);

    const R = Resolved(TestConfig);
    comptime std.debug.assert(@FieldType(@FieldType(R, "app"), "token") == ?[]const u8);
    comptime std.debug.assert(@FieldType(@FieldType(R, "app"), "pin") == ?u32);
    comptime std.debug.assert(@FieldType(@FieldType(R, "app"), "greeting") == []const u8);
}

test "snapshot reflects resolution state at the time of the copy" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var conf = try std.json.parseFromSliceLeaky(TestConfig, arena.allocator(),
        \\{
        \\  "app": { "token": "@api/token", "pin": "@api/pin" },
        \\  "nested": { "inner": { "key": "@deep/key" } }
        \\}
    , .{ .allocate = .alloc_always });

    const before = snapshot(TestConfig, &conf);
    try testing.expect(before.app.token == null);
    try testing.expect(before.app.pin == null);
    try testing.expectEqualStrings("hi", before.app.greeting);

    try testing.expect(conf.app.token.set("hunter2"));
    try testing.expect(conf.app.pin.set(1234));

    const after = snapshot(TestConfig, &conf);
    try testing.expectEqualStrings("hunter2", after.app.token.?);
    try testing.expectEqual(@as(?u32, 1234), after.app.pin);
    // The earlier snapshot is unaffected — it is a copy.
    try testing.expect(before.app.token == null);
}

test "fieldAt addresses nested slots" {
    var conf: TestConfig = undefined;
    conf.nested.inner.key = try Secret([]const u8).fromRef("@deep/key");
    const slot = fieldAt(TestConfig, "nested.inner.key", &conf);
    try testing.expectEqualStrings("deep/key", slot.identifier);
    comptime std.debug.assert(@TypeOf(slot) == *Secret([]const u8));
}

const FakeDriverConfig = struct {
    host: []const u8 = "localhost",
    port: u16 = 8080,
    tls: struct {
        cert: []const u8 = "",
        key_passphrase: []const u8 = "",
    } = .{},

    pub fn portDoubled(self: @This()) u32 {
        return @as(u32, self.port) * 2;
    }
};

test "Secretize replaces exactly the named paths and keeps the rest" {
    const S = Secretize(FakeDriverConfig, &.{"tls.key_passphrase"});
    comptime std.debug.assert(@FieldType(S, "host") == []const u8);
    comptime std.debug.assert(@FieldType(S, "port") == u16);
    const Tls = @FieldType(S, "tls");
    comptime std.debug.assert(@FieldType(Tls, "cert") == []const u8);
    comptime std.debug.assert(isSecret(@FieldType(Tls, "key_passphrase")));
    comptime std.debug.assert(@FieldType(Tls, "key_passphrase") == Secret([]const u8));

    // Identity when no paths are given.
    comptime std.debug.assert(Secretize(FakeDriverConfig, &.{}) == FakeDriverConfig);
}

test "Secretized type parses from JSON with the reference required" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const S = Secretize(FakeDriverConfig, &.{"tls.key_passphrase"});
    const parsed = try std.json.parseFromSliceLeaky(S, arena.allocator(),
        \\{ "tls": { "cert": "/etc/cert.pem", "key_passphrase": "@tls/passphrase" } }
    , .{ .allocate = .alloc_always });

    try testing.expectEqualStrings("localhost", parsed.host);
    try testing.expectEqualStrings("/etc/cert.pem", parsed.tls.cert);
    try testing.expectEqualStrings("tls/passphrase", parsed.tls.key_passphrase.identifier);
}

test "threaded set against snapshot readers" {
    const S = struct { slot: Secret(u64) };
    var conf = S{ .slot = try Secret(u64).fromRef("@n") };

    const Reader = struct {
        fn run(c: *S, stop: *std.atomic.Value(bool)) void {
            while (!stop.load(.acquire)) {
                const snap = snapshot(S, c);
                if (snap.slot) |v| std.debug.assert(v == 0xDEAD_BEEF_CAFE_F00D);
            }
        }
    };

    var stop = std.atomic.Value(bool).init(false);
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Reader.run, .{ &conf, &stop });

    std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    try testing.expect(conf.slot.set(0xDEAD_BEEF_CAFE_F00D));
    std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};

    stop.store(true, .release);
    for (&threads) |*t| t.join();

    try testing.expectEqual(@as(?u64, 0xDEAD_BEEF_CAFE_F00D), conf.slot.get());
}

// Ref all decls — Secret/Resolved/Secretize are generics, exercised by
// manual instantiation; the walks and accessors are comptime and covered by
// the tests above.
comptime {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(Secret([]const u8));
    std.testing.refAllDecls(Secret(u32));
    _ = bindings(TestConfig);
    _ = Resolved(TestConfig);
    _ = Secretize(FakeDriverConfig, &.{"host"});
}
