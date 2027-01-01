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

//! A tool's arguments: a struct whose fields a model fills in. It becomes the
//! JSON Schema that the model reads, and what the model sends is read into it.
//!
//! ```zig
//! const Search = struct {
//!     service: ?[]const u8 = null,
//!     order: enum { newest, slowest } = .newest,
//!     limit: u32 = 20,
//!
//!     pub const docs = .{
//!         .service = "Only this service, by its whole name.",
//!         .order = "What comes first.",
//!         .limit = "How many at most.",
//!     };
//! };
//! ```
//!
//! Every field needs its line in `docs`, and one without a default has to be
//! given. Fields are `bool`, integers, floats, `[]const u8`, enums, or one of
//! these or null.

const std = @import("std");
const core = @import("kw-core");

const json = std.json;
const meta = core.meta;
const Allocator = std.mem.Allocator;

/// Writes the JSON Schema of `T`.
pub fn writeSchema(comptime T: type, s: *json.Stringify) !void {
    try s.beginObject();
    try s.objectField("type");
    try s.write("object");
    try s.objectField("properties");
    try s.beginObject();
    inline for (comptime meta.fields(T)) |f| {
        if (!@hasDecl(T, "docs") or !@hasField(@TypeOf(T.docs), f.name)) @compileError("The argument '" ++ f.name ++ "' has no line in `docs`, which is all that a model knows of it.");
        try s.objectField(f.name);
        try s.beginObject();
        try writeType(Given(f.type), s);
        try s.objectField("description");
        try s.write(@as([]const u8, @field(T.docs, f.name)));
        if (comptime f.defaultValue()) |default| if (comptime @typeInfo(f.type) != .optional) {
            try s.objectField("default");
            try s.write(default);
        };
        try s.endObject();
    }
    try s.endObject();
    try s.objectField("required");
    try s.beginArray();
    inline for (comptime meta.fields(T)) |f| if (comptime f.defaultValue() == null) try s.write(f.name);
    try s.endArray();
    try s.objectField("additionalProperties");
    try s.write(false);
    try s.endObject();
}

fn Given(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .optional => |o| o.child,
        else => T,
    };
}

fn writeType(comptime T: type, s: *json.Stringify) !void {
    try s.objectField("type");
    switch (@typeInfo(T)) {
        .bool => try s.write("boolean"),
        .int => |i| {
            try s.write("integer");
            if (i.signedness == .unsigned) {
                try s.objectField("minimum");
                try s.write(0);
            }
        },
        .float => try s.write("number"),
        .@"enum" => {
            try s.write("string");
            try s.objectField("enum");
            try s.beginArray();
            inline for (comptime meta.enumFields(T)) |f| try s.write(@as([]const u8, f.name));
            try s.endArray();
        },
        else => if (T == []const u8) try s.write("string") else @compileError("A tool can't take a " ++ @typeName(T)),
    }
}

pub fn Parsed(comptime T: type) type {
    return union(enum) {
        value: T,
        /// What is wrong with them, for the model to do better.
        wrong: []const u8,
    };
}

/// Reads what a model sent. Null is the same as not given.
pub fn parse(comptime T: type, arena: Allocator, given: ?json.Value) Allocator.Error!Parsed(T) {
    const fields = comptime meta.fields(T);
    var out: T = undefined;
    var seen: [fields.len]bool = @splat(false);
    inline for (fields) |f| {
        if (comptime f.defaultValue()) |default| @field(out, f.name) = default;
    }
    if (given) |value| switch (value) {
        .null => {},
        .object => |object| {
            var it = object.iterator();
            next: while (it.next()) |e| {
                inline for (fields, 0..) |f, i| {
                    if (std.mem.eql(u8, e.key_ptr.*, f.name)) {
                        if (e.value_ptr.* == .null) continue :next;
                        @field(out, f.name) = read(Given(f.type), e.value_ptr.*) orelse
                            return .{ .wrong = try arena.print("{s} has to be {s}.", .{ f.name, comptime expected(Given(f.type)) }) };
                        seen[i] = true;
                        continue :next;
                    }
                }
                return .{ .wrong = try arena.print("There is no argument {s}, only {s}.", .{ e.key_ptr.*, comptime names(T) }) };
            }
        },
        else => return .{ .wrong = "The arguments have to be an object." },
    };
    inline for (fields, 0..) |f, i| {
        if (comptime f.defaultValue() == null) if (!seen[i]) return .{ .wrong = f.name ++ " is missing." };
    }
    return .{ .value = out };
}

