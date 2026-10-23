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
const metac = @import("meta_compat.zig");

const Blake3 = std.crypto.hash.Blake3;

pub const Digest = struct {
    len: usize,
    blake3: [Blake3.digest_length]u8,

    pub fn hex(self: Digest) [Blake3.digest_length * 2]u8 {
        return std.fmt.bytesToHex(self.blake3, .lower);
    }
};

fn isBytes(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .array => |a| a.child == u8,
        .pointer => |p| switch (p.size) {
            .slice => p.child == u8,
            .one => switch (@typeInfo(p.child)) {
                .array => |a| a.child == u8,
                else => false,
            },
            else => false,
        },
        else => false,
    };
}

/// Wraps a route argument whose content must never reach the event record.
pub fn Redacted(comptime T: type) type {
    return struct {
        value: T,

        const Self = @This();

        pub const kwev_redacted = true;
        pub const Inner = T;

        pub fn init(v: T) Self {
            return .{ .value = v };
        }

        pub fn digest(self: Self) Digest {
            if (comptime isBytes(T)) {
                const bytes: []const u8 = self.value[0..];
                var out: [Blake3.digest_length]u8 = undefined;
                Blake3.hash(bytes, &out, .{});
                return .{ .len = bytes.len, .blake3 = out };
            }
            var sink = std.Io.Writer.Discarding.init(&.{});
            var buf: [256]u8 = undefined;
            var hashed = std.Io.Writer.Hashed(Blake3).initHasher(&sink.writer, Blake3.init(.{}), &buf);
            std.zon.stringify.serializeArbitraryDepth(
                self.value,
                .{ .whitespace = false, .emit_default_optional_fields = false },
                &hashed.writer,
            ) catch unreachable;
            hashed.writer.flush() catch unreachable;
            var out: [Blake3.digest_length]u8 = undefined;
            hashed.hasher.final(&out);
            return .{ .len = @intCast(sink.fullCount()), .blake3 = out };
        }

        pub fn kwevSerialize(self: Self, s: *std.zon.Serializer) std.zon.Serializer.Error!void {
            const d = self.digest();
            var container = try s.beginStruct(.{ .whitespace_style = .{ .fields = 2 } });
            try container.field("len", d.len, .{});
            try container.field("blake3", @as([]const u8, &d.hex()), .{});
            try container.end();
        }
    };
}

inline fn hasHook(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => @hasDecl(T, "kwevSerialize"),
        else => false,
    };
}

pub inline fn containsRedacted(comptime T: type) bool {
    comptime {
        @setEvalBranchQuota(1_000_000);
        return containsRedactedInner(T, &.{});
    }
}

fn containsRedactedInner(comptime T: type, comptime prev_visited: []const type) bool {
    for (prev_visited) |V| {
        if (V == T) return false;
    }
    const visited = prev_visited ++ .{T};
    switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => {
            if (@hasDecl(T, "kwev_redacted")) return true;
        },
        else => {},
    }
    return switch (@typeInfo(T)) {
        .pointer => |p| containsRedactedInner(p.child, visited),
        .optional => |o| containsRedactedInner(o.child, visited),
        .array => |a| containsRedactedInner(a.child, visited),
        .vector => |v| containsRedactedInner(v.child, visited),
        .@"struct" => |s| for (metac.fieldsOf(s)) |f| {
            if (containsRedactedInner(f.type, visited)) break true;
        } else false,
        .@"union" => |u| for (metac.fieldsOf(u)) |f| {
            if (containsRedactedInner(f.type, visited)) break true;
        } else false,
        else => false,
    };
}

pub fn serialize(
    val: anytype,
    options: std.zon.stringify.SerializeOptions,
    w: *std.Io.Writer,
) std.zon.Serializer.Error!void {
    if (comptime !containsRedacted(@TypeOf(val))) {
        return std.zon.stringify.serializeArbitraryDepth(val, options, w);
    }
    var s: std.zon.Serializer = .{
        .writer = w,
        .options = .{ .whitespace = options.whitespace },
    };
    try value(&s, val, .{
        .emit_codepoint_literals = options.emit_codepoint_literals,
        .emit_strings_as_containers = options.emit_strings_as_containers,
        .emit_default_optional_fields = options.emit_default_optional_fields,
    });
}

