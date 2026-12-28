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

//! Deep copies of plain-data values.
//!
//! Scheduled event payloads ride the event queue by value, so anything they
//! point at must outlive the scheduling caller. `deepDupe` moves a value onto
//! an allocator the event owns and `deepFree` hands it back once the event is
//! done with it. Both walk the type at comptime and refuse anything whose
//! ownership they cannot reason about (single-item pointers, untagged unions,
//! allocators, `std.json.Value`).

const std = @import("std");
const metac = @import("meta_compat.zig");

const Allocator = std.mem.Allocator;

/// Recursively copy `value` so that no slice inside it aliases the original.
/// Accepts: ints, floats, bools, enums, void, `[]const T`/`[]T` (recursing
/// into T, sentinels preserved), optionals, structs and tuples (field-wise),
/// arrays, tagged unions (active field). Rejects at comptime, naming the
/// offending field: single-item pointers, many-item pointers, untagged
/// unions, `std.json.Value` ("not ownable; pre-serialize it"), and anything
/// with an allocator inside.
///
/// A failed dupe frees everything it had already copied before returning the
/// error, so callers never hold a partially-owned value.
pub fn deepDupe(alloc: Allocator, value: anytype) Allocator.Error!@TypeOf(value) {
    const T = @TypeOf(value);
    comptime check(T, @typeName(T), &.{});
    return dupeInner(alloc, value);
}

/// Free everything `deepDupe` allocated for `value`. Safe on a partially
/// duped value only through `deepDupe`'s own errdefer; callers always pass a
/// value that `deepDupe` returned.
pub fn deepFree(alloc: Allocator, value: anytype) void {
    const T = @TypeOf(value);
    comptime check(T, @typeName(T), &.{});
    freeInner(alloc, value);
}

/// Scalars that are copied by value and own nothing.
fn isScalar(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .int,
        .float,
        .bool,
        .void,
        .@"enum",
        .enum_literal,
        .comptime_int,
        .comptime_float,
        .null,
        .undefined,
        => true,
        else => false,
    };
}

/// Whether `deepDupe`/`deepFree` accept `T`. The non-erroring twin of the
/// check those two perform, for code that must stay compilable over types it
/// will never actually copy.
pub fn isOwnable(comptime T: type) bool {
    return comptime reject(T, @typeName(T), &.{}) == null;
}

/// Comptime walk that rejects unownable types with a dotted path into the
/// value. A visited list breaks cycles through slices of self-referential
/// types.
fn check(comptime T: type, comptime path: []const u8, comptime visited: []const type) void {
    if (reject(T, path, visited)) |msg| @compileError(msg);
}

/// Returns the rejection message for the first unownable type reachable
/// from `T`, or null when the whole value can be owned.
fn reject(comptime T: type, comptime path: []const u8, comptime visited: []const type) ?[]const u8 {
    for (visited) |V| if (V == T) return null;
    const seen = visited ++ .{T};

    if (T == std.json.Value) return path ++ ": std.json.Value is not ownable; pre-serialize it";
    if (T == Allocator) return path ++ ": contains an allocator";

    switch (@typeInfo(T)) {
        .int, .float, .bool, .void, .@"enum", .enum_literal, .comptime_int, .comptime_float, .null, .undefined => return null,
        .optional => |o| return reject(o.child, path ++ ".?", seen),
        .pointer => |p| switch (p.size) {
            .slice => return reject(p.child, path ++ "[]", seen),
            else => return path ++ ": " ++ @typeName(T) ++ " is a non-slice pointer; deepDupe cannot own it",
        },
        .array => |a| return reject(a.child, path ++ "[N]", seen),
        .@"struct" => |s| {
            for (metac.fieldsOf(s)) |f| {
                if (f.is_comptime) continue;
                if (reject(f.type, path ++ "." ++ f.name, seen)) |msg| return msg;
            }
            return null;
        },
        .@"union" => |u| {
            if (u.tag_type == null) return path ++ ": untagged union; deepDupe cannot pick the active field";
            for (metac.fieldsOf(u)) |f| {
                if (reject(f.type, path ++ "." ++ f.name, seen)) |msg| return msg;
            }
            return null;
        },
        else => return path ++ ": " ++ @typeName(T) ++ " cannot be deep-copied",
    }
}

