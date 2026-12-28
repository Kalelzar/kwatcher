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
const compat = @import("meta_compat.zig");

// Array-of-structs views over 0.17's struct-of-arrays `@typeInfo` (see meta_compat.zig).
pub const Field = compat.Field;
pub const fields = compat.fields;
pub const EnumField = compat.EnumField;
pub const enumFields = compat.enumFields;
pub const isExhaustive = compat.isExhaustive;
pub const Param = compat.Param;
pub const params = compat.params;
pub const declNames = compat.declNames;
pub const repeat = compat.repeat;
pub const fieldsOf = compat.fieldsOf;
pub const enumFieldsOf = compat.enumFieldsOf;
pub const paramsOf = compat.paramsOf;
pub const refAllDeclsRecursive = compat.refAllDeclsRecursive;

/// Constructs a new list that is in reverse.
/// FIXME: Consider implementing a variation that constructs a
/// comptime iterator over the list so we don't blow out the
/// quota as much.
pub fn reverse(comptime r: []const type) []const type {
    const o = comptime blk: {
        var o: [r.len]type = undefined;
        for (0..r.len) |ri| {
            const i = r.len - ri - 1;
            o[i] = r[ri];
        }
        break :blk o;
    };
    return &o;
}

/// Flattens the given type into a []const type
pub fn flatten(r: anytype) []const type {
    const T = @TypeOf(r);
    if (comptime T == []type) {
        return r;
    }
    if (comptime T == []const type) {
        return r;
    }
    if (comptime T == type) {
        return &.{r};
    }
    const t = comptime blk: {
        var t: []const type = &.{};
        for (r) |rr| {
            const f: []const type = flatten(rr);
            t = t ++ f;
        }

        break :blk t;
    };

    return t;
}

/// Construct the smallest unsigned integer type that will fit the given value.
pub fn UIntShrink(comptime i: anytype) type {
    comptime {
        const leading_zeroes = @clz(i);

        return @Int(.unsigned, @bitSizeOf(@TypeOf(i)) - leading_zeroes);
    }
}

/// Truncate a value to fit to
pub inline fn shrinkInt(comptime i: anytype) UIntShrink(i) {
    return @intCast(i);
}

/// Shrink the backing type of an enum down.
/// NOTE: This will discard any decls on the enum.
pub inline fn shrinkEnum(comptime e: type, comptime max: anytype) type {
    const ti = @typeInfo(e);
    switch (ti) {
        .@"enum" => |et| {
            const Tag = UIntShrink(max);
            var values: [et.field_values.len]Tag = undefined;
            for (et.field_values, 0..) |v, i| values[i] = v;
            const field_values = values;
            return @Enum(Tag, et.mode, et.field_names, &field_values);
        },
        else => @compileError("Only enums can have their underlying type shrunk."),
    }
}

/// Gets the tag type of an enum.
pub fn tagOf(comptime Enum: type) type {
    const ti = @typeInfo(Enum);
    switch (ti) {
        .@"enum" => |e| {
            return e.tag_type;
        },
        else => @compileError("Cannot retrieve the type of " ++ @typeName(Enum) ++ ". Not an enum."),
    }
}

/// Gets the max value of an enum.
pub fn lastOf(comptime Enum: type) tagOf(Enum) {
    const enum_fields = metac.enumFields(Enum);
    if (enum_fields.len == 0) return 0;
    var max: tagOf(Enum) = std.math.minInt(tagOf(Enum));
    inline for (enum_fields) |f| {
        max = @max(max, f.value);
    }
    return max;
}

/// Gets the amount of elements in an enum.
pub fn count(comptime Enum: type) tagOf(Enum) {
    return @typeInfo(Enum).@"enum".field_names.len;
}

/// Gets the min value of an enum.
pub fn firstOf(comptime Enum: type) tagOf(Enum) {
    const values = @typeInfo(Enum).@"enum".field_values;
    if (values.len == 0) return 0;
    var min: tagOf(Enum) = std.math.maxInt(tagOf(Enum));
    inline for (values) |v| {
        min = @min(min, v);
    }
    return min;
}

/// Constructs an enum containing a single literal from a string.
pub fn EnumLiteral(comptime string: []const u8) type {
    const name: [:0]const u8 = @ptrCast(string ++ .{0});
    return @Enum(u1, .exhaustive, &.{name}, &[_]u1{0});
}

pub fn enumLiteral(comptime string: []const u8) EnumLiteral(string) {
    return @fromBackingInt(@intCast(0));
}

/// Verifies that an enum contains the given key.
pub fn hasKey(comptime E: type, comptime v: anytype) bool {
    const eTi = @typeInfo(E);
    const vTi = @typeInfo(@TypeOf(v));

    if (comptime vTi != .enum_literal and vTi != .@"enum") {
        @compileError("A key value needs to be an enum literal, got " ++ @tagName(vTi));
    }

    switch (eTi) {
        .@"enum" => |e| {
            const vname = @tagName(v);
            inline for (metac.enumFieldsOf(e)) |f| {
                if (std.mem.eql(u8, f.name, vname)) {
                    return true;
                }
            }
            return false;
        },
        inline else => |e| @compileError("You cannot check key existance on a '" ++ @tagName(std.meta.activeTag(e)) ++ "'. Only enums are supported."),
    }
}

/// Gets a list of all enum values.
pub fn arrayFromEnum(comptime E: type) []const E {
    const ti = @typeInfo(E);
    switch (ti) {
        inline .@"enum" => |e| {
            const array = blk: {
                var array: [metac.enumFieldsOf(e).len]E = undefined;
                for (metac.enumFieldsOf(e), 0..) |f, i| {
                    array[i] = @fromBackingInt(@intCast(f.value));
                }
                break :blk array;
            };
            return &array;
        },
        else => @compileError("FIXME: Not an enum."),
    }
}

/// Gets the Bare underlying type of the given type.
/// This will recursively strip error unions, optionals and pointers.
pub fn Bare(comptime T: type) type {
    const ti = @typeInfo(T);
    return switch (ti) {
        .@"anyframe",
        .@"enum",
        .@"fn",
        .@"opaque",
        .@"struct",
        .@"union",
        .spirv,
        .array,
        .bool,
        .comptime_float,
        .comptime_int,
        .enum_literal,
        .error_set,
        .float,
        .frame,
        .int,
        .noreturn,
        .null,
        .type,
        .undefined,
        .vector,
        .void,
        => T,
        .error_union => |eu| Bare(eu.payload),
        .optional => |opt| Bare(opt.payload),
        .pointer => |ptr| Bare(ptr.child),
    };
}

// Ref all decls
comptime {
    metac.refAllDeclsRecursive(@This());
}