pub fn value(s: *std.zon.Serializer, val: anytype, options: std.zon.Serializer.ValueOptions) std.zon.Serializer.Error!void {
    const T = @TypeOf(val);
    if (comptime hasHook(T)) return val.kwevSerialize(s);
    if (comptime !containsRedacted(T)) return s.valueArbitraryDepth(val, options);

    switch (@typeInfo(T)) {
        .pointer => |pointer| switch (pointer.size) {
            .slice => {
                var container = try s.beginTuple(.{ .whitespace_style = .{ .fields = val.len } });
                for (val) |item| try field(s, &container, item, options);
                try container.end();
            },
            .one => try value(s, val.*, options),
            else => comptime unreachable,
        },
        .array => {
            var container = try s.beginTuple(.{ .whitespace_style = .{ .fields = val.len } });
            for (val) |item| try field(s, &container, item, options);
            try container.end();
        },
        .@"struct" => |st| if (st.is_tuple) {
            var container = try s.beginTuple(.{ .whitespace_style = .{ .fields = metac.fieldsOf(st).len } });
            inline for (val) |item| try field(s, &container, item, options);
            try container.end();
        } else {
            const fields, const skipped: [metac.fieldsOf(st).len]bool = if (options.emit_default_optional_fields) b: {
                break :b .{ metac.fieldsOf(st).len, @splat(false) };
            } else b: {
                var fields = metac.fieldsOf(st).len;
                var skipped: [metac.fieldsOf(st).len]bool = @splat(false);
                inline for (metac.fieldsOf(st), &skipped) |field_info, *skip| {
                    if (field_info.default_value_ptr) |ptr| {
                        const default: *const field_info.type = @ptrCast(@alignCast(ptr));
                        if (std.meta.eql(@field(val, field_info.name), default.*)) {
                            skip.* = true;
                            fields -= 1;
                        }
                    }
                }
                break :b .{ fields, skipped };
            };
            var container = try s.beginStruct(.{ .whitespace_style = .{ .fields = fields } });
            inline for (metac.fieldsOf(st), skipped) |field_info, skip| {
                if (!skip) {
                    try container.fieldPrefix(field_info.name);
                    try value(s, @field(val, field_info.name), options);
                }
            }
            try container.end();
        },
        .@"union" => |un| {
            comptime std.debug.assert(un.tag_type != null);
            switch (val) {
                inline else => |pl, tag| if (@TypeOf(pl) == void)
                    try s.writer.print(".{s}", .{@tagName(tag)})
                else {
                    var container = try s.beginStruct(.{ .whitespace_style = .{ .fields = 1 } });
                    try container.fieldPrefix(@tagName(tag));
                    try value(s, pl, options);
                    try container.end();
                },
            }
        },
        .optional => if (val) |inner| {
            try value(s, inner, options);
        } else {
            try s.writer.writeAll("null");
        },
        .vector => |vector| {
            var container = try s.beginTuple(.{ .whitespace_style = .{ .fields = vector.len } });
            for (0..vector.len) |i| try field(s, &container, val[i], options);
            try container.end();
        },
        else => comptime unreachable,
    }
}

fn field(
    s: *std.zon.Serializer,
    container: *std.zon.Serializer.Tuple,
    val: anytype,
    options: std.zon.Serializer.ValueOptions,
) std.zon.Serializer.Error!void {
    try container.fieldPrefix();
    try value(s, val, options);
}

const marker = "MARKER-DO-NOT-RECORD-7f3a";

fn expectSerialized(expected: []const u8, val: anytype) !void {
    var buf: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try serialize(val, .{ .whitespace = false, .emit_default_optional_fields = false }, &w);
    try std.testing.expectEqualStrings(expected, w.buffered());
}

fn blake3Hex(bytes: []const u8) [64]u8 {
    var out: [32]u8 = undefined;
    Blake3.hash(bytes, &out, .{});
    return std.fmt.bytesToHex(out, .lower);
}

fn fingerprint(buf: []u8, str: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buf, ".{{.len={d},.blake3=\"{s}\"}}", .{ str.len, &blake3Hex(str) });
}

test "Redacted bytes: digest is len + blake3 of the raw bytes" {
    const r = Redacted([]const u8).init(marker);
    const d = r.digest();
    try std.testing.expectEqual(marker.len, d.len);
    try std.testing.expectEqualStrings(&blake3Hex(marker), &d.hex());
    try std.testing.expectEqualStrings(marker, r.value);
}

test "Redacted non-bytes: digest is over the canonical zon encoding" {
    const P = struct { a: u32, b: []const u8 };
    const r = Redacted(P).init(.{ .a = 7, .b = "x" });
    const d = r.digest();
    const encoded = ".{.a=7,.b=\"x\"}";
    try std.testing.expectEqual(encoded.len, d.len);
    try std.testing.expectEqualStrings(&blake3Hex(encoded), &d.hex());
}