fn dupeInner(alloc: Allocator, value: anytype) Allocator.Error!@TypeOf(value) {
    const T = @TypeOf(value);
    if (comptime isScalar(T)) return value;

    switch (@typeInfo(T)) {
        .optional => return if (value) |v| try dupeInner(alloc, v) else null,
        .pointer => |p| {
            const Child = p.child;
            const out = if (comptime p.sentinel()) |s|
                try alloc.allocSentinel(Child, value.len, s)
            else
                try alloc.alloc(Child, value.len);
            errdefer alloc.free(out);

            if (comptime isScalar(Child)) {
                @memcpy(out, value);
                return out;
            }

            var done: usize = 0;
            errdefer for (out[0..done]) |item| freeInner(alloc, item);
            for (value, out) |src, *dst| {
                dst.* = try dupeInner(alloc, src);
                done += 1;
            }
            return out;
        },
        .array => |a| {
            if (comptime a.len == 0 or isScalar(a.child)) return value;
            // Start from a shallow copy so the sentinel (if any) and the
            // not-yet-duped tail stay valid; only [0..done] is ours to free.
            var result = value;
            var done: usize = 0;
            errdefer for (result[0..done]) |item| freeInner(alloc, item);
            for (value, &result) |src, *dst| {
                dst.* = try dupeInner(alloc, src);
                done += 1;
            }
            return result;
        },
        .@"struct" => |s| {
            if (comptime metac.fieldsOf(s).len == 0) return value;
            var result = value;
            var completed: usize = 0;
            errdefer {
                inline for (metac.fieldsOf(s), 0..) |f, i| {
                    if (!f.is_comptime and i < completed) freeInner(alloc, @field(result, f.name));
                }
            }
            inline for (metac.fieldsOf(s), 0..) |f, i| {
                if (!f.is_comptime) {
                    @field(result, f.name) = try dupeInner(alloc, @field(value, f.name));
                }
                completed = i + 1;
            }
            return result;
        },
        .@"union" => switch (value) {
            inline else => |v, tag| return @unionInit(T, @tagName(tag), try dupeInner(alloc, v)),
        },
        else => comptime unreachable,
    }
}

fn freeInner(alloc: Allocator, value: anytype) void {
    const T = @TypeOf(value);
    if (comptime isScalar(T)) return;

    switch (@typeInfo(T)) {
        .optional => if (value) |v| freeInner(alloc, v),
        .pointer => |p| {
            if (comptime !isScalar(p.child)) {
                for (value) |item| freeInner(alloc, item);
            }
            alloc.free(value);
        },
        .array => |a| {
            if (comptime !isScalar(a.child)) {
                for (value) |item| freeInner(alloc, item);
            }
        },
        .@"struct" => |s| inline for (metac.fieldsOf(s)) |f| {
            if (!f.is_comptime) freeInner(alloc, @field(value, f.name));
        },
        .@"union" => switch (value) {
            inline else => |v| freeInner(alloc, v),
        },
        else => comptime unreachable,
    }
}

// --- tests -----------------------------------------------------------------

const Inner = struct {
    name: []const u8,
    tags: []const []const u8,
};

const Outer = struct {
    id: u32,
    inner: Inner,
    note: ?[]const u8,
};

/// The memory of an event on its way to the recorder. The recorder gets to it
/// after the calling event is over, when whatever the arguments pointed at may
/// be gone, so they are copied in here. It gives back a single pointer, the
/// event's: `allocator` frees everything with that.
pub const Record = struct {
    arena: std.heap.ArenaAllocator,

    pub fn create(backing: std.mem.Allocator) !*Record {
        const self = try backing.create(Record);
        self.* = .{ .arena = .init(backing) };
        return self;
    }

    pub fn deinit(self: *Record) void {
        const backing = self.arena.child_allocator;
        self.arena.deinit();
        backing.destroy(self);
    }

    pub fn allocator(self: *Record) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = std.mem.Allocator.noAlloc,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = free,
        } };
    }

    fn free(ptr: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize) void {
        const self: *Record = @ptrCast(@alignCast(ptr));
        self.deinit();
    }
};