fn read(comptime T: type, v: json.Value) ?T {
    return switch (@typeInfo(T)) {
        .bool => if (v == .bool) v.bool else null,
        .int => switch (v) {
            .integer => |n| std.math.cast(T, n),
            // 20.0 is a whole number in JSON.
            .float => |x| if (x == @trunc(x) and @abs(x) < 1 << 53) std.math.cast(T, @as(i64, @trunc(x))) else null,
            else => null,
        },
        .float => switch (v) {
            .integer => |n| @floatFromInt(n),
            .float => |x| @floatCast(x),
            else => null,
        },
        .@"enum" => if (v == .string) std.meta.stringToEnum(T, v.string) else null,
        else => if (v == .string) v.string else null,
    };
}

fn expected(comptime T: type) []const u8 {
    return switch (@typeInfo(T)) {
        .bool => "true or false",
        .int => |i| if (i.signedness == .unsigned) "a whole number from 0 on" else "a whole number",
        .float => "a number",
        .@"enum" => "one of " ++ names(T),
        else => "text",
    };
}

fn names(comptime T: type) []const u8 {
    comptime {
        var out: []const u8 = "";
        for (meta.fields(T)) |f| out = out ++ (if (out.len > 0) ", " else "") ++ f.name;
        return if (out.len > 0) out else "none at all";
    }
}

comptime {
    std.testing.refAllDecls(@This());
}

const Example = struct {
    id: []const u8,
    service: ?[]const u8 = null,
    order: enum { newest, slowest } = .newest,
    limit: u32 = 20,
    share: f64 = 0.5,
    all: bool = false,

    pub const docs = .{ .id = "Which.", .service = "Whose.", .order = "What first.", .limit = "How many.", .share = "How much.", .all = "Even \"those\"." };
};

test writeSchema {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var s: json.Stringify = .{ .writer = &out.writer, .options = .{} };
    try writeSchema(Example, &s);
    try std.testing.expectEqualStrings(
        \\{"type":"object","properties":{"id":{"type":"string","description":"Which."},
    ++
        \\"service":{"type":"string","description":"Whose."},
    ++
        \\"order":{"type":"string","enum":["newest","slowest"],"description":"What first.","default":"newest"},
    ++
        \\"limit":{"type":"integer","minimum":0,"description":"How many.","default":20},
    ++
        \\"share":{"type":"number","description":"How much.","default":0.5},
    ++
        \\"all":{"type":"boolean","description":"Even \"those\".","default":false}},
    ++
        \\"required":["id"],"additionalProperties":false}
    , out.written());
}

test parse {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = std.testing;
    const good = (try parse(Example, a, try json.parseFromSliceLeaky(json.Value, a,
        \\{"id":"x","service":null,"order":"slowest","limit":7.0,"share":1,"all":true}
    , .{}))).value;
    try t.expectEqualStrings("x", good.id);
    try t.expectEqual(null, good.service);
    try t.expect(good.order == .slowest and good.limit == 7 and good.share == 1 and good.all);
    for ([_][2][]const u8{
        .{ "{}", "id is missing." },
        .{ "{\"id\":null}", "id is missing." },
        .{ "{\"id\":7}", "id has to be text." },
        .{ "{\"id\":\"x\",\"limit\":-1}", "limit has to be a whole number from 0 on." },
        .{ "{\"id\":\"x\",\"limit\":1.5}", "limit has to be a whole number from 0 on." },
        .{ "{\"id\":\"x\",\"limit\":1e300}", "limit has to be a whole number from 0 on." },
        .{ "{\"id\":\"x\",\"order\":\"oldest\"}", "order has to be one of newest, slowest." },
        .{ "{\"id\":\"x\",\"name\":1}", "There is no argument name, only id, service, order, limit, share, all." },
        .{ "[]", "The arguments have to be an object." },
    }) |c| try t.expectEqualStrings(c[1], (try parse(Example, a, try json.parseFromSliceLeaky(json.Value, a, c[0], .{}))).wrong);
    const Nothing = struct {
        pub const docs = .{};
    };
    try t.expect((try parse(Nothing, a, null)) == .value);
}