test "serialize: a Redacted member is written as its fingerprint, siblings verbatim" {
    const Args = struct {
        id: u32,
        secret: Redacted([]const u8),
        note: []const u8,
    };
    const args = Args{ .id = 42, .secret = .init(marker), .note = "public" };
    var buf: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try serialize(args, .{ .whitespace = false, .emit_default_optional_fields = false }, &w);
    const out = w.buffered();

    var eb: [256]u8 = undefined;
    const expected = try std.fmt.bufPrint(&eb, ".{{.id=42,.secret=.{{.len=25,.blake3=\"{s}\"}},.note=\"public\"}}", .{&blake3Hex(marker)});
    try std.testing.expectEqualStrings(expected, out);
    try std.testing.expect(std.mem.find(u8, out, marker) == null);
    try std.testing.expect(containsRedacted(Args));
}

test "serialize: nested containers (union / optional / tuple / slice / array) reach the hook" {
    const R = Redacted([]const u8);
    const U = union(enum) { plain: u8, hidden: R, empty };
    const N = struct {
        u: U,
        o: ?R = null,
        t: struct { u8, R },
        s: []const R,
        a: [1]R,
        d: u8 = 3,
    };
    const rs = [_]R{.init("s0")};
    const n = N{
        .u = .{ .hidden = .init("u") },
        .t = .{ 1, .init("t") },
        .s = &rs,
        .a = .{.init("a")},
    };
    var fb: [5][128]u8 = undefined;
    const fu = try fingerprint(&fb[0], "u");
    const ft = try fingerprint(&fb[1], "t");
    const fs0 = try fingerprint(&fb[2], "s0");
    const fa = try fingerprint(&fb[3], "a");
    const fo = try fingerprint(&fb[4], "o");
    var eb: [1024]u8 = undefined;

    try expectSerialized(
        try std.fmt.bufPrint(&eb, ".{{.u=.{{.hidden={s}}},.t=.{{1,{s}}},.s=.{{{s}}},.a=.{{{s}}}}}", .{ fu, ft, fs0, fa }),
        n,
    );
    try expectSerialized(".empty", U{ .empty = {} });
    try expectSerialized(".{.plain=9}", U{ .plain = 9 });
    var with_o = n;
    with_o.o = .init("o");
    with_o.d = 4;
    try expectSerialized(
        try std.fmt.bufPrint(&eb, ".{{.u=.{{.hidden={s}}},.o={s},.t=.{{1,{s}}},.s=.{{{s}}},.a=.{{{s}}},.d=4}}", .{ fu, fo, ft, fs0, fa }),
        with_o,
    );
}

test "serialize: payloads without a Redacted member are byte-identical to std" {
    const P = struct { a: u32, b: []const u8, c: ?u8 = null, d: struct { x: [2]u8 } };
    const p = P{ .a = 1, .b = "hi", .d = .{ .x = .{ 1, 2 } } };
    try std.testing.expect(!containsRedacted(P));
    var expected: [256]u8 = undefined;
    var ew = std.Io.Writer.fixed(&expected);
    try std.zon.stringify.serializeArbitraryDepth(p, .{ .whitespace = false, .emit_default_optional_fields = false }, &ew);
    try expectSerialized(ew.buffered(), p);
}

test "containsRedacted: recursive types terminate" {
    const Node = struct { next: ?*const @This(), v: u8 };
    try std.testing.expect(!containsRedacted(Node));
    const RNode = struct { next: ?*const @This(), v: Redacted(u8) };
    try std.testing.expect(containsRedacted(RNode));
}

test "replay: the wire form does not parse back into the payload type (no fabricated value)" {
    const Args = struct { id: u32, secret: Redacted([]const u8) };
    var buf: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try serialize(Args{ .id = 1, .secret = .init(marker) }, .{ .whitespace = false, .emit_default_optional_fields = false }, &w);
    const wire = try std.testing.allocator.dupeSentinel(u8, w.buffered(), 0);
    defer std.testing.allocator.free(wire);

    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var diag: std.zon.parse.Diagnostics = undefined;
    try std.testing.expectError(
        error.ParseZon,
        std.zon.parse.fromSlice(Args, .{
            .gpa = std.testing.allocator,
            .arena = arena_state.allocator(),
            .source = wire,
            .diagnostics = &diag,
        }),
    );
    var dbuf: [256]u8 = undefined;
    var dw = std.Io.Writer.fixed(&dbuf);
    try dw.print("{f}", .{diag.fmt("wire.zon")});
    try std.testing.expect(std.mem.find(u8, dw.buffered(), "len") != null);
}

comptime {
    std.testing.refAllDecls(@This());
}