/// A copy of `value` that points at nothing outside of `arena`. For what a
/// route can take as arguments, which the recorder can write out.
pub fn clone(arena: std.mem.Allocator, value: anytype) std.mem.Allocator.Error!@TypeOf(value) {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .pointer => |p| switch (p.size) {
            .slice => {
                const out = if (comptime p.sentinel()) |z| try arena.allocSentinel(p.child, value.len, z) else try arena.alloc(p.child, value.len);
                for (out, value) |*to, from| to.* = try clone(arena, from);
                return out;
            },
            .one => {
                if (comptime @typeInfo(p.child) == .@"opaque" or @typeInfo(p.child) == .@"fn") return value;
                const out = try arena.create(p.child);
                out.* = try clone(arena, value.*);
                return out;
            },
            else => return value,
        },
        .optional => return if (value) |v| try clone(arena, v) else null,
        .array => {
            var out = value;
            for (&out) |*v| v.* = try clone(arena, v.*);
            return out;
        },
        .@"struct" => |info| {
            if (comptime info.layout == .@"packed") return value;
            var out = value;
            inline for (comptime metac.fieldsOf(info)) |f| {
                if (comptime !f.is_comptime) @field(out, f.name) = try clone(arena, @field(value, f.name));
            }
            return out;
        },
        .@"union" => |info| {
            if (comptime info.tag_type == null) return value;
            switch (value) {
                inline else => |v, tag| return @unionInit(T, @tagName(tag), try clone(arena, v)),
            }
        },
        else => return value,
    }
}

test "deepDupe copies nested slices and the copy survives mutation of the original" {
    const alloc = std.testing.allocator;

    var name_buf = "alpha".*;
    var tag_a = "x".*;
    var tag_b = "yy".*;
    var tags_buf = [_][]const u8{ &tag_a, &tag_b };
    var note_buf = "hello".*;

    const original = Outer{
        .id = 7,
        .inner = .{ .name = &name_buf, .tags = &tags_buf },
        .note = &note_buf,
    };

    const copy = try deepDupe(alloc, original);
    defer deepFree(alloc, copy);

    // Nothing in the copy aliases the original.
    try std.testing.expect(copy.inner.name.ptr != original.inner.name.ptr);
    try std.testing.expect(copy.inner.tags.ptr != original.inner.tags.ptr);
    try std.testing.expect(copy.inner.tags[0].ptr != original.inner.tags[0].ptr);
    try std.testing.expect(copy.note.?.ptr != original.note.?.ptr);

    // Clobber the original's memory.
    @memset(&name_buf, '#');
    @memset(&tag_a, '#');
    @memset(&tag_b, '#');
    @memset(&note_buf, '#');
    tags_buf[0] = "zz";

    try std.testing.expectEqual(@as(u32, 7), copy.id);
    try std.testing.expectEqualStrings("alpha", copy.inner.name);
    try std.testing.expectEqual(@as(usize, 2), copy.inner.tags.len);
    try std.testing.expectEqualStrings("x", copy.inner.tags[0]);
    try std.testing.expectEqualStrings("yy", copy.inner.tags[1]);
    try std.testing.expectEqualStrings("hello", copy.note.?);
}

test "deepDupe handles a null optional and empty slices" {
    const alloc = std.testing.allocator;
    const original = Outer{
        .id = 1,
        .inner = .{ .name = "", .tags = &.{} },
        .note = null,
    };
    const copy = try deepDupe(alloc, original);
    defer deepFree(alloc, copy);
    try std.testing.expectEqual(@as(usize, 0), copy.inner.name.len);
    try std.testing.expectEqual(@as(usize, 0), copy.inner.tags.len);
    try std.testing.expect(copy.note == null);
}

test "deepDupe on a tuple call context" {
    const alloc = std.testing.allocator;
    const Ctx = struct { i64, []const u8, ?[]const u8 };

    var ev = "heartbeat".*;
    const original: Ctx = .{ -42, &ev, "{\"k\":1}" };
    const copy = try deepDupe(alloc, original);
    defer deepFree(alloc, copy);

    @memset(&ev, '!');
    try std.testing.expectEqual(@as(i64, -42), copy[0]);
    try std.testing.expectEqualStrings("heartbeat", copy[1]);
    try std.testing.expectEqualStrings("{\"k\":1}", copy[2].?);
}

