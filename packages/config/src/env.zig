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

//! Environment-variable expansion over a loaded config.
//!
//! Some config values are per-user and per-login — a Unix socket under
//! `$XDG_RUNTIME_DIR`, a cache dir under `$HOME` — and do not belong as
//! literals in a shared file. `expand` walks an already-parsed config value
//! and rewrites every string field containing `${NAME}` with the variable's
//! value, so the ordinary loader keeps working unchanged (the same approach
//! `Secret(T)` takes: the schema type is the runtime type).
//!
//! Only the braced form `${NAME}` is recognised; a bare `$NAME` is left
//! alone so paths and shell-ish strings are not mangled by accident. A
//! referenced variable that is not set is a config error.

const std = @import("std");
const metac = @import("kw-core").meta;
const log = std.log.scoped(.kw_config);
const secret_field = @import("secret_field.zig");

pub const Error = error{ MissingEnvVar, UnterminatedEnvRef } || std.mem.Allocator.Error;

/// Expand `${NAME}` references in every string reachable from `value`,
/// allocating the rewritten strings from `allocator` (the config arena).
/// Strings without a reference are left untouched. `Secret(T)` slots and
/// non-slice pointers are skipped.
pub fn expand(comptime T: type, allocator: std.mem.Allocator, environ: *const std.process.Environ.Map, value: *T) Error!void {
    return expandWith(T, allocator, value, EnvironLookup{ .map = environ });
}

/// The variable lookup `expand` uses: the process environment map handed
/// down from `main` (Zig 0.17 has no process-global environment). Returns
/// an allocated copy of the value, or null when the variable is not set.
pub const EnvironLookup = struct {
    map: *const std.process.Environ.Map,

    pub fn lookup(self: EnvironLookup, allocator: std.mem.Allocator, name: []const u8) std.mem.Allocator.Error!?[]u8 {
        const value = self.map.get(name) orelse return null;
        return try allocator.dupe(u8, value);
    }
};

/// A plain function lookup, for tests and for apps that layer their own
/// variables; `expandWith` also accepts any value with a `lookup` method.
pub const Lookup = *const fn (std.mem.Allocator, []const u8) std.mem.Allocator.Error!?[]u8;

fn callLookup(lookup: anytype, allocator: std.mem.Allocator, name: []const u8) std.mem.Allocator.Error!?[]u8 {
    return switch (@typeInfo(@TypeOf(lookup))) {
        .@"fn", .pointer => lookup(allocator, name),
        else => lookup.lookup(allocator, name),
    };
}

/// `expand` with a caller-supplied lookup, for tests and for apps that want
/// to layer their own variables over the environment.
pub fn expandWith(comptime T: type, allocator: std.mem.Allocator, value: *T, lookup: anytype) Error!void {
    if (comptime secret_field.isSecret(T)) return;
    switch (@typeInfo(T)) {
        .pointer => |p| {
            if (p.size != .slice) return;
            if (p.child == u8) {
                if (try expandString(allocator, value.*, lookup)) |expanded| value.* = expanded;
                return;
            }
            // Slices of anything else: recurse into each element. The
            // elements are arena-owned, so writing through them is fine.
            if (comptime !isWritableElem(p)) return;
            for (value.*) |*item| try expandWith(p.child, allocator, @constCast(item), lookup);
        },
        .optional => |o| if (value.*) |*inner| try expandWith(o.child, allocator, inner, lookup),
        .array => |a| for (value) |*item| try expandWith(a.child, allocator, item, lookup),
        .@"struct" => |s| inline for (metac.fieldsOf(s)) |f| {
            if (!f.is_comptime) try expandWith(f.type, allocator, &@field(value.*, f.name), lookup);
        },
        .@"union" => |u| {
            if (u.tag_type == null) return;
            switch (value.*) {
                inline else => |*inner, tag| try expandWith(@FieldType(T, @tagName(tag)), allocator, inner, lookup),
            }
        },
        else => {},
    }
}

fn isWritableElem(comptime p: std.lang.Type.Pointer) bool {
    return switch (@typeInfo(p.child)) {
        .pointer, .optional, .array, .@"struct", .@"union" => true,
        else => false,
    };
}

