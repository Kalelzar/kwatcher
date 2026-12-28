//! Array-of-structs views over Zig 0.17's struct-of-arrays `@typeInfo`.
//!
//! Zig 0.17 reports struct/union/enum/fn members as parallel arrays
//! (`field_names`, `field_types`, `field_attrs`, ...). Most of this code base
//! iterates "fields" and reads `.name`/`.type`/`.value` off each one; these
//! helpers rebuild that shape at comptime so call sites stay readable.
//!
//! Self-contained on purpose (no kw-core imports): packages that cannot depend
//! on kw-core carry a verbatim copy.
const std = @import("std");

pub const Field = struct {
    name: [:0]const u8,
    type: type,
    default_value_ptr: ?*const anyopaque = null,
    is_comptime: bool = false,
    /// Explicit alignment, or null when the field uses the type's natural one.
    alignment: ?usize = null,

    pub inline fn defaultValue(comptime f: Field) ?f.type {
        const ptr = f.default_value_ptr orelse return null;
        const typed: *const f.type = @ptrCast(@alignCast(ptr));
        return typed.*;
    }

    pub inline fn attrs(comptime f: Field) std.lang.Type.Struct.FieldAttributes {
        return .{
            .@"comptime" = f.is_comptime,
            .@"align" = f.alignment,
            .default_value_ptr = f.default_value_ptr,
        };
    }
};

pub fn fieldCount(comptime T: type) usize {
    return switch (@typeInfo(T)) {
        .@"struct" => |s| s.field_names.len,
        .@"union" => |u| u.field_names.len,
        .@"enum" => |e| e.field_names.len,
        else => @compileError("meta.fields: expected a struct, union or enum, got " ++ @typeName(T)),
    };
}

/// Element type of `fields(T)`: `EnumField` for enums (like the old
/// `std.meta.fields`), `Field` for structs and unions.
pub fn FieldOf(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .@"enum" => EnumField,
        else => Field,
    };
}

/// The struct, union or enum fields of `T`, in declaration order.
pub inline fn fields(comptime T: type) [fieldCount(T)]FieldOf(T) {
    comptime {
        if (@typeInfo(T) == .@"enum") return enumFields(T);
        var out: [fieldCount(T)]Field = undefined;
        switch (@typeInfo(T)) {
            .@"struct" => |s| for (s.field_names, s.field_types, s.field_attrs, 0..) |name, FT, a, i| {
                out[i] = .{
                    .name = name,
                    .type = FT,
                    .default_value_ptr = a.default_value_ptr,
                    .is_comptime = a.@"comptime",
                    .alignment = a.@"align",
                };
            },
            .@"union" => |u| for (u.field_names, u.field_types, u.field_attrs, 0..) |name, FT, a, i| {
                out[i] = .{ .name = name, .type = FT, .alignment = a.@"align" };
            },
            else => unreachable,
        }
        return out;
    }
}

pub const EnumField = struct {
    name: [:0]const u8,
    value: comptime_int,
};

pub fn enumFieldCount(comptime E: type) usize {
    return switch (@typeInfo(E)) {
        .@"enum" => |e| e.field_names.len,
        else => @compileError("meta.enumFields: expected an enum, got " ++ @typeName(E)),
    };
}

/// The enum fields of `E`, in declaration order.
pub inline fn enumFields(comptime E: type) [enumFieldCount(E)]EnumField {
    comptime {
        var out: [enumFieldCount(E)]EnumField = undefined;
        const e = @typeInfo(E).@"enum";
        for (e.field_names, e.field_values, 0..) |name, value, i| out[i] = .{ .name = name, .value = value };
        return out;
    }
}

pub fn isExhaustive(comptime E: type) bool {
    return @typeInfo(E).@"enum".mode == .exhaustive;
}

pub const Param = struct {
    /// Null for `anytype` / generic parameters.
    type: ?type,
    is_generic: bool,
    is_noalias: bool,
};

pub fn paramCount(comptime F: type) usize {
    return switch (@typeInfo(F)) {
        .@"fn" => |f| f.param_types.len,
        else => @compileError("meta.params: expected a function type, got " ++ @typeName(F)),
    };
}

/// The parameters of function type `F`, in order.
pub inline fn params(comptime F: type) [paramCount(F)]Param {
    comptime {
        var out: [paramCount(F)]Param = undefined;
        const f = @typeInfo(F).@"fn";
        for (f.param_types, f.param_attrs, 0..) |PT, a, i| {
            out[i] = .{ .type = PT, .is_generic = PT == null, .is_noalias = a.@"noalias" };
        }
        return out;
    }
}