test "deepDupe on tagged unions, arrays and sentinel slices" {
    const alloc = std.testing.allocator;
    const U = union(enum) {
        none: void,
        text: []const u8,
        pair: struct { a: [2][]const u8, z: [:0]const u8 },
    };

    var a0 = "one".*;
    const original = U{ .pair = .{ .a = .{ &a0, "two" }, .z = "zed" } };
    const copy = try deepDupe(alloc, original);
    defer deepFree(alloc, copy);

    @memset(&a0, '?');
    try std.testing.expectEqualStrings("one", copy.pair.a[0]);
    try std.testing.expectEqualStrings("two", copy.pair.a[1]);
    try std.testing.expectEqualStrings("zed", copy.pair.z);
    try std.testing.expectEqual(@as(u8, 0), copy.pair.z[copy.pair.z.len]);

    const none = try deepDupe(alloc, U{ .none = {} });
    defer deepFree(alloc, none);
    try std.testing.expect(none == .none);
}

test "deepDupe frees earlier fields when a later allocation fails" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 2 });
    const alloc = failing.allocator();

    const Three = struct { a: []const u8, b: []const u8, c: []const u8 };
    const original = Three{ .a = "aa", .b = "bb", .c = "cc" };
    try std.testing.expectError(error.OutOfMemory, deepDupe(alloc, original));
    // std.testing.allocator reports a leak if `a` or `b` were not released.
    try std.testing.expectEqual(failing.allocations, failing.deallocations);
}

test "deepDupe frees earlier elements when a later slice element fails" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 3 });
    const alloc = failing.allocator();

    const Item = struct { s: []const u8 };
    const items = [_]Item{ .{ .s = "1" }, .{ .s = "2" }, .{ .s = "3" } };
    const slice: []const Item = &items;
    // alloc #0 = outer slice, #1 = "1", #2 = "2", #3 = "3" fails.
    try std.testing.expectError(error.OutOfMemory, deepDupe(alloc, slice));
    try std.testing.expectEqual(failing.allocations, failing.deallocations);
}

test "isOwnable mirrors the comptime check" {
    try std.testing.expect(isOwnable(Outer));
    try std.testing.expect(isOwnable(struct { i64, []const u8, ?[]const u8 }));
    try std.testing.expect(!isOwnable(struct { v: std.json.Value }));
    try std.testing.expect(!isOwnable(struct { p: *u8 }));
    try std.testing.expect(!isOwnable(struct { a: Allocator }));
    try std.testing.expect(!isOwnable(union { a: u8, b: u16 }));
}

// Manual check: the following must fail to compile with a message naming the
// field. Uncomment to verify.
//
//     comptime {
//         const Bad = struct { v: std.json.Value };
//         _ = deepDupe(std.testing.allocator, Bad{ .v = .null });
//     }
//     // -> "owned.Bad.v: std.json.Value is not ownable; pre-serialize it"

comptime {
    std.testing.refAllDecls(@This());
}

test "Record copies everything behind a pointer and gives it all back" {
    const Args = struct {
        text: []const u8,
        none: ?[]const u8,
        some: ?[]const u8,
        list: []const struct { n: u8, s: []const u8 },
        one: *const u32,
        z: [:0]const u8,
        pick: union(enum) { a: []const u8, b: void },
        fixed: [2][]const u8,
    };
    var text = "text".*;
    var n: u32 = 7;
    const E = struct { args: Args };
    const owner = try Record.create(std.testing.allocator);
    const heap = try owner.arena.allocator().create(E);
    heap.args = try clone(owner.arena.allocator(), Args{
        .text = &text,
        .none = null,
        .some = text[1..],
        .list = &.{ .{ .n = 1, .s = text[0..1] }, .{ .n = 2, .s = "" } },
        .one = &n,
        .z = "zero",
        .pick = .{ .a = text[2..] },
        .fixed = .{ text[0..2], text[2..] },
    });
    @memset(&text, 'x');
    n = 0;
    const got = heap.args;
    try std.testing.expectEqualStrings("text", got.text);
    try std.testing.expectEqual(null, got.none);
    try std.testing.expectEqualStrings("ext", got.some.?);
    try std.testing.expectEqual(2, got.list[1].n);
    try std.testing.expectEqualStrings("t", got.list[0].s);
    try std.testing.expectEqual(7, got.one.*);
    try std.testing.expectEqualStrings("zero", got.z);
    try std.testing.expectEqualStrings("xt", got.pick.a);
    try std.testing.expectEqualStrings("te", got.fixed[0]);
    // The testing allocator says so if this doesn't free it all.
    owner.allocator().destroy(heap);
}