/// Returns the expanded copy of `text`, or null when it holds no reference.
pub fn expandString(allocator: std.mem.Allocator, text: []const u8, lookup: anytype) Error!?[]u8 {
    if (std.mem.find(u8, text, "${") == null) return null;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var rest = text;
    while (std.mem.find(u8, rest, "${")) |start| {
        try out.appendSlice(allocator, rest[0..start]);
        const after = rest[start + 2 ..];
        const end = std.mem.findScalar(u8, after, '}') orelse {
            // warn, not err: the caller gets the error; an err log would fail the
            // 0.17 test runner for the tests that exercise these paths.
            log.warn("config: unterminated environment reference in '{s}'", .{text});
            return error.UnterminatedEnvRef;
        };
        const name = after[0..end];
        const val = try callLookup(lookup, allocator, name) orelse {
            log.warn("config: environment variable '{s}' referenced in '{s}' is not set", .{ name, text });
            return error.MissingEnvVar;
        };
        defer allocator.free(val);
        try out.appendSlice(allocator, val);
        rest = after[end + 1 ..];
    }
    try out.appendSlice(allocator, rest);
    return try out.toOwnedSlice(allocator);
}

// --- tests -----------------------------------------------------------------

fn testLookup(allocator: std.mem.Allocator, name: []const u8) std.mem.Allocator.Error!?[]u8 {
    if (std.mem.eql(u8, name, "XDG_RUNTIME_DIR")) return try allocator.dupe(u8, "/run/user/1000");
    if (std.mem.eql(u8, name, "EMPTY")) return try allocator.dupe(u8, "");
    return null;
}

test "expandString substitutes braced references and leaves bare dollars" {
    const allocator = std.testing.allocator;

    const a = (try expandString(allocator, "${XDG_RUNTIME_DIR}/kw-ide.sock", testLookup)).?;
    defer allocator.free(a);
    try std.testing.expectEqualStrings("/run/user/1000/kw-ide.sock", a);

    const b = (try expandString(allocator, "a${EMPTY}b${XDG_RUNTIME_DIR}", testLookup)).?;
    defer allocator.free(b);
    try std.testing.expectEqualStrings("ab/run/user/1000", b);

    try std.testing.expect((try expandString(allocator, "$XDG_RUNTIME_DIR/plain", testLookup)) == null);
    try std.testing.expect((try expandString(allocator, "no refs", testLookup)) == null);
}

test "expandString reports missing and unterminated references" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.MissingEnvVar, expandString(allocator, "${NOPE}", testLookup));
    try std.testing.expectError(error.UnterminatedEnvRef, expandString(allocator, "${XDG_RUNTIME_DIR", testLookup));
}

test "expandWith walks structs, optionals, slices and unions and skips secrets" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const Http = struct { host: []const u8 = "127.0.0.1", unix_path: ?[]const u8 = null };
    const Choice = union(enum) { none: void, path: []const u8 };
    const Conf = struct {
        http: Http = .{},
        dirs: []const []const u8 = &.{},
        token: secret_field.Secret([]const u8),
        choice: Choice = .none,
        pair: [2][]const u8 = .{ "x", "y" },
        count: u32 = 3,
    };

    const dirs = try allocator.dupe([]const u8, &.{ "${XDG_RUNTIME_DIR}/a", "literal" });
    var conf = Conf{
        .http = .{ .unix_path = "${XDG_RUNTIME_DIR}/kw-ide.sock" },
        .dirs = dirs,
        .token = try secret_field.Secret([]const u8).fromRef("@${XDG_RUNTIME_DIR}"),
        .choice = .{ .path = "${XDG_RUNTIME_DIR}/c" },
        .pair = .{ "${EMPTY}p", "q" },
    };

    try expandWith(Conf, allocator, &conf, testLookup);

    try std.testing.expectEqualStrings("127.0.0.1", conf.http.host);
    try std.testing.expectEqualStrings("/run/user/1000/kw-ide.sock", conf.http.unix_path.?);
    try std.testing.expectEqualStrings("/run/user/1000/a", conf.dirs[0]);
    try std.testing.expectEqualStrings("literal", conf.dirs[1]);
    try std.testing.expectEqualStrings("/run/user/1000/c", conf.choice.path);
    try std.testing.expectEqualStrings("p", conf.pair[0]);
    try std.testing.expectEqualStrings("q", conf.pair[1]);
    try std.testing.expectEqual(@as(u32, 3), conf.count);
    // The secret reference is wire identity, not a path: untouched.
    try std.testing.expect(!conf.token.isResolved());
}

comptime {
    std.testing.refAllDecls(@This());
}