/// Names of the public declarations of a container type.
pub fn declNames(comptime T: type) []const [:0]const u8 {
    return switch (@typeInfo(T)) {
        .@"struct" => |s| s.decl_names,
        .@"union" => |u| u.decl_names,
        .@"enum" => |e| e.decl_names,
        .@"opaque" => |o| o.decl_names,
        else => @compileError("meta.declNames: expected a container type, got " ++ @typeName(T)),
    };
}

/// `s` repeated `n` times as a sentinel-terminated string (replaces the
/// removed `"ab" ** n` array-multiplication syntax).
pub inline fn repeat(comptime s: []const u8, comptime n: usize) *const [s.len * n:0]u8 {
    comptime {
        var buf: [s.len * n:0]u8 = undefined;
        for (0..n) |i| @memcpy(buf[i * s.len ..][0..s.len], s);
        buf[s.len * n] = 0;
        const out = buf;
        return &out;
    }
}

test "fields / enumFields / params / repeat" {
    const S = struct { a: u8 = 3, b: []const u8 };
    const fs = comptime fields(S);
    try std.testing.expectEqual(2, fs.len);
    try std.testing.expectEqualStrings("a", fs[0].name);
    try std.testing.expectEqual(u8, fs[0].type);
    try std.testing.expectEqual(3, comptime fs[0].defaultValue().?);
    try std.testing.expectEqual(null, comptime fs[1].defaultValue());
    const E = enum(u8) { x = 1, y = 7 };
    const efs = comptime enumFields(E);
    try std.testing.expectEqual(7, efs[1].value);
    try std.testing.expect(isExhaustive(E));
    const ps = comptime params(@TypeOf(std.testing.expectEqual));
    try std.testing.expectEqual(2, ps.len);
    try std.testing.expect(ps[0].is_generic);
    const ps2 = comptime params(@TypeOf(std.mem.eql));
    try std.testing.expect(!ps2[0].is_generic and ps2[0].type.? == type);
    try std.testing.expectEqualStrings("ababab", comptime repeat("ab", 3));
}

/// Same as `fields`, but from an already-captured `Type.Struct`/`Type.Union`
/// value (e.g. `switch (@typeInfo(T)) { .@"struct" => |s| ... }`).
pub inline fn fieldsOf(comptime info: anytype) [info.field_names.len]Field {
    comptime {
        var out: [info.field_names.len]Field = undefined;
        for (info.field_names, info.field_types, info.field_attrs, 0..) |name, FT, a, i| {
            out[i] = .{
                .name = name,
                .type = FT,
                .default_value_ptr = if (@hasField(@TypeOf(a), "default_value_ptr")) a.default_value_ptr else null,
                .is_comptime = if (@hasField(@TypeOf(a), "comptime")) a.@"comptime" else false,
                .alignment = a.@"align",
            };
        }
        return out;
    }
}

/// Same as `enumFields`, from a captured `Type.Enum` value.
pub inline fn enumFieldsOf(comptime info: std.lang.Type.Enum) [info.field_names.len]EnumField {
    comptime {
        var out: [info.field_names.len]EnumField = undefined;
        for (info.field_names, info.field_values, 0..) |name, value, i| out[i] = .{ .name = name, .value = value };
        return out;
    }
}

/// Same as `params`, from a captured `Type.Fn` value.
pub inline fn paramsOf(comptime info: std.lang.Type.Fn) [info.param_types.len]Param {
    comptime {
        var out: [info.param_types.len]Param = undefined;
        for (info.param_types, info.param_attrs, 0..) |PT, a, i| {
            out[i] = .{ .type = PT, .is_generic = PT == null, .is_noalias = a.@"noalias" };
        }
        return out;
    }
}

/// Reference every public declaration of `T`, recursing into nested container
/// types (Zig 0.17 dropped `std.testing.refAllDeclsRecursive`).
pub fn refAllDeclsRecursive(comptime T: type) void {
    if (!@import("builtin").is_test) return;
    inline for (comptime declNames(T)) |name| {
        const decl = @field(T, name);
        if (@TypeOf(decl) == type) {
            switch (@typeInfo(decl)) {
                .@"struct", .@"enum", .@"union", .@"opaque" => refAllDeclsRecursive(decl),
                else => {},
            }
        }
        _ = &decl;
    }
}
